#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Pack embedded arm64-iphoneos engine + game modules into an unsigned Metal360Launcher.ipa.

The result is ready for on-device signing with Feather (no Apple account or key is used here):

  Payload/Metal360Launcher.app/
    Frameworks/lib*.dylib                 engine runtime (install names -> @rpath/<name>)
    Frameworks/libgame_<id>.dylib         recompiled title (exports rex_ios_run_title)
    GameModules/<id>/GameModule.json      manifest scanned by the launcher
    ShaderPrebuild/<id>/                  optional prebuilt shader cache
    SeedSupport/<title_id>/               optional first-launch support/save seed (copied into
                                          Documents/Metal360/Support/<title_id>/ only if absent)
    Data/<id>/                            optional read-only pre-packed assets (personal builds)
    manifest.ios.json                     packing manifest (sha256 of every embedded dylib)

Standalone mode (--standalone, exactly one --game-module) turns the launcher into a single-game app with its own
name, bundle id (io.metal360.game.<title_id_lower>) and Home Screen icon. It starts straight into the game; with
--embed-m360 the .m360 ships inside the app (GameData/<TITLE_ID>.m360, ZIP-stored so the app can pread() it).

Every embedded Mach-O is checked for arm64 + iOS platform, and every non-system dependency must
resolve to a bundled @rpath library (no absolute build paths, no stray LC_RPATHs).

  pack_ios_game_ipa.py --base-ipa Metal360Launcher.ipa \
      --engine-dylib-dir out/ios-arm64/Release \
      --game-module out/games/nfsmw \
      --shader-prebuild-dir shaders/nfsmw --seed-support-dir saves/nfsmw \
      --output Metal360Launcher-nfsmw.ipa

  pack_ios_game_ipa.py --standalone --base-ipa Metal360Launcher.ipa \
      --engine-dylib-dir out/ios-arm64/Release --game-module out/games/nfsmw \
      --embed-m360 nfsmw.m360 --output "Need for Speed Most Wanted.ipa"

Universal mode (--universal-vm) packs the engine only, with no libgame_*.dylib: every .m360 the user imports runs on the
zero-JIT interpreter (librexppc-vm.dylib) through the launcher's default Auto execution mode. Output defaults to
Metal360-Universal.ipa.

App Store mode (--universal-vm --app-store) also drops the bundled title catalog (content-catalog.json), refuses
shader prebuilds, shader seeds, seed saves and bundled data, sets the Metal360AppStore Info.plist key (the app then
starts with an empty library and never loads a game dylib), and verifies the bundle holds no libgame_*.dylib, .m360,
SeedSupport/ or cover art. It also wraps every Frameworks/lib<stem>.dylib into Frameworks/<stem>.framework/<stem> with an
Info.plist (App Store Connect rejects loose dylibs, ITMS-90171) and rewrites every install name and load command to
@rpath/<stem>.framework/<stem>. Output defaults to Metal360-AppStore-Universal.ipa.

The null GPU and SDL3 audio backends are left out by default: no engine library links them, and on iOS the engine
always loads rexgpu-xenos-metal (--gpu.driver=metal) and rexapu-coreaudio (audio "auto" on Apple). Pass
--keep-fallback-backends to embed them anyway.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

APP_NAME = "Metal360Launcher.app"
SYSTEM_PREFIXES = ("/usr/lib/", "/System/")
RELATIVE_RPATHS = ("@loader_path", "@executable_path")
PLATFORM_IOS = 2
ZIP_EPOCH = (1980, 1, 1, 0, 0, 0)
TITLE_ID_RE = re.compile(r"^\s*([0-9A-Fa-f]{8})(?![0-9A-Za-z])")
GAME_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_.-]*$")
MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe",  # thin 64/32 little-endian
    b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf",  # fat / fat64
}
SCRIPT_DIR = Path(__file__).resolve().parent
# Plugin backends iOS never loads (see module docstring); skipped unless --keep-fallback-backends.
FALLBACK_BACKENDS = ("librexgpu-xenos-null.dylib", "librexapu-sdl3.dylib")
UNIVERSAL_VM_LIBS = ("librexppc-vm.dylib", "librexapu-coreaudio.dylib", "librexgpu-xenos-metal.dylib")
# Exports a universal IPA cannot run without: {library: [symbol, ...]}.
UNIVERSAL_VM_EXPORTS = {
    "librexppc-vm.dylib": ["_rex_ios_run_title_vm"],
    "librexbase.dylib": ["_rex_ios_set_backgrounded"],
}
UNIVERSAL_IPA_NAME = "Metal360-Universal.ipa"
APP_STORE_IPA_NAME = "Metal360-AppStore-Universal.ipa"
APP_STORE_INFO_KEY = "Metal360AppStore"
FRAMEWORK_MIN_OS = "17.0"
# A wrapped binary sits one level down (Frameworks/<stem>.framework/<stem>), so siblings are at @loader_path/..
FRAMEWORK_RPATHS = ("@executable_path/Frameworks", "@loader_path/..")
LOOSE_ENGINE_DEP_RE = re.compile(r"^@rpath/lib[^/]*\.dylib$")
IMAGE_EXTS = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic")
CATALOG_RE = re.compile(r"catalog[^/]*\.json$", re.I)


def app_store_violations(app: Path) -> list[str]:
    """Paths inside the .app an App Store build must not ship (empty list = clean)."""
    bad = []
    for f in sorted(p for p in app.rglob("*") if p.is_file()):
        rel = f.relative_to(app).as_posix()
        if (re.search(r"(^|/)libgame_[^/]*\.dylib$", rel) or rel.endswith(".m360") or re.fullmatch(r"Frameworks/[^/]+\.dylib", rel) or CATALOG_RE.search(rel)
                or rel.split("/", 1)[0] in ("SeedSupport", "GameData", "GameModules", "Data", "ShaderPrebuild", "shader_seed")
                or (rel.lower().endswith(IMAGE_EXTS) and not f.name.startswith(("AppIcon", "LaunchImage")))):
            bad.append(rel)
    return bad


