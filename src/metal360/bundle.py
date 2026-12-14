# SPDX-License-Identifier: MIT
"""Stage 8: packs the built game into a double-clickable .app.

Borrowed from nxnative's dm/mac/pack_app.py (MIT, Copyright (c) 2026 seedds; via switch2mac, now Hermit) through the owner's own
bo2-360-nx tools/mac/pack_app.py (MIT): the APFS clone copy, the .icns from a picture with sips and iconutil,
the Mach-O install-name and rpath fix-ups, the atomic swap of the finished app, the codesign retry on detritus.
Generalised so one packer serves every game: every name comes from the arguments and the app's launcher
(cmake/launcher.c, 0BSD) reads them back from Info.plist. No game data is ever written outside the work folder.

Layout of the app:
  Contents/MacOS/<app name>        the generic launcher, CFBundleExecutable
  Contents/MacOS/<game id>         the game; the SDK finds beside it the shader library, settings file, plugins
  Contents/MacOS/*.dylib           the build's own libraries, and libusb-1.0.dylib (Homebrew) for the Xbox 360 receiver
  Contents/Resources/runtime/      the real vulkan/ runtime, shader files, settings file (linked into MacOS/)
  Contents/Resources/data/         APFS clones of the game data (--data-mode clone)
  Contents/Frameworks/             other non-system libraries the binaries linked
"""
from __future__ import annotations

import ctypes
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

from .errors import Exit, Metal360Error

ICON_SIZES = (16, 32, 128, 256, 512)
LAUNCHER_SOURCE = Path(__file__).resolve().parents[2] / "cmake" / "launcher.c"

SYSTEM_PREFIXES = ('/usr/lib/', '/System/', '/Library/Apple/')
LOADER_RPATH = '@loader_path'
FRAMEWORKS_RPATH = '@executable_path/../Frameworks'





def _fail(msg):
    return Metal360Error(str(msg), Exit.INSTALL)


def step(msg):
    print(f'step: {msg}', flush=True)


def run(cmd, check=True):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if check and r.returncode:
        raise _fail(f'{Path(str(cmd[0])).name} failed ({r.returncode}): {(r.stderr or r.stdout).strip()[-1500:]}')
    return r.stdout


def can_clone(src, dst_dir):
    """Whether a file of src can be cloned into dst_dir (the same APFS volume)."""
    f = src
    if src.is_dir():
        f = next((Path(r) / n for r, _, fs in os.walk(src) for n in fs), None)
    if f is None:
        return False
    t = dst_dir / '.clone_test'
    try:
        t.unlink(missing_ok=True)
        return ctypes.CDLL(None, use_errno=True).clonefile(str(f).encode(), str(t).encode(), 0) == 0
    finally:
        t.unlink(missing_ok=True)


def copy_tree(src, dst, clone):
    """cp -R (with -c: APFS clones; a file that cannot be cloned is copied)."""
    run(['/bin/cp', '-R'] + (['-c'] if clone else []) + [src, dst])


def tree_bytes(p):
    return p.stat().st_size if p.is_file() else sum((Path(r) / f).stat().st_size for r, _, fs in os.walk(p) for f in fs)


def icon_png(icon, out_png, *ops, src=None):
    """Run one sips icon step and require a non-empty PNG output.

    sips warns and exits 0 without writing anything for empty files; checking the
    output here catches empty or corrupt icons immediately with a clear diagnostic
    instead of letting iconutil fail on the temporary iconset.
    """
    out_png = Path(out_png)
    try:
        r = subprocess.run(
            ['sips', '-s', 'format', 'png', *[str(o) for o in ops], str(src or icon), '--out', str(out_png)],
            capture_output=True,
            text=True,
        )
    except OSError as e:
        said = str(e)
    else:
        if r.returncode == 0 and out_png.is_file() and out_png.stat().st_size > 0:
            return
        text = (r.stderr or '').strip() or (r.stdout or '').strip()
        said = next(iter(text.splitlines()), f'exit code {r.returncode}')
    raise _fail(f'sips: cannot convert the icon {icon} ({said})')


