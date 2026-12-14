# SPDX-License-Identifier: 0BSD
"""iOS targets of the CLI: `metal360 pack-ipa` (wraps apps/launcher/scripts/pack_ios_game_ipa.py) and the iOS half of
`metal360 build --target ios` (cross-compiled game dylibs packed into a standalone per-game .ipa)."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

from metal360.errors import Exit, Metal360Error

PACK_SCRIPT = Path("apps") / "launcher" / "scripts" / "pack_ios_game_ipa.py"


def add_pack_options(p: argparse.ArgumentParser, *, build: bool = False) -> None:
    """Options shared by `pack-ipa` and `build --target ios`."""
    p.add_argument("--base-ipa", type=Path, help="unsigned Metal360Launcher.ipa (built with build_ios_ipa.sh if omitted)")
    p.add_argument("--engine-dylib-dir", type=Path,
                   help="folder of arm64-iphoneos lib*.dylib engine libraries"
                   + (" (default: the ones built beside the game)" if build else ""))
    p.add_argument("--embed-m360", type=Path,
                   help="ship this .m360 inside the app as GameData/<TITLE_ID>.m360 (self-contained .ipa; "
                        "its cover art becomes the icon)")
    p.add_argument("--icon", type=Path, help="app icon image (PNG/JPEG, center-cropped square)")
    p.add_argument("--shader-seed-dir", type=Path, action="append", default=[],
                   help="folder of *.xsh / *.metal.xpso shader seeds to bundle (repeatable)")
    p.add_argument("--shader-prebuild-dir", action="append", default=[], metavar="[ID=]DIR",
                   help="prebuilt iOS shader cache folder to bundle (repeatable)")
    p.add_argument("--multi-game", action="store_true",
                   help="pack into the multi-game launcher instead of a standalone single-game app")


def add_pack_ipa_parser(sub, parser_class) -> None:
    p = sub.add_parser("pack-ipa", help="pack compiled iOS game dylibs into an unsigned .ipa (standalone or multi-game)")
    add_pack_options(p)
    p.add_argument("--standalone", action="store_true",
                   help="single-game app with its own name, bundle id and icon (needs exactly one --game-module)")
    p.add_argument("--game-module", type=Path, action="append", default=[],
                   help="GameModule.json or its folder (with libgame_<id>.dylib); repeatable without --standalone")
    p.add_argument("--bundle-id", help="standalone bundle id (default io.metal360.game.<title_id_lower>)")
    p.add_argument("--display-name", help="standalone Home Screen name (default: the game's displayName)")
    p.add_argument("--seed-support-dir", action="append", default=[], metavar="[TITLE_ID=]DIR")
    p.add_argument("--bundled-data-dir", action="append", default=[], metavar="[ID=]DIR")
    p.add_argument("--out", "--output", dest="out", type=Path, help="output .ipa (default: <DisplayName>.ipa when standalone)")


def pack_argv(args: argparse.Namespace, *, standalone: bool, game_modules: list[Path], out: Path | None,
              bundle_id: str | None = None, display_name: str | None = None) -> list[str]:
    """The pack_ios_game_ipa.py command line for the parsed options."""
    argv: list[str] = []
    if standalone:
        argv.append("--standalone")
    for flag, value in (("--base-ipa", args.base_ipa), ("--engine-dylib-dir", args.engine_dylib_dir),
                        ("--embed-m360", args.embed_m360), ("--icon", args.icon), ("--output", out),
                        ("--bundle-id", bundle_id), ("--display-name", display_name)):
        if value is not None:
            argv += [flag, str(value)]
    for module in game_modules:
        argv += ["--game-module", str(module)]
    for d in args.shader_seed_dir:
        argv += ["--shader-seed-dir", str(d)]
    for d in args.shader_prebuild_dir:
        argv += ["--shader-prebuild-dir", str(d)]
    for d in getattr(args, "seed_support_dir", []):
        argv += ["--seed-support-dir", d]
    for d in getattr(args, "bundled_data_dir", []):
        argv += ["--bundled-data-dir", d]
    return argv


def run_pack(root: Path, argv: list[str]) -> None:
    script = root / PACK_SCRIPT
    if not script.is_file():
        raise Metal360Error(f"Cannot find {PACK_SCRIPT} in {root}.", Exit.INTERNAL)
    if subprocess.run([sys.executable, str(script), *argv]).returncode != 0:
        raise Metal360Error("Packing the .ipa failed; see the error above.", Exit.INSTALL)


def cmd_pack_ipa(args: argparse.Namespace, root: Path) -> int:
    if not args.game_module:
        raise Metal360Error("pack-ipa needs at least one --game-module.", Exit.USAGE)
    if args.standalone and args.multi_game:
        raise Metal360Error("Use either --standalone or --multi-game, not both.", Exit.USAGE)
    if args.standalone and len(args.game_module) != 1:
        raise Metal360Error("--standalone needs exactly one --game-module.", Exit.USAGE)
    if not args.standalone and (args.bundle_id or args.display_name or args.icon or args.embed_m360):
        raise Metal360Error("--bundle-id, --display-name, --icon and --embed-m360 need --standalone.", Exit.USAGE)
    run_pack(root, pack_argv(args, standalone=args.standalone, game_modules=args.game_module, out=args.out,
                             bundle_id=args.bundle_id, display_name=args.display_name))
    return Exit.OK


# ---- metal360 build --target ios ----

def check_build_options(args: argparse.Namespace) -> None:
    """Refuses ios-only options on a macOS build, and the reverse, before any heavy work."""
    def opt(name):
        return getattr(args, name, None)
    ios_only = [f for f, v in (("--ios-sdk-dir", opt("ios_sdk_dir")), ("--engine-dylib-dir", opt("engine_dylib_dir")),
                               ("--base-ipa", opt("base_ipa")), ("--embed-m360", opt("embed_m360")), ("--icon", opt("icon")),
                               ("--shader-seed-dir", opt("shader_seed_dir")),
                               ("--shader-prebuild-dir", opt("shader_prebuild_dir")),
                               ("--multi-game", opt("multi_game"))) if v]
    target = opt("target") or "macos"
    if target != "ios" and ios_only:
        raise Metal360Error(f"{', '.join(ios_only)} only apply with --target ios.", Exit.USAGE)
    if target == "ios":
        if args.out and args.out.suffix != ".ipa":
            raise Metal360Error("With --target ios, --out must be an .ipa file path.", Exit.USAGE)
        for flag, path in (("--embed-m360", args.embed_m360), ("--icon", args.icon), ("--base-ipa", args.base_ipa)):
            if path is not None and not path.is_file():
                raise Metal360Error(f"{flag} {path} does not exist.", Exit.INPUT_REFUSED)


def ios_sdk_root(args: argparse.Namespace) -> str:
    """The iPhoneOS SDK: --ios-sdk-dir, else the one Xcode selects."""
    if args.ios_sdk_dir:
        if not args.ios_sdk_dir.is_dir():
            raise Metal360Error(f"--ios-sdk-dir {args.ios_sdk_dir} is not a folder.", Exit.INPUT_REFUSED)
        return str(args.ios_sdk_dir)
    r = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        raise Metal360Error("No iPhoneOS SDK found; install Xcode's iOS platform or pass --ios-sdk-dir.", Exit.PREREQUISITES)
    return r.stdout.strip()


def find_engine_dylib_dir(build_dir: Path) -> Path:
    """The folder of engine dylibs the iOS build produced (the one holding librexbase.dylib)."""
    hit = next(iter(sorted(build_dir.rglob("librexbase.dylib"))), None)
    if hit is None:
        raise Metal360Error(f"No engine dylibs (librexbase.dylib) under {build_dir}; pass --engine-dylib-dir.", Exit.BUILD)
    return hit.parent


def stage_module(dest: Path, *, game_id: str, display_name: str, title_id: str, executable: str, dylib: Path,
                 companions: list[tuple[str, Path]], extra_dylibs: list[Path], cover: Path | None) -> Path:
    """Writes <dest>/GameModule.json beside the game dylib(s), the layout pack_ios_game_ipa.py reads.
    `companions` are (xex file name, dylib) of the title's other executables (XamLoaderLaunchTitle targets)."""
    if not re.fullmatch(r"[a-z0-9][a-z0-9_.-]*", game_id):
        raise Metal360Error(f"Game id '{game_id}' cannot be used as an iOS module id (lowercase letters, digits, _ - .).",
                            Exit.INPUT_REFUSED)
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    own = f"libgame_{game_id}.dylib"
    shutil.copyfile(dylib, dest / own)
    launch = {executable.lower(): own}
    for xex, lib in companions:
        shutil.copyfile(lib, dest / lib.name)
        launch[xex.lower()] = lib.name
    for lib in extra_dylibs:
        shutil.copyfile(lib, dest / lib.name)
    manifest = {"id": game_id, "displayName": display_name, "titleId": title_id, "dylibName": own, "version": "0.1.0",
                "requiredAssetMarker": executable, "entrySymbol": "rex_ios_run_title", "gpuDriver": "metal",
                "extraArguments": [], "runOnMainThread": False}
    if companions:
        manifest["launchModules"] = launch
    (dest / "GameModule.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if cover is not None:
        shutil.copyfile(cover, dest / f"cover{cover.suffix.lower() or '.png'}")
    return dest


def pack_game(args: argparse.Namespace, root: Path, module_dir: Path, engine_dir: Path, out: Path) -> Path:
    """Runs the packer for one staged game module; returns the .ipa."""
    args.engine_dylib_dir = args.engine_dylib_dir or engine_dir
    run_pack(root, pack_argv(args, standalone=not args.multi_game, game_modules=[module_dir], out=out))
    return out