def framework_stem(dylib_name: str) -> str:
    """`librexbase.dylib` -> `rexbase`."""
    return dylib_name.removeprefix("lib").removesuffix(".dylib")


def framework_bundle_id(stem: str) -> str:
    return "io.metal360.framework." + re.sub(r"[^A-Za-z0-9.-]", "-", stem)


def framework_info(stem: str, app_info: dict) -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": stem,
        "CFBundleIdentifier": framework_bundle_id(stem),
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": stem,
        "CFBundlePackageType": "FMWK",
        "CFBundleShortVersionString": str(app_info.get("CFBundleShortVersionString", "1.0")),
        "CFBundleVersion": str(app_info.get("CFBundleVersion", "1")),
        "MinimumOSVersion": FRAMEWORK_MIN_OS,
        "CFBundleSupportedPlatforms": ["iPhoneOS"],
    }


def embedded_binaries(frameworks: Path) -> list[Path]:
    """Every engine Mach-O in Frameworks/, whether a loose lib*.dylib or a <stem>.framework/<stem> binary."""
    return sorted(frameworks.glob("*.dylib")) + sorted(d / d.stem for d in frameworks.glob("*.framework") if (d / d.stem).is_file())


def find_library(frameworks: Path, dylib_name: str) -> Path:
    """Path of `lib<stem>.dylib` in either layout (the .framework binary when wrapped)."""
    loose = frameworks / dylib_name
    stem = framework_stem(dylib_name)
    wrapped = frameworks / f"{stem}.framework" / stem
    return loose if loose.is_file() or not wrapped.is_file() else wrapped


class PackError(Exception):
    """Raised for any invalid input or failed verification."""


# --------------------------------------------------------------------------------------------
# Mach-O tooling (wraps Xcode command line tools; tests may substitute a fake implementation)
# --------------------------------------------------------------------------------------------

class MachOTools:
    """Thin wrapper over otool / lipo / install_name_tool / codesign / plutil."""

    def _run(self, *args: str, check: bool = True) -> str:
        proc = subprocess.run(list(args), capture_output=True, text=True)
        if check and proc.returncode != 0:
            raise PackError(f"{' '.join(args[:3])} failed: {proc.stderr.strip() or proc.stdout.strip()}")
        return proc.stdout

    def is_macho(self, path: Path) -> bool:
        try:
            with path.open("rb") as fh:
                return fh.read(4) in MACHO_MAGICS
        except OSError:
            return False

    def archs(self, path: Path) -> list[str]:
        return self._run("xcrun", "lipo", "-archs", str(path)).split()

    def _load_commands(self, path: Path) -> list[dict[str, str]]:
        cmds: list[dict[str, str]] = []
        for raw in self._run("xcrun", "otool", "-l", str(path)).splitlines():
            line = raw.strip()
            if line.startswith("Load command"):
                cmds.append({})
                continue
            if not cmds or " " not in line:
                continue
            key, value = line.split(None, 1)
            cmds[-1].setdefault(key, value)
        return cmds

    def platform(self, path: Path) -> int | None:
        for cmd in self._load_commands(path):
            if cmd.get("cmd") == "LC_BUILD_VERSION" and "platform" in cmd:
                try:
                    return int(cmd["platform"].split()[0])
                except ValueError:
                    return None
            if cmd.get("cmd") == "LC_VERSION_MIN_IPHONEOS":
                return PLATFORM_IOS
        return None

    def rpaths(self, path: Path) -> list[str]:
        out = []
        for cmd in self._load_commands(path):
            if cmd.get("cmd") == "LC_RPATH" and "path" in cmd:
                out.append(re.sub(r"\s+\(offset \d+\)$", "", cmd["path"]))
        return out

    def install_name(self, path: Path) -> str | None:
        lines = self._run("xcrun", "otool", "-D", str(path)).splitlines()
        return lines[1].strip() if len(lines) > 1 else None

    def deps(self, path: Path) -> list[str]:
        lines = self._run("xcrun", "otool", "-L", str(path)).splitlines()[1:]
        names = [re.sub(r"\s+\(compatibility version.*\)$", "", ln.strip()) for ln in lines if ln.strip()]
        ident = self.install_name(path)
        if names and ident and names[0] == ident:
            names = names[1:]
        return names

    def rewrite(self, path: Path, *, new_id: str | None, changes: dict[str, str],
                delete_rpaths: list[str], add_rpaths: list[str]) -> None:
        args: list[str] = []
        if new_id:
            args += ["-id", new_id]
        for old, new in sorted(changes.items()):
            args += ["-change", old, new]
        for rp in delete_rpaths:
            args += ["-delete_rpath", rp]
        for rp in add_rpaths:
            args += ["-add_rpath", rp]
        if args:
            self._run("xcrun", "install_name_tool", *args, str(path))

    def exports(self, path: Path) -> set[str]:
        """Defined external symbols (`nm -gUj`), e.g. `_rex_ios_run_title_vm`."""
        return set(self._run("xcrun", "nm", "-gUj", str(path)).split())

    def remove_signature(self, path: Path) -> None:
        # Unsigned output: Feather signs every Mach-O on device. Ignore files without a signature.
        self._run("codesign", "--remove-signature", str(path), check=False)

    def plutil_lint(self, path: Path) -> None:
        if shutil.which("plutil"):
            self._run("plutil", "-lint", str(path))
        else:  # non-macOS hosts: at least parse it
            with path.open("rb") as fh:
                plistlib.load(fh)


# --------------------------------------------------------------------------------------------
# Inputs
# --------------------------------------------------------------------------------------------

MODULE_ARTWORK_NAMES = ("cover.png", "cover.jpg", "banner.png", "banner.jpg", "icon.png")


@dataclass
class GameModule:
    manifest_path: Path
    manifest: dict
    dylib_path: Path
    companion_dylibs: dict[str, Path] = field(default_factory=dict)
    artwork_files: list[Path] = field(default_factory=list)

    @property
    def game_id(self) -> str:
        return self.manifest["id"]

    @property
    def title_id(self) -> str:
        """The canonical title id; also the support folder name (Documents/Metal360/Support/<title_id>/)."""
        return TITLE_ID_RE.match(self.manifest["titleId"]).group(1).upper()

    @property
    def dylib_name(self) -> str:
        return self.manifest["dylibName"]

    def all_dylibs(self) -> dict[str, Path]:
        out = {self.dylib_name: self.dylib_path}
        out.update(self.companion_dylibs)
        return out