def make_icns(png, out):
    """Build AppIcon.icns from png, center-cropping non-square images before scaling."""
    png = Path(png)
    out = Path(out)
    with tempfile.TemporaryDirectory(dir=out.parent) as t:
        s = Path(t) / 'AppIcon.iconset'
        s.mkdir()
        full = Path(t) / 'full.png'
        icon_png(png, full)
        dims = [int(v) for v in re.findall(r'pixel(?:Width|Height):\s*(\d+)',
                                           run(['sips', '-g', 'pixelWidth', '-g', 'pixelHeight', full]))]
        source = full
        if len(dims) == 2 and dims[0] > 0 and dims[1] > 0 and dims[0] != dims[1]:
            side = min(dims)
            cropped = Path(t) / 'square.png'
            icon_png(png, cropped, '-c', side, side, src=full)
            source = cropped
        for n in ICON_SIZES:
            for k, suffix in ((1, ''), (2, '@2x')):
                icon_png(png, s / f'icon_{n}x{n}{suffix}.png', '-z', n * k, n * k, src=source)
        run(['iconutil', '-c', 'icns', s, '-o', out])


# ---- Mach-O handling -------------------------------------------------------------------------------------------

def is_macho(p):
    try:
        with open(p, 'rb') as f:
            return f.read(4) in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca')
    except OSError:
        return False


def deps(p):
    """Install names the binary links (otool -L, without its own id)."""
    lines = run(['otool', '-L', p]).splitlines()[1:]
    out = [l.strip().split(' (')[0] for l in lines]
    if str(p).endswith('.dylib') and out:
        out = out[1:]   # first entry of a dylib is its own id
    return out


def rpaths(p):
    out, lines = [], run(['otool', '-l', p]).splitlines()
    for i, l in enumerate(lines):
        if l.strip() == 'cmd LC_RPATH':
            m = re.search(r'path (.+) \(offset', lines[i + 2])
            if m:
                out.append(m.group(1))
    return out


def resolve(dep, binary, search):
    """The file a dependency name refers to on this machine, or None for system libraries and unknowns."""
    if dep.startswith(SYSTEM_PREFIXES):
        return None
    if dep.startswith('/'):
        return Path(dep) if Path(dep).exists() else None
    name = dep.split('/', 1)[1] if dep.startswith(('@rpath/', '@loader_path/', '@executable_path/')) else dep
    for d in search:
        if (Path(d) / name).exists():
            return Path(d) / name
        if (Path(d) / Path(name).name).exists():
            return Path(d) / Path(name).name
    return None


def fix_macho(p, in_frameworks):
    """Dependencies by @rpath/<name>; rpaths: @loader_path and the Frameworks folder only."""
    for d in deps(p):
        if d.startswith(SYSTEM_PREFIXES) or d.startswith('@rpath/'):
            continue
        base = Path(d).name
        run(['install_name_tool', '-change', d, f'@rpath/{base}', p], check=False)
    for r in rpaths(p):
        run(['install_name_tool', '-delete_rpath', r, p], check=False)
    wanted = [LOADER_RPATH] if not in_frameworks else [LOADER_RPATH]
    if not in_frameworks:
        wanted.append(FRAMEWORKS_RPATH)
    for r in wanted:
        run(['install_name_tool', '-add_rpath', r, p], check=False)
    if p.suffix == '.dylib':
        run(['install_name_tool', '-id', f'@rpath/{p.name}', p], check=False)


def bundle_dependencies(macos, frameworks, search):
    """Copies every non-system library the Mach-O files in macos/ (and, transitively, in frameworks/) link."""
    queue = [p for p in macos.rglob('*') if p.is_file() and not p.is_symlink() and is_macho(p)]
    seen = {p.name for p in queue}
    copied = []
    while queue:
        p = queue.pop()
        for d in deps(p):
            if d.startswith(SYSTEM_PREFIXES):
                continue
            src = resolve(d, p, search + [macos, frameworks])
            name = Path(d).name
            if src is None:
                if not (macos / name).exists() and not (frameworks / name).exists():
                    print(f'warning: {p.name} links {d}, which is not found on this machine', file=sys.stderr)
                continue
            if name in seen or (macos / name).exists() or (frameworks / name).exists():
                continue
            frameworks.mkdir(exist_ok=True)
            dst = frameworks / name
            shutil.copy2(src.resolve(), dst)
            dst.chmod(0o755)
            seen.add(name)
            copied.append(name)
            queue.append(dst)
    return copied


def vulkan_runtime_from_homebrew(dst):
    """Assembles vulkan/lib + share/vulkan/icd.d from Homebrew's vulkan-loader and molten-vk, as the SDK stages it."""
    prefix = Path(run(['brew', '--prefix']).strip())
    loader = prefix / 'lib/libvulkan.1.dylib'
    mvk = prefix / 'lib/libMoltenVK.dylib'
    icd = prefix / 'etc/vulkan/icd.d/MoltenVK_icd.json'
    if not (loader.exists() and mvk.exists()):
        raise _fail(f'no vulkan/ in the build folder and no Homebrew vulkan-loader / molten-vk in {prefix}')
    (dst / 'lib').mkdir(parents=True)
    (dst / 'share/vulkan/icd.d').mkdir(parents=True)
    shutil.copy2(loader.resolve(), dst / 'lib/libvulkan.1.dylib')
    shutil.copy2(mvk.resolve(), dst / 'lib/libMoltenVK.dylib')
    if icd.exists():
        shutil.copy2(icd, dst / 'share/vulkan/icd.d/MoltenVK_icd.json')
    else:
        (dst / 'share/vulkan/icd.d/MoltenVK_icd.json').write_text(
            '{"file_format_version": "1.0.0", "ICD": {"library_path": "../../../lib/libMoltenVK.dylib", "api_version": "1.4.0"}}\n')


# ---- signing and replacing -------------------------------------------------------------------------------------

def link_into_macos(mac, rt, name):
    """codesign treats a plain file or folder in Contents/MacOS as a nested code object, so data files live in
    Resources/runtime and Contents/MacOS gets a relative link: the SDK looks for them beside the executable."""
    link = mac / name
    link.unlink(missing_ok=True)
    link.symlink_to(Path('..') / 'Resources' / 'runtime' / name)


def sign_one(target, identity):
    try:
        run(['codesign', '--force', '--sign', identity, target])
    except Metal360Error as e:
        if 'detritus' not in str(e):
            raise
        run(['xattr', '-cr', target])
        run(['codesign', '--force', '--sign', identity, target])


def strip_appledouble(app):
    """On exFAT (an external build or output drive) every file's attributes live in a "._name" file beside it;
    codesign takes each for an unsigned code object and refuses the bundle. Idea from nxnative's pack_app.py (MIT)."""
    for p in app.rglob('._*'):
        if p.is_file() and not p.is_symlink():
            p.unlink(missing_ok=True)


def sign_all(app, identity, app_name):
    strip_appledouble(app)
    machos = sorted((p for p in app.rglob('*') if p.is_file() and not p.is_symlink() and is_macho(p)),
                    key=lambda p: -len(p.parts))
    launcher = app / 'Contents/MacOS' / app_name
    for p in machos:
        if p != launcher:
            sign_one(p, identity)
    sign_one(launcher, identity)
    sign_one(app, identity)
    strip_appledouble(app)   # codesign's own attributes come back as "._" files on exFAT; the seal holds without them


def replace_app(tmp, out):
    if out.exists():
        swap = ctypes.CDLL(None, use_errno=True).renamex_np   # RENAME_SWAP: atomic, a failure leaves the old app
        swap.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        swap.restype = ctypes.c_int
        if swap(os.fsencode(tmp), os.fsencode(out), 2):
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err), str(out))
    else:
        tmp.rename(out)



# ---- main ------------------------------------------------------------------------------------------------------