def load_game_module(path: Path) -> GameModule:
    """Loads `<dir>/GameModule.json` (or the JSON file itself), its game dylib(s), and optional artwork."""
    manifest_path = path / "GameModule.json" if path.is_dir() else path
    if not manifest_path.is_file():
        raise PackError(f"GameModule.json not found: {manifest_path}")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PackError(f"invalid GameModule.json {manifest_path}: {exc}") from exc
    if not isinstance(manifest, dict):
        raise PackError(f"GameModule.json must be an object: {manifest_path}")
    for key in ("id", "displayName", "titleId", "dylibName"):
        if not isinstance(manifest.get(key), str) or not manifest[key].strip():
            raise PackError(f"GameModule.json missing string '{key}': {manifest_path}")
    game_id = manifest["id"]
    if not GAME_ID_RE.match(game_id):
        raise PackError(f"invalid game id '{game_id}' (lowercase letters, digits, '_', '-', '.')")
    if manifest["dylibName"] != f"libgame_{game_id}.dylib":
        raise PackError(f"dylibName must be 'libgame_{game_id}.dylib' (got '{manifest['dylibName']}')")
    if not TITLE_ID_RE.match(manifest["titleId"]):
        raise PackError(f"invalid titleId '{manifest['titleId']}' (8 hex digits, optional ' [name]' suffix)")
    dylib = manifest_path.parent / manifest["dylibName"]
    if not dylib.is_file():
        raise PackError(f"game dylib not found next to manifest: {dylib}")

    companion_dylibs: dict[str, Path] = {}
    launch_modules = manifest.get("launchModules")
    if launch_modules is not None:
        if not isinstance(launch_modules, dict):
            raise PackError(f"GameModule.json launchModules must be an object: {manifest_path}")
        for xex_name, companion_name in launch_modules.items():
            if not isinstance(xex_name, str) or not isinstance(companion_name, str) or not companion_name.strip():
                raise PackError(f"invalid launchModules entry in {manifest_path}: {xex_name!r}: {companion_name!r}")
            if "/" in companion_name or not companion_name.endswith(".dylib"):
                raise PackError(f"invalid companion dylib name '{companion_name}' in {manifest_path}")
            if companion_name == manifest["dylibName"]:
                continue
            companion_path = manifest_path.parent / companion_name
            if not companion_path.is_file():
                raise PackError(f"companion dylib not found next to manifest: {companion_path}")
            companion_dylibs[companion_name] = companion_path

    # Also auto-discover any extra companion *.dylib files in the game module directory
    # (e.g. Halo 3's libhalo3_*.dylib companion DLLs or Forza Horizon's facade dylibs).
    for extra in sorted(manifest_path.parent.glob("*.dylib")):
        if extra.is_symlink() or not extra.is_file():
            continue
        if extra.name == manifest["dylibName"] or extra.name in companion_dylibs:
            continue
        companion_dylibs[extra.name] = extra

    artwork_files = [
        candidate
        for name in MODULE_ARTWORK_NAMES
        if (candidate := manifest_path.parent / name).is_file()
    ]
    return GameModule(
        manifest_path=manifest_path,
        manifest=manifest,
        dylib_path=dylib,
        companion_dylibs=companion_dylibs,
        artwork_files=artwork_files,
    )


def assign_dirs(specs: list[str], modules: list[GameModule], key: str, flag: str) -> dict[str, Path]:
    """Maps `[KEY=]DIR` specs to module keys (`id` or `title_id`). Bare DIR needs one module."""
    valid = {getattr(m, key) for m in modules}
    out: dict[str, Path] = {}
    for spec in specs:
        name, sep, raw = spec.partition("=")
        if not sep or Path(spec).exists():
            if len(modules) != 1:
                raise PackError(f"{flag} {spec}: use NAME=DIR when packing several game modules")
            name, raw = getattr(modules[0], key), spec
        if name not in valid:
            raise PackError(f"{flag} {spec}: '{name}' does not match any game module")
        directory = Path(raw).expanduser()
        if not directory.is_dir():
            raise PackError(f"{flag}: directory not found: {directory}")
        out[name] = directory
    return out


# --------------------------------------------------------------------------------------------
# Packing
# --------------------------------------------------------------------------------------------

@dataclass
class PackResult:
    output: Path
    embedded: list[str] = field(default_factory=list)
    games: list[str] = field(default_factory=list)
    seeded_support: list[str] = field(default_factory=list)
    shader_seeds: list[str] = field(default_factory=list)
    display_name: str = ""


def titleid_of(path: Path) -> str | None:
    m = TITLE_ID_RE.match(path.name)
    return m.group(1).upper() if m else None


def link_or_copy(src: Path, dst: Path) -> None:
    """Multi-gigabyte inputs are hard-linked when the volume allows it, copied otherwise."""
    try:
        os.link(src, dst)
    except OSError:
        shutil.copyfile(src, dst)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def extract_ipa(ipa: Path, dest: Path) -> Path:
    """Extracts an .ipa preserving POSIX modes; returns the Payload/*.app path."""
    with zipfile.ZipFile(ipa) as zf:
        for info in zf.infolist():
            target = (dest / info.filename).resolve()
            if not str(target).startswith(str(dest.resolve())):
                raise PackError(f"unsafe path in ipa: {info.filename}")
            mode = info.external_attr >> 16
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            if stat.S_ISLNK(mode):
                os.symlink(zf.read(info).decode("utf-8"), target)
                continue
            with zf.open(info) as src, target.open("wb") as dst:
                shutil.copyfileobj(src, dst)
            if mode & 0o777:
                target.chmod(mode & 0o777)
    apps = sorted((dest / "Payload").glob("*.app"))
    if len(apps) != 1:
        raise PackError(f"expected exactly one Payload/*.app in {ipa}, found {len(apps)}")
    return apps[0]