@dataclass
class PackSpec:
    out: Path                         # the .app to write
    name: str                         # bundle name shown to the user
    game_id: str                      # executable name of the built game
    build_dir: Path                   # folder with the game executable and its libraries
    bundle_id: str
    version: str = "0.1.0"
    min_os: str = "15.0"
    microphone: str = ""
    support_name: str = ""            # folder under ~/Library/Application Support and Logs; default: game_id
    icon: Path | None = None
    data: Path | None = None          # work/data (game/, update/, content/)
    data_mode: str = "clone"          # clone | external
    data_path: Path | None = None     # external mode: baked into Info.plist
    shader_files: list[Path] = field(default_factory=list)
    settings_file: Path | None = None
    lib_dirs: list[Path] = field(default_factory=list)
    sign: str = "-"
    extra_binaries: list[Path] = field(default_factory=list)   # sibling title executables (launch modules)
    stamp: dict = field(default_factory=dict)   # build record keys written into the plist (Metal360Build)
    patches: list[Path] = field(default_factory=list)   # folders of game patch files, copied to Resources/patches
    mods: Path | None = None  # a package's mods/ folder: optional mods shipped in Resources/mods
    legacy_support_names: list[str] = field(default_factory=list)   # [migrate].legacy_support_names for one-time migration


def info_plist(a: PackSpec, has_icon: bool) -> dict:
    p = {
        "CFBundleName": a.name, "CFBundleDisplayName": a.name, "CFBundleExecutable": a.name,
        "CFBundleIdentifier": a.bundle_id, "CFBundleVersion": a.version, "CFBundleShortVersionString": a.version,
        "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0",
        "LSMinimumSystemVersion": a.min_os, "LSArchitecturePriority": ["arm64"], "NSHighResolutionCapable": True,
        "LSApplicationCategoryType": "public.app-category.games",
        "LSSupportsGameMode": True, "GCSupportsGameMode": True, "NSSupportsAutomaticGraphicsSwitching": True,
        "GCSupportedGameControllers": [{"ProfileName": "ExtendedGamepad"}, {"ProfileName": "MicroGamepad"}],
        "Metal360Game": a.game_id, "Metal360SupportName": a.support_name or a.game_id,
        "Metal360DataEnv": re.sub(r"[^A-Z0-9]", "_", a.game_id.upper()) + "_DATA",
        "Metal360Build": json.dumps(a.stamp, sort_keys=True),
    }
    if a.legacy_support_names:
        p["Metal360LegacySupportNames"] = list(a.legacy_support_names)
    if a.microphone:
        p["NSMicrophoneUsageDescription"] = a.microphone
    if has_icon:
        p["CFBundleIconFile"] = "AppIcon"
    if a.data_mode == "external" and a.data_path:
        p["Metal360DataPath"] = str(Path(a.data_path).expanduser())
    return p


def pack(a: PackSpec) -> Path:
    """Writes the app atomically; Metal360Error(Exit.INSTALL) on any failure."""
    out = a.out.resolve()
    if out.suffix != ".app":
        raise _fail(f"The output must end in .app: {out}")
    binary = a.build_dir / a.game_id
    if not binary.is_file():
        raise _fail(f"No game executable at {binary}.")
    if a.data_mode == "clone" and (a.data is None or not (a.data / "game").is_dir()):
        raise _fail("The data folder has no game/ folder to copy into the app.")
    tmp = out.with_name(out.name + ".partial")
    shutil.rmtree(tmp, ignore_errors=True)
    c = tmp / "Contents"
    mac, res, fw = c / "MacOS", c / "Resources", c / "Frameworks"
    mac.mkdir(parents=True)
    res.mkdir()
    rt = res / "runtime"
    rt.mkdir()

    has_icon = bool(a.icon and a.icon.is_file())
    if has_icon:
        step("icon")
        make_icns(a.icon, res / "AppIcon.icns")

    step("launcher")
    clang = Path(run(["xcrun", "--find", "clang"]).strip())
    sdk = run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).strip()
    run([clang, "-isysroot", sdk, "-arch", "arm64", f"-mmacosx-version-min={a.min_os}", "-O2", "-Wall",
         "-framework", "CoreFoundation", "-framework", "CoreGraphics", "-o", mac / a.name, LAUNCHER_SOURCE])

    step("game and libraries")
    shutil.copy2(binary, mac / a.game_id)
    for extra in a.extra_binaries:
        if not extra.is_file():
            raise _fail(f"No launch-module executable at {extra}.")
        shutil.copy2(extra, mac / extra.name)
    for lib in sorted(a.build_dir.glob("*.dylib")):
        shutil.copy2(lib, mac / lib.name)
    sdk_out = a.build_dir / "sdk-out"
    for lib in sorted(sdk_out.glob("*.dylib")) if sdk_out.is_dir() else []:
        if not (mac / lib.name).exists():
            shutil.copy2(lib, mac / lib.name)

    if a.patches:
        from .pipeline.codegen import patch_files
        step("game patches")
        (res / "patches").mkdir()
        for f in patch_files(a.patches):
            shutil.copy2(f, res / "patches" / f.name)

    if a.mods and a.mods.is_dir():
        step("bundled mods")
        shutil.copytree(a.mods, res / "mods")

    step("vulkan runtime")
    if (a.build_dir / "vulkan").is_dir():
        shutil.copytree(a.build_dir / "vulkan", rt / "vulkan", symlinks=True)
    else:
        vulkan_runtime_from_homebrew(rt / "vulkan")
    link_into_macos(mac, rt, "vulkan")

    step("libusb")
    # SDL opens the Xbox 360 wireless receiver through libusb (dlopen of libusb-1.0.dylib beside the game).
    libusb = Path(run(['brew', '--prefix']).strip()) / 'lib/libusb-1.0.0.dylib'
    if not libusb.is_file():
        raise _fail(f'no libusb at {libusb} (Xbox 360 receiver pads need it); install it with: brew install libusb')
    shutil.copy2(libusb.resolve(), mac / 'libusb-1.0.dylib')
    (mac / 'libusb-1.0.dylib').chmod(0o755)

    clone_shaders = bool(a.shader_files) and can_clone(a.shader_files[0], mac)
    for f in a.shader_files:
        copy_tree(f, rt / f.name, clone_shaders)
        link_into_macos(mac, rt, f.name)
    if a.settings_file:
        shutil.copyfile(a.settings_file, rt / a.settings_file.name)
        link_into_macos(mac, rt, a.settings_file.name)

    if a.data_mode == "clone":
        clone = can_clone(a.data / "game", res)
        step("game data (APFS clones)" if clone else "game data (plain copies: not the same APFS volume)")
        data_dirs = ["game", "update", "content"] + sorted(
            p.name for p in a.data.glob("disc[0-9]*") if p.is_dir() and p.name[4:].isdigit())
        if not clone:
            free = shutil.disk_usage(res).free
            need = sum(tree_bytes(a.data / d) for d in data_dirs if (a.data / d).exists())
            if need + (1 << 30) > free:
                raise _fail(f"The data needs {need / 2**30:.1f} GB on the volume of {out.parent}, "
                            f"{free / 2**30:.1f} GB are free; use external data mode.")
        (res / "data").mkdir()
        for d in data_dirs:
            if (a.data / d).exists():
                copy_tree(a.data / d, res / "data" / d, clone)

    step("fixing install names and rpaths")
    brew = Path(run(["brew", "--prefix"], check=False).strip() or "/opt/homebrew") / "lib"
    search = list(a.lib_dirs) + [a.build_dir, brew]
    copied = bundle_dependencies(mac, fw, search)
    for p in list(mac.glob("*")) + list(fw.glob("*") if fw.is_dir() else []):
        if p.is_file() and not p.is_symlink() and is_macho(p):
            fix_macho(p, in_frameworks=(p.parent == fw))
    for p in (mac / "vulkan").rglob("*.dylib"):
        if not p.is_symlink():
            fix_macho(p, in_frameworks=True)
    if copied:
        print("bundled libraries: " + ", ".join(sorted(copied)))

    (c / "Info.plist").write_bytes(plistlib.dumps(info_plist(a, has_icon)))
    (c / "PkgInfo").write_text("APPL????")

    step(f"signing ({'ad-hoc' if a.sign == '-' else a.sign})")
    sign_all(tmp, a.sign, a.name)
    run(["codesign", "--verify", "--deep", "--strict", tmp])

    replace_app(tmp, out)
    shutil.rmtree(tmp, ignore_errors=True)
    return out