def write_ipa(stage: Path, output: Path) -> None:
    """Deterministic zip of `stage/Payload` (sorted entries, fixed timestamps, POSIX modes)."""
    output.parent.mkdir(parents=True, exist_ok=True)
    tmp = output.with_name(output.name + ".partial")
    entries: list[Path] = []
    for root, dirs, files in os.walk(stage / "Payload"):
        dirs.sort()
        root_path = Path(root)
        entries.append(root_path)
        entries.extend(root_path / f for f in sorted(files))
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        for path in entries:
            rel = path.relative_to(stage).as_posix()
            st = path.lstat()
            if path.is_dir() and not path.is_symlink():
                info = zipfile.ZipInfo(rel + "/", ZIP_EPOCH)
                info.external_attr = (stat.S_IFDIR | 0o755) << 16 | 0x10
                zf.writestr(info, b"")
            elif path.is_symlink():
                info = zipfile.ZipInfo(rel, ZIP_EPOCH)
                info.external_attr = (stat.S_IFLNK | 0o755) << 16
                zf.writestr(info, os.readlink(path).encode("utf-8"))
            else:
                info = zipfile.ZipInfo(rel, ZIP_EPOCH)
                mode = 0o755 if st.st_mode & 0o111 else 0o644
                info.external_attr = (stat.S_IFREG | mode) << 16
                # .m360 containers are already uncompressed archives: STORED keeps packing fast and lets iOS pread() them.
                info.compress_type = zipfile.ZIP_STORED if path.suffix == ".m360" else zipfile.ZIP_DEFLATED
                with path.open("rb") as src, zf.open(info, "w", force_zip64=st.st_size >= 1 << 31) as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
    tmp.replace(output)


def copy_tree(src: Path, dst: Path) -> None:
    if dst.exists():
        shutil.rmtree(dst)
    shutil.copytree(src, dst, symlinks=False, ignore=shutil.ignore_patterns(".DS_Store"))



# --------------------------------------------------------------------------------------------
# Standalone (single-game) app helpers
# --------------------------------------------------------------------------------------------

# (point size, scale, filename suffix) for the loose PNG icon set; CFBundleIconFiles lists the base names.
ICON_SIZES = ((60, 2), (60, 3), (76, 1), (76, 2), (83.5, 2), (40, 2), (40, 3), (29, 2), (29, 3))
ICON_PREFIX = "GameIcon"


def default_bundle_id(title_id: str) -> str:
    return f"io.metal360.game.{title_id.lower()}"


def safe_filename(name: str) -> str:
    cleaned = re.sub(r"[^\w .()+-]+", "", name).strip(" .")
    return cleaned or "Metal360Game"


def extract_m360_cover(m360_path: Path, dest_dir: Path) -> Path | None:
    """Best effort: meta/cover.{png,jpg,jpeg} of a .m360 container, or None (also when the reader is missing)."""
    sys.path.insert(0, str(SCRIPT_DIR.parents[2] / "src"))
    try:
        from metal360 import m360
        info = m360.inspect_m360(m360_path)
    except Exception:  # noqa: BLE001 - an unreadable container only means "no auto icon"
        return None
    finally:
        sys.path.pop(0)
    for entry in info.toc.entries:
        if entry.mount == "meta" and entry.path.lower() in ("cover.png", "cover.jpg", "cover.jpeg"):
            out = dest_dir / ("cover" + Path(entry.path).suffix.lower())
            with m360_path.open("rb") as src:
                src.seek(entry.offset)
                out.write_bytes(src.read(entry.size))
            return out
    return None


def sips_dimensions(path: Path) -> tuple[int, int]:
    out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
                         capture_output=True, text=True, check=False)
    vals = dict(re.findall(r"(pixel(?:Width|Height)):\s*(\d+)", out.stdout))
    if out.returncode != 0 or len(vals) != 2:
        raise PackError(f"cannot read icon image {path}: {out.stderr.strip() or out.stdout.strip()}")
    return int(vals["pixelWidth"]), int(vals["pixelHeight"])


def generate_icons(source: Path, app: Path) -> dict:
    """Center-crops `source` to a square with sips and writes the loose PNG icon set into `app`.
    Returns the CFBundleIcons dictionary for Info.plist (no CFBundleIconName: that would select Assets.car)."""
    if not shutil.which("sips"):
        raise PackError("generating app icons needs macOS sips; pass --icon only on a Mac")
    if not source.is_file():
        raise PackError(f"--icon not found: {source}")
    width, height = sips_dimensions(source)
    side = min(width, height)
    with tempfile.TemporaryDirectory(prefix="metal360-icon-") as tmp:
        square = Path(tmp) / "square.png"
        proc = subprocess.run(["sips", "-s", "format", "png", "-c", str(side), str(side), str(source),
                               "--out", str(square)], capture_output=True, text=True)
        if proc.returncode != 0:
            raise PackError(f"sips failed on {source.name}: {proc.stderr.strip() or proc.stdout.strip()}")
        for old in list(app.glob("AppIcon*.png")) + list(app.glob(f"{ICON_PREFIX}*.png")):
            old.unlink()
        names: list[str] = []
        for points, scale in ICON_SIZES:
            pixels = round(points * scale)
            label = f"{ICON_PREFIX}{points:g}x{points:g}"
            filename = f"{label}@{scale}x.png" if scale > 1 else f"{label}.png"
            proc = subprocess.run(["sips", "-z", str(pixels), str(pixels), str(square), "--out", str(app / filename)],
                                  capture_output=True, text=True)
            if proc.returncode != 0:
                raise PackError(f"sips failed resizing icon to {pixels}px: {proc.stderr.strip()}")
            if label not in names:
                names.append(label)
    return {"CFBundlePrimaryIcon": {"CFBundleIconFiles": names}}


class Packer:
    def __init__(self, tools: MachOTools | None = None, log=print):
        self.tools = tools or MachOTools()
        self.log = log

    # ---- Mach-O checks ----

    def check_ios_arm64(self, path: Path, label: str) -> None:
        if not self.tools.is_macho(path):
            raise PackError(f"{label} is not a Mach-O file: {path.name}")
        archs = self.tools.archs(path)
        if "arm64" not in archs:
            raise PackError(f"{label} {path.name} is not arm64 (archs: {' '.join(archs) or 'none'})")
        platform = self.tools.platform(path)
        if platform != PLATFORM_IOS:
            raise PackError(f"{label} {path.name} is not built for iphoneos (platform {platform})")

    def collect_engine(self, engine_dir: Path, *, keep_fallback_backends: bool = False
                       ) -> tuple[dict[str, Path], dict[str, str]]:
        """Returns ({embedded_name: source}, {alias_basename: embedded_name})."""
        if not engine_dir.is_dir():
            raise PackError(f"--engine-dylib-dir not found: {engine_dir}")
        libs: dict[str, Path] = {}
        aliases: dict[str, str] = {}
        symlinks: list[Path] = []
        for path in sorted(engine_dir.glob("lib*.dylib")):
            if path.name.startswith("libgame_"):
                self.log(f"   skip {path.name} (game modules are packed with --game-module)")
                continue
            if path.is_symlink():
                symlinks.append(path)
                continue
            if not path.is_file():
                continue
            if path.name in FALLBACK_BACKENDS and not keep_fallback_backends:
                self.log(f"   skip {path.name} (backend iOS never loads; --keep-fallback-backends embeds it)")
                continue
            self.check_ios_arm64(path, "engine dylib")
            ident = self.tools.install_name(path) or path.name
            name = Path(ident).name if ident.endswith(".dylib") else path.name
            if name in libs:
                raise PackError(f"duplicate engine library name {name}: {libs[name]} and {path}")
            libs[name] = path
            if path.name != name:
                aliases[path.name] = name
        for link in symlinks:
            target = link.resolve()
            match = next((n for n, p in libs.items() if p.resolve() == target), None)
            if match and link.name != match:
                aliases[link.name] = match
        if not libs:
            raise PackError(f"no arm64-iphoneos lib*.dylib found in {engine_dir}")
        return libs, aliases

    def fixup(self, path: Path, *, is_dylib: bool, embedded: set[str], aliases: dict[str, str]) -> None:
        """Rewrites install name, dependencies and rpaths to @rpath-relative form."""
        changes: dict[str, str] = {}
        for dep in self.tools.deps(path):
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            base = Path(dep).name
            target = base if base in embedded else aliases.get(base)
            if target is None:
                hint = " (pass --keep-fallback-backends)" if base in FALLBACK_BACKENDS else ""
                raise PackError(f"{path.name}: dependency '{dep}' is not bundled in Frameworks/{hint}")
            wanted = f"@rpath/{target}"
            if dep != wanted:
                changes[dep] = wanted
        rpaths = self.tools.rpaths(path)
        delete = [rp for rp in rpaths if not rp.startswith(RELATIVE_RPATHS + SYSTEM_PREFIXES)]
        add: list[str] = []
        needed = "@loader_path" if is_dylib else "@executable_path/Frameworks"
        if needed not in rpaths:
            add.append(needed)
        new_id = None
        if is_dylib:
            wanted_id = f"@rpath/{path.name}"
            if self.tools.install_name(path) != wanted_id:
                new_id = wanted_id
        if is_dylib:
            self.tools.remove_signature(path)
        self.tools.rewrite(path, new_id=new_id, changes=changes, delete_rpaths=delete, add_rpaths=add)

    def verify_links(self, path: Path, frameworks: Path) -> None:
        for dep in self.tools.deps(path):
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            for prefix in ("@rpath/", "@executable_path/Frameworks/", "@loader_path/"):
                if dep.startswith(prefix):
                    if not (frameworks / dep[len(prefix):]).is_file():
                        raise PackError(f"{path.name}: '{dep}' does not resolve inside Frameworks/")
                    break
            else:
                raise PackError(f"{path.name}: non-relocatable dependency '{dep}'")
        for rp in self.tools.rpaths(path):
            if not rp.startswith(RELATIVE_RPATHS + SYSTEM_PREFIXES):
                raise PackError(f"{path.name}: absolute LC_RPATH '{rp}' leaked into the bundle")

    def wrap_frameworks(self, frameworks: Path, executable: Path, app_info: dict) -> list[str]:
        """Moves each Frameworks/lib<stem>.dylib to Frameworks/<stem>.framework/<stem> (+ Info.plist) and rewrites the
        install name plus every @rpath/lib*.dylib load command in the wrapped binaries and the app executable."""
        stems = {p.name: framework_stem(p.name) for p in sorted(frameworks.glob("lib*.dylib")) if p.is_file()}
        ids = [framework_bundle_id(s) for s in stems.values()]
        if len(set(ids)) != len(ids):
            raise PackError("framework bundle ids collide after sanitising: " + ", ".join(sorted(stems.values())))
        remap = {f"@rpath/{name}": f"@rpath/{stem}.framework/{stem}" for name, stem in stems.items()}
        binaries: list[Path] = []
        for name, stem in stems.items():
            bundle = frameworks / f"{stem}.framework"
            bundle.mkdir()
            binary = bundle / stem
            (frameworks / name).rename(binary)
            with (bundle / "Info.plist").open("wb") as fh:
                plistlib.dump(framework_info(stem, app_info), fh, fmt=plistlib.FMT_XML, sort_keys=True)
            self.tools.plutil_lint(bundle / "Info.plist")
            binaries.append(binary)
        for binary in binaries:
            self.tools.remove_signature(binary)
            rpaths = self.tools.rpaths(binary)
            self.tools.rewrite(
                binary, new_id=f"@rpath/{binary.parent.name}/{binary.name}",
                changes={d: remap[d] for d in self.tools.deps(binary) if d in remap},
                delete_rpaths=[rp for rp in rpaths if rp == "@loader_path"],
                add_rpaths=[rp for rp in FRAMEWORK_RPATHS if rp not in rpaths])
        changes = {d: remap[d] for d in self.tools.deps(executable) if d in remap}
        if changes:
            self.tools.remove_signature(executable)
            self.tools.rewrite(executable, new_id=None, changes=changes, delete_rpaths=[], add_rpaths=[])
        return sorted(stems.values())

    def verify_wrapped(self, frameworks: Path, executable: Path) -> None:
        """App Store layout: no loose dylib, no @rpath/lib*.dylib load command, every binary resolves its siblings."""
        loose = sorted(p.name for p in frameworks.glob("*.dylib"))
        if loose:
            raise PackError(f"--app-store: loose dylib(s) left in Frameworks/: {', '.join(loose[:5])}")
        for binary in embedded_binaries(frameworks) + [executable]:
            dangling = [d for d in self.tools.deps(binary) if LOOSE_ENGINE_DEP_RE.match(d)]
            if dangling:
                raise PackError(f"--app-store: {binary.name} still loads {', '.join(dangling[:3])}")
            if binary != executable:
                ident = f"@rpath/{binary.parent.name}/{binary.name}"
                if self.tools.install_name(binary) != ident:
                    raise PackError(f"--app-store: {binary.name} install name must be {ident}")
            if "@executable_path/Frameworks" not in self.tools.rpaths(binary):
                raise PackError(f"--app-store: {binary.name} lacks LC_RPATH @executable_path/Frameworks")

    def embed_engine(self, app: Path, info: dict, executable: Path, engine_dir: Path | None, modules: list[GameModule],
                     *, universal_vm: bool, keep_fallback_backends: bool, app_store: bool) -> set[str]:
        """Copies the engine (+ game) dylibs into app/Frameworks, rewrites them to @rpath and, for App Store, wraps them
        into .framework bundles. Shared with tools/ios/archive_appstore.py. Returns the embedded dylib names."""
        frameworks = app / "Frameworks"
        frameworks.mkdir(exist_ok=True)

        engine_libs: dict[str, Path] = {}
        aliases: dict[str, str] = {}
        if engine_dir is not None:
            self.log(f"==> Collecting engine dylibs from {engine_dir}")
            engine_libs, aliases = self.collect_engine(engine_dir, keep_fallback_backends=keep_fallback_backends)
        if universal_vm:
            missing = [n for n in UNIVERSAL_VM_LIBS if n not in engine_libs]
            if missing:
                raise PackError(f"--universal-vm: engine dir lacks {', '.join(missing)}")

        to_embed: dict[str, Path] = dict(engine_libs)
        for module in modules:
            for dylib_name, dylib_src in sorted(module.all_dylibs().items()):
                self.check_ios_arm64(dylib_src, "game dylib")
                if dylib_name in to_embed:
                    if sha256(to_embed[dylib_name]) == sha256(dylib_src):
                        self.log(f"   dedup {dylib_name} (identical to already staged copy)")
                        continue
                    raise PackError(f"{dylib_name} conflicts with an engine or other game library")
                if dylib_name != module.dylib_name:
                    self.log(f"   embed companion dylib {dylib_name} (from {module.game_id})")
                to_embed[dylib_name] = dylib_src

        for name, src in sorted(to_embed.items()):
            dst = frameworks / name
            shutil.copyfile(src, dst)
            dst.chmod(0o755)
        embedded = {p.name for p in frameworks.glob("*.dylib")}

        self.log(f"==> Rewriting install names for {len(to_embed)} dylib(s) -> @rpath")
        for name in sorted(to_embed):
            self.fixup(frameworks / name, is_dylib=True, embedded=embedded, aliases=aliases)
        if to_embed and "@executable_path/Frameworks" not in self.tools.rpaths(executable):
            self.tools.rewrite(executable, new_id=None, changes={}, delete_rpaths=[],
                               add_rpaths=["@executable_path/Frameworks"])

        if app_store:
            self.log("==> App Store: wrapping dylibs into .framework bundles (ITMS-90171)")
            wrapped = self.wrap_frameworks(frameworks, executable, info)
            self.log(f"   wrapped {len(wrapped)} framework(s)")
        return embedded

    def verify_embedded(self, frameworks: Path, executable: Path, *, universal_vm: bool, app_store: bool) -> None:
        self.log("==> Verifying arm64 iphoneos Mach-O + @rpath cleanliness")
        for dylib in embedded_binaries(frameworks):
            self.check_ios_arm64(dylib, "embedded dylib")
            self.verify_links(dylib, frameworks)
        self.verify_links(executable, frameworks)
        if app_store:
            self.verify_wrapped(frameworks, executable)
        if universal_vm:
            for lib, symbols in UNIVERSAL_VM_EXPORTS.items():
                missing = [s for s in symbols if s not in self.tools.exports(find_library(frameworks, lib))]
                if missing:
                    raise PackError(f"--universal-vm: {lib} does not export {', '.join(missing)}")

    def finalize_app_store(self, app: Path, info: dict) -> None:
        """Drops title catalogs, sets the Metal360AppStore Info.plist key (in `info`; the caller writes it) and refuses
        any file an App Store build must not ship."""
        for f in sorted(p for p in app.rglob("*.json") if CATALOG_RE.search(p.name)):
            self.log(f"==> App Store: dropping {f.relative_to(app)}")
            f.unlink()
        info[APP_STORE_INFO_KEY] = True
        bad = app_store_violations(app)
        if bad:
            raise PackError(f"--app-store: the app still holds {len(bad)} disallowed file(s): {', '.join(bad[:5])}")

    # ---- main entry ----

    def pack(
        self,
        *,
        base_ipa: Path,
        output: Path,
        engine_dir: Path | None,
        game_modules: list[Path],
        shader_specs: list[str] = (),
        shader_seed_dirs: list[Path] = (),
        seed_specs: list[str] = (),
        data_specs: list[str] = (),
        standalone: bool = False,
        bundle_id: str | None = None,
        display_name: str | None = None,
        icon: Path | None = None,
        embed_m360: Path | None = None,
        universal_vm: bool = False,
        keep_fallback_backends: bool = False,
        app_store: bool = False,
    ) -> PackResult:
        if not base_ipa.is_file():
            raise PackError(f"--base-ipa not found: {base_ipa}")
        if app_store and not universal_vm:
            raise PackError("--app-store needs --universal-vm")
        if app_store and (shader_specs or shader_seed_dirs or seed_specs or data_specs):
            raise PackError("--app-store ships the engine only: no shader prebuilds, shader seeds, seed saves or bundled data")
        if universal_vm and (game_modules or standalone):
            raise PackError("--universal-vm packs no game modules and cannot be --standalone")
        if universal_vm and engine_dir is None:
            raise PackError("--universal-vm needs --engine-dylib-dir")
        modules = [load_game_module(p) for p in game_modules]
        if standalone and len(modules) != 1:
            raise PackError(f"--standalone needs exactly one --game-module (got {len(modules)})")
        if not standalone and (bundle_id or display_name or icon or embed_m360):
            raise PackError("--bundle-id, --display-name, --icon and --embed-m360 need --standalone")
        if embed_m360 is not None:
            if not embed_m360.is_file():
                raise PackError(f"--embed-m360 not found: {embed_m360}")
            if titleid_of(embed_m360) not in (None, modules[0].title_id):
                raise PackError(f"--embed-m360 {embed_m360.name} is for title {titleid_of(embed_m360)}, "
                                f"not {modules[0].title_id}")
        ids = [m.game_id for m in modules]
        if len(set(ids)) != len(ids):
            raise PackError(f"duplicate game module ids: {ids}")
        if modules and engine_dir is None:
            raise PackError("--engine-dylib-dir is required when packing game modules")
        shaders = assign_dirs(list(shader_specs), modules, "game_id", "--shader-prebuild-dir")
        seeds = assign_dirs(list(seed_specs), modules, "title_id", "--seed-support-dir")
        datas = assign_dirs(list(data_specs), modules, "game_id", "--bundled-data-dir")
        resolved_seed_dirs: list[Path] = []
        for raw_seed_dir in shader_seed_dirs:
            seed_dir = Path(raw_seed_dir).expanduser()
            if not seed_dir.is_dir():
                raise PackError(f"--shader-seed-dir: directory not found: {seed_dir}")
            resolved_seed_dirs.append(seed_dir)

        result = PackResult(output=output, games=ids)
        with tempfile.TemporaryDirectory(prefix="metal360-pack-") as tmp:
            stage = Path(tmp)
            self.log(f"==> Extracting {base_ipa.name}")
            app = extract_ipa(base_ipa, stage)
            for sig in app.rglob("_CodeSignature"):
                shutil.rmtree(sig, ignore_errors=True)
            info_path = app / "Info.plist"
            with info_path.open("rb") as fh:
                info = plistlib.load(fh)
            executable = app / info.get("CFBundleExecutable", app.stem)
            self.check_ios_arm64(executable, "app executable")

            frameworks = app / "Frameworks"
            embedded = self.embed_engine(app, info, executable, engine_dir, modules, universal_vm=universal_vm,
                                         keep_fallback_backends=keep_fallback_backends, app_store=app_store)

            for module in modules:
                mod_dir = app / "GameModules" / module.game_id
                mod_dir.mkdir(parents=True, exist_ok=True)
                (mod_dir / "GameModule.json").write_text(
                    json.dumps(module.manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
                for art in module.artwork_files:
                    shutil.copyfile(art, mod_dir / art.name)
            for gid, src in sorted(shaders.items()):
                self.log(f"==> Shader prebuild -> ShaderPrebuild/{gid}/")
                copy_tree(src, app / "ShaderPrebuild" / gid)
            for support, src in sorted(seeds.items()):
                self.log(f"==> Seed support -> SeedSupport/{support}/ (first launch, non-destructive)")
                copy_tree(src, app / "SeedSupport" / support)
                result.seeded_support.append(support)
            for gid, src in sorted(datas.items()):
                self.log(f"==> Bundled read-only data -> Data/{gid}/")
                copy_tree(src, app / "Data" / gid)
            if resolved_seed_dirs:
                seed_dest = app / "shader_seed"
                seed_dest.mkdir(parents=True, exist_ok=True)
                copied_seeds: set[str] = set()
                for seed_dir in resolved_seed_dirs:
                    for src_file in sorted(seed_dir.rglob("*")):
                        if not src_file.is_file():
                            continue
                        name_lower = src_file.name.lower()
                        if not (name_lower.endswith(".xsh") or name_lower.endswith(".metal.xpso")):
                            continue
                        rel = src_file.relative_to(seed_dir)
                        dst_file = seed_dest / rel
                        dst_file.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(src_file, dst_file)
                        copied_seeds.add(rel.as_posix())
                result.shader_seeds = sorted(copied_seeds)
                self.log(f"==> Shader seed -> shader_seed/ ({len(result.shader_seeds)} file(s))")

            self.verify_embedded(frameworks, executable, universal_vm=universal_vm, app_store=app_store)

            pack_manifest = {
                "schema": 1,
                "app": app.name,
                "games": [
                    {
                        "id": m.game_id,
                        "titleId": m.title_id,
                        "displayName": m.manifest["displayName"],
                        "dylib": m.dylib_name,
                        "companionDylibs": sorted(m.companion_dylibs.keys()),
                        "artwork": [a.name for a in m.artwork_files],
                        "sha256": sha256(frameworks / m.dylib_name),
                        "shaderPrebuild": m.game_id in shaders,
                        "seedSupport": m.title_id in seeds,
                        "bundledData": m.game_id in datas,
                    }
                    for m in modules
                ],
                "frameworks": [
                    {"name": p.relative_to(frameworks).as_posix(), "sha256": sha256(p)} for p in embedded_binaries(frameworks)
                ],
                "shaderSeedFiles": result.shader_seeds,
                "entrySymbol": "rex_ios_run_title_vm" if universal_vm else "rex_ios_run_title",
                "universalVM": universal_vm,
                "touchABI": ["rex_touch_input_set", "rex_touch_input_clear"],
            }
            (app / "manifest.ios.json").write_text(json.dumps(pack_manifest, indent=2, sort_keys=True) + "\n",
                                                  encoding="utf-8")

            info["Metal360EmbeddedGames"] = ids
            if app_store:
                self.finalize_app_store(app, info)
            if standalone:
                module = modules[0]
                name = display_name or module.manifest["displayName"]
                info.update({"CFBundleDisplayName": name, "CFBundleName": name,
                             "CFBundleIdentifier": bundle_id or default_bundle_id(module.title_id),
                             "Metal360StandaloneTitleID": module.title_id})
                if embed_m360 is not None:
                    self.log(f"==> Embedding {embed_m360.name} -> GameData/{module.title_id}.m360 (stored, uncompressed)")
                    game_data = app / "GameData"
                    game_data.mkdir(exist_ok=True)
                    link_or_copy(embed_m360, game_data / f"{module.title_id}.m360")
                icon_src = icon
                if icon_src is None and embed_m360 is not None:
                    icon_src = extract_m360_cover(embed_m360, Path(tmp))
                    if icon_src is not None:
                        self.log("==> Using meta/cover from the .m360 as the app icon")
                if icon_src is not None:
                    self.log(f"==> Generating app icons from {icon_src.name}")
                    icons = generate_icons(icon_src, app)
                    info["CFBundleIcons"] = icons
                    info["CFBundleIcons~ipad"] = icons
                result.display_name = name
            with info_path.open("wb") as fh:
                plistlib.dump(info, fh, fmt=plistlib.FMT_XML, sort_keys=True)
            self.tools.plutil_lint(info_path)

            self.log(f"==> Writing unsigned IPA -> {output}")
            write_ipa(stage, output)
            result.embedded = sorted(embedded)
        return result


def build_base_ipa(dest: Path) -> Path:
    script = SCRIPT_DIR / "build_ios_ipa.sh"
    subprocess.run(["bash", str(script), str(dest)], check=True)
    return dest


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--base-ipa", type=Path, help="unsigned Metal360Launcher.ipa (built via build_ios_ipa.sh if omitted)")
    ap.add_argument("--engine-dylib-dir", type=Path, help="directory of arm64-iphoneos lib*.dylib engine libraries")
    ap.add_argument("--game-module", "--game-dir", dest="game_module", type=Path, action="append", default=[],
                    help="GameModule.json or its directory (with libgame_<id>.dylib); repeatable")
    ap.add_argument("--shader-prebuild-dir", action="append", default=[], metavar="[ID=]DIR")
    ap.add_argument("--shader-seed-dir", type=Path, action="append", default=[], metavar="DIR",
                    help="directory containing *.xsh / *.metal.xpso shader seeds copied into shader_seed/; repeatable")
    ap.add_argument("--seed-support-dir", action="append", default=[], metavar="[TITLE_ID=]DIR")
    ap.add_argument("--bundled-data-dir", action="append", default=[], metavar="[ID=]DIR",
                    help="read-only retail data packed into Data/<id>/ (personal sideload builds only)")
    ap.add_argument("--standalone", action="store_true",
                    help="single-game app: exactly one --game-module; own name, bundle id and icon; starts straight "
                         "into the game")
    ap.add_argument("--bundle-id", help="standalone bundle id (default io.metal360.game.<title_id_lower>)")
    ap.add_argument("--display-name", help="standalone Home Screen name (default: the game's displayName)")
    ap.add_argument("--icon", type=Path, help="standalone icon image (PNG/JPEG, center-cropped square)")
    ap.add_argument("--embed-m360", type=Path,
                    help="standalone: ship this .m360 inside the app as GameData/<TITLE_ID>.m360 (stored, uncompressed); "
                         "its meta/cover becomes the icon unless --icon is given")
    ap.add_argument("--universal-vm", action="store_true",
                    help=f"engine-only app with no game dylibs; imported .m360 files run on the zero-JIT VM "
                         f"(default output {UNIVERSAL_IPA_NAME})")
    ap.add_argument("--keep-fallback-backends", action="store_true",
                    help="also embed " + " and ".join(FALLBACK_BACKENDS) + " (iOS never loads them)")
    ap.add_argument("--app-store", action="store_true",
                    help="with --universal-vm: App Store build (no title catalog, no game content, empty library; "
                         f"default output {APP_STORE_IPA_NAME})")
    ap.add_argument("--output", type=Path, help="output .ipa (default: next to base ipa, suffixed with game ids)")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        base = args.base_ipa
        with tempfile.TemporaryDirectory(prefix="metal360-base-") as tmp:
            if base is None:
                base = build_base_ipa(Path(tmp) / "Metal360Launcher.ipa")
            loaded = [load_game_module(p) for p in args.game_module]
            ids = [m.game_id for m in loaded]
            if args.standalone and len(loaded) != 1:
                raise PackError(f"--standalone needs exactly one --game-module (got {len(loaded)})")
            out_dir = args.base_ipa.parent if args.base_ipa else Path(tempfile.gettempdir()) / "metal360" / "launcher"
            if args.app_store:
                default_name = APP_STORE_IPA_NAME
            elif args.universal_vm:
                default_name = UNIVERSAL_IPA_NAME
            elif args.standalone:
                default_name = safe_filename(args.display_name or loaded[0].manifest["displayName"]) + ".ipa"
            else:
                default_name = f"Metal360Launcher{''.join('-' + i for i in ids)}.ipa"
            output = args.output or out_dir / default_name
            result = Packer().pack(
                base_ipa=base,
                output=output,
                engine_dir=args.engine_dylib_dir,
                game_modules=args.game_module,
                shader_specs=args.shader_prebuild_dir,
                shader_seed_dirs=args.shader_seed_dir,
                seed_specs=args.seed_support_dir,
                data_specs=args.bundled_data_dir,
                standalone=args.standalone,
                bundle_id=args.bundle_id,
                display_name=args.display_name,
                icon=args.icon,
                embed_m360=args.embed_m360,
                universal_vm=args.universal_vm,
                keep_fallback_backends=args.keep_fallback_backends,
                app_store=args.app_store,
            )
    except PackError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(f"==> Done: {result.output} ({len(result.embedded)} dylibs, games: {', '.join(result.games) or 'none'})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
