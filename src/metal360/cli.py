# SPDX-License-Identifier: 0BSD
"""Command-line entry point. Spec: docs/DESIGN.md section 4.

Every failure prints one sentence on stderr ("metal360: ...") and exits with a
code from metal360.errors.Exit."""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path

from metal360 import PACKAGE_API, __version__, build, catalog, compat, doctor, identify, m360, migrate_saves, packages, pins, titleid
from metal360.errors import Exit, Metal360Error
from metal360 import ios_build, split_screen


def repo_root() -> Path:
    """The metal360 checkout holding deps/, packages/ and compat/.

    0.x runs from a checkout (python -m metal360, or pipx install -e .).
    METAL360_ROOT overrides the search."""
    env = os.environ.get("METAL360_ROOT")
    if env:
        return Path(env)
    here = Path(__file__).resolve()
    for parent in here.parents:
        if (parent / "deps" / "pins.toml").is_file():
            return parent
    raise Metal360Error(
        "Cannot find the metal360 checkout (deps/pins.toml). Run from a checkout or set METAL360_ROOT.",
        Exit.INTERNAL)


def cache_root() -> Path:
    env = os.environ.get("METAL360_CACHE")
    return Path(env) if env else doctor.default_work_dir()


class _Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:  # one sentence, exit 2
        raise Metal360Error(message[0].upper() + message[1:] + ("" if message.endswith(".") else "."), Exit.USAGE)


def build_parser() -> argparse.ArgumentParser:
    p = _Parser(prog="metal360", description="Turn your own Xbox 360 game into a native Mac app (Metal).")
    p.add_argument("--version", action="version", version=f"metal360 {__version__}")
    sub = p.add_subparsers(dest="command", required=True, parser_class=_Parser)

    d = sub.add_parser("doctor", help="check prerequisites")
    d.add_argument("--json", action="store_true")
    d.add_argument("--with", dest="extras", action="append", default=[], choices=["dxc"],
                   help="also check a tool some packages need")

    i = sub.add_parser("identify", help="print title id, executable hash, package and compatibility level")
    i.add_argument("input", type=Path)

    b = sub.add_parser("build", help="build a Mac app from a disc image or game folder")
    b.add_argument("input", type=Path, help="disc image (.iso) or extracted game folder")
    b.add_argument("--disc", action="append", default=[], type=Path,
                   help="additional game or add-on disc image/folder (repeatable)")
    b.add_argument("--dlc", action="append", default=[], type=Path)
    b.add_argument("--title-update", action="append", default=[], type=Path)
    b.add_argument("--out", type=Path)
    b.add_argument("--work", type=Path)
    b.add_argument("--package")
    b.add_argument("--identity", help="named app identity from the package manifest (default: package identity)")
    b.add_argument("--bundle-id", help="macOS app bundle id (default: io.metal360.<game id>); keeps an older app's identity")
    b.add_argument("--bundle-name", help="macOS app name (default: the title's name from the compatibility list)")
    b.add_argument("--preserve-update-from", type=Path,
                   help="clone existing Resources/data/update files from an app bundle into the new package; pass an app clone")
    b.add_argument("--generic", action="store_true")
    b.add_argument("--sdk-dir", type=Path)
    b.add_argument("--jobs", type=int)
    b.add_argument("--patches", action="append", default=[], type=Path,
                   help="folder of Xenia Canary game patch files to bundle (code patches are built in); repeatable")
    b.add_argument("--keep-going", action="store_true")
    b.add_argument("--keep-work", action="store_true",
                   help="keep the build objects, CMake cache and generated sources after a successful build "
                        "(default: delete them; they are several GB per game)")
    b.add_argument("--strict", action="store_true")
    b.add_argument("--unoptimised", action="store_true",
                   help="developer only: no derived optimisations (all games alike; release gates refuse it)")
    b.add_argument("--dry-run", action="store_true")
    b.add_argument("--shader-set", type=Path, action="append",
                   help="folder with a stored shader set (<TITLE>.xsh, <TITLE>.metal.xpso), or an app whose shipped "
                        "set is used; repeat to prebuild the union; with --shader-prebuild only; default: the played "
                        "profile's cache/shaders/shareable")
    # Stage 8b launches the packed app and (without --shader-set) reads the played profile's support folder, so a
    # normal build never runs it: builds stay reproducible, fast and offline. Runtime shader caches live outside the
    # signed bundle (metal360.cache_paths). --shader-prebuild opts in to bundling an offline seed.
    pre = b.add_mutually_exclusive_group()
    pre.add_argument("--shader-prebuild", dest="shader_prebuild", action="store_true", default=False,
                     help="opt in to stage 8b: launch the packed app headless once and bundle a shader prebuild")
    pre.add_argument("--no-shader-prebuild", dest="shader_prebuild", action="store_false",
                     help="skip stage 8b (the default; kept for existing scripts)")

    b.add_argument("--target", choices=["macos", "ios"], default="macos",
                   help="macos: a Mac .app (default). ios: a standalone per-game unsigned .ipa (--out is the .ipa path)")
    b.add_argument("--ios-sdk-dir", type=Path, help="with --target ios: iPhoneOS SDK folder (default: Xcode's)")
    ios_build.add_pack_options(b, build=True)

    sp = sub.add_parser("shader-prebuild", help="stage 8b alone: prebuild the shaders of a built app")
    sp.add_argument("app", type=Path)
    sp.add_argument("--shader-set", type=Path, action="append")
    sp.add_argument("--work", type=Path, help="scratch folder (default: a temporary one)")

    pk = sub.add_parser("packages", help="inspect the game package index")
    pks = pk.add_subparsers(dest="packages_command", required=True, parser_class=_Parser)
    pks.add_parser("list")
    info = pks.add_parser("info")
    info.add_argument("id")
    fetch = pks.add_parser("fetch")
    fetch.add_argument("id")

    dp = sub.add_parser("deps", help="pinned forks")
    dps = dp.add_subparsers(dest="deps_command", required=True, parser_class=_Parser)
    dps.add_parser("status")
    dps.add_parser("fetch").add_argument("--reverify", action="store_true", help="re-check cached commits against the pins")

    c = sub.add_parser("compat", help="show the compatibility list")
    c.add_argument("--json", action="store_true")
    c.add_argument("--markdown", action="store_true", help="print docs/compat.md")
    c.add_argument("title_id", nargs="?")

    ms = sub.add_parser("migrate-saves", help="move old support folders (bo2-360-nx, nfsmw, ...) to <title_id>/")
    ms.add_argument("--support-root", type=Path, default=Path.home() / "Library" / "Application Support",
                    help="folder holding the support folders (default: ~/Library/Application Support)")
    ms.add_argument("--apply", action="store_true", help="do it (the default is a dry run)")

    cl = sub.add_parser("clean", help="delete metal360's own work dir and/or cache")
    cl.add_argument("--work", action="store_true")
    cl.add_argument("--cache", action="store_true")
    cl.add_argument("--dry-run", action="store_true", help="list what would be deleted and the bytes reclaimable")

    sub.add_parser("version", help="print versions and the pinned SDK commit")

    g = sub.add_parser("gate", help="test a built app through runq (harness/gates/gate.py)",
                       description="metal360 gate GAME [--app APP]: boot, then drive when a route exists. "
                                   "metal360 gate GAME GATE ...: one gate.py gate. metal360 gate replay BUILD_OR_WORK_DIR.")
    g.add_argument("game")
    g.add_argument("rest", nargs=argparse.REMAINDER, help="optional gate name, then gate.py options")

    ss = sub.add_parser("split-screen", help="create a launcher for 2 to 8 copies of a metal360 game app")
    ss.add_argument("game", type=Path, help="built metal360 game .app")
    ss.add_argument("--out", required=True, type=Path, help="launcher app to create")
    count = ss.add_mutually_exclusive_group(required=True)
    count.add_argument("--copies", type=int, help="fixed number of copies (2..8)")
    count.add_argument("--ask", action="store_true", help="ask for the number of copies when launched")

    pm = sub.add_parser("pack-m360", help="pack game/update/content assets into an seekable .m360 container (optionally block-compressed)")
    pm.add_argument("--data-dir", type=Path, help="data directory containing game/, optional update/, content/, disc2/, disc3/")
    pm.add_argument("--game-dir", type=Path, help="extracted game directory (mount 'game')")
    pm.add_argument("--iso", type=Path, help="GDFX/XISO disc image (streamed into mount 'game')")
    pm.add_argument("--god", action="append", default=[], type=Path,
                    help="SVOD/GOD header file, folder, or Xbox 360 Content/<TitleID> tree (repeatable for multi-disc)")
    pm.add_argument("--stfs", action="append", default=[], type=Path,
                    help="STFS Title Update (000B0000 -> mount 'update') or DLC (00000002 -> mount 'content'); repeatable")
    pm.add_argument("--content-tree", type=Path,
                    help="Xbox 360 Content/0000000000000000/<TitleID>/ tree (auto-picks 00007000 GOD, 000B0000 TU, 00000002 DLCs)")
    pm.add_argument("--update-dir", type=Path, help="title update directory (mount 'update')")
    pm.add_argument("--content-dir", type=Path, help="XContent DLC directory (mount 'content')")
    pm.add_argument("--disc2-dir", type=Path, help="second game disc directory (mount 'disc2')")
    pm.add_argument("--disc3-dir", type=Path, help="third game disc directory (mount 'disc3')")
    pm.add_argument("--cover", type=Path, help="cover art PNG/JPEG stored in mount 'meta'")
    pm.add_argument(
        "--shader-seed-dir",
        action="append",
        default=[],
        type=Path,
        help="directory containing *.xsh / *.metal.xpso shader seeds stored under meta/shader_seed/ (repeatable)",
    )
    pm.add_argument(
        "--shader-prebuild-dir",
        action="append",
        default=[],
        type=Path,
        help="directory containing iOS shader prebuilds (*.ios.metallib, *.binarchive, *.ios-prebuild.json) "
        "stored under meta/shader_prebuild/ (repeatable)",
    )
    pm.add_argument("--game-id", default="", help="short game identifier (default: output file stem)")
    pm.add_argument("--title-id", default="", help="8-hex-digit Xbox 360 Title ID (auto-detected from XEX if omitted)")
    pm.add_argument("--display-name", default="", help="human-readable title name")
    pm.add_argument("--update-label", default="", help="optional title update label (e.g. TU2)")
    pm.add_argument("--compress", choices=m360.CODECS, default="none",
                    help="block-compress payloads (writes M360 v2; meta/* and tiny files stay raw); default none")
    pm.add_argument("--block-size", type=int, default=m360.DEFAULT_BLOCK_SIZE,
                    help="logical bytes per compressed block, power of two 4 KiB..16 MiB (default 65536)")
    pm.add_argument("--jobs", type=int, default=os.cpu_count() or 1, help="threads for block compression")
    pm.add_argument("-o", "--out", required=True, type=Path, help="output .m360 file path")

    ios_build.add_pack_ipa_parser(sub, _Parser)

    im = sub.add_parser("inspect-m360", help="inspect header and TOC metadata of an .m360 archive")
    im.add_argument("archive", type=Path)
    im.add_argument("--json", action="store_true")

    ct = sub.add_parser("catalog", help="Title Update / DLC catalog")
    ctsub = ct.add_subparsers(dest="catalog_command", required=True, parser_class=_Parser)
    cc = ctsub.add_parser("check", help="compare an .m360 against the catalog, or print a title's catalog entry")
    cc.add_argument("target", help="path to an .m360, or a title id such as 415608C3 [Name]")
    cc.add_argument("--online", action="store_true", help="also query XboxUnity update metadata (no downloads)")
    cc.add_argument("--json", action="store_true")

    vm = sub.add_parser("verify-m360", help="verify header, size, CRC32, entry bounds, and compressed blocks of an .m360 archive")
    vm.add_argument("archive", type=Path)
    vm.add_argument("--json", action="store_true")

    cm = sub.add_parser("compress-m360", help="re-pack an existing .m360 with lz4/zlib/none block compression (meta/* kept raw)")
    cm.add_argument("input", type=Path)
    cmo = cm.add_mutually_exclusive_group(required=True)
    cmo.add_argument("-o", "--out", type=Path, help="output .m360 path")
    cmo.add_argument("--in-place", action="store_true", help="replace the input atomically after verification")
    cm.add_argument("--compress", choices=m360.CODECS, default="lz4", help="target codec (default lz4; none writes v1)")
    cm.add_argument("--block-size", type=int, default=m360.DEFAULT_BLOCK_SIZE, help="logical bytes per block (default 65536)")
    cm.add_argument("--jobs", type=int, default=os.cpu_count() or 1, help="threads for block compression")

    mm = sub.add_parser(
        "merge-m360",
        help="crash-safe tail-append in-place merge of an add-on .m360, shader seeds/prebuilds, and/or cover art into a base .m360",
    )
    mm.add_argument("base", type=Path, help="existing base .m360 archive (modified in-place)")
    mm.add_argument("addon", nargs="?", default=None, type=Path, help="optional add-on .m360 archive (DLC / title update) to append")
    mm.add_argument(
        "--shader-seed-dir",
        action="append",
        default=[],
        type=Path,
        help="directory containing *.xsh / *.metal.xpso shader seeds to tail-append under meta/shader_seed/ (repeatable)",
    )
    mm.add_argument(
        "--shader-prebuild-dir",
        action="append",
        default=[],
        type=Path,
        help="directory containing iOS shader prebuilds (*.ios.metallib, *.binarchive, *.ios-prebuild.json) "
        "to tail-append under meta/shader_prebuild/ (repeatable)",
    )
    mm.add_argument("--cover", type=Path, default=None, help="cover art PNG/JPEG to tail-append under meta/cover.{png,jpg}")
    mm.add_argument("--json", action="store_true")
    return p


def cmd_gate(args: argparse.Namespace) -> int:
    import subprocess
    rest = list(args.rest)
    gate, game = ("replay", []) if args.game == "replay" else (
        rest.pop(0) if rest and not rest[0].startswith("-") else "check", [args.game])
    script = repo_root() / "harness" / "gates" / "gate.py"
    return subprocess.run([sys.executable, "-I", str(script), gate, *game, *rest]).returncode


def cmd_doctor(args: argparse.Namespace) -> int:
    checks = doctor.run_checks(extras=tuple(args.extras)) + doctor.dep_checks(repo_root(), cache_root())
    if args.json:
        print(json.dumps([c.__dict__ for c in checks], indent=2))
    else:
        width = max(len(c.name) for c in checks)
        for c in checks:
            mark = "ok  " if c.ok else ("FAIL" if c.required else "warn")
            print(f"{mark}  {c.name.ljust(width)}  {c.detail}")
        for c in checks:
            if not c.ok and c.fix:
                print(f"\n{c.fix}", file=sys.stderr)
    return Exit.OK if doctor.all_required_ok(checks) else Exit.PREREQUISITES


def cmd_version(_: argparse.Namespace) -> int:
    root = repo_root()
    sdk = pins.load(root / "deps" / "pins.toml")["rexglue-sdk"]
    print(f"metal360 {__version__}")
    print(f"package API {PACKAGE_API}")
    print(f"rexglue-sdk {sdk.commit[:12]} ({sdk.status}, game API {sdk.game_api})")
    return Exit.OK


def cmd_deps(args: argparse.Namespace) -> int:
    root = repo_root()
    all_pins = pins.load(root / "deps" / "pins.toml")
    if args.deps_command == "fetch":
        for name, state in pins.fetch_all(all_pins, cache_root(), reverify=args.reverify).items():
            print(f"{name}  {all_pins[name].commit[:12]}  {'already in the cache' if state == 'cached' else 'fetched'}")
        return Exit.OK
    missing = pins.missing_notices(all_pins, (root / "NOTICE").read_text(encoding="utf-8"))
    for p in all_pins.values():
        state = "fetched" if p.is_fetched(cache_root()) else "not fetched"
        print(f"{p.name}  {p.commit[:12]}  {p.status}  {p.licence}  {state}  {p.repo}")
    if missing:
        raise Metal360Error(f"NOTICE has no section for pinned dependency {', '.join(missing)}.", Exit.DEPENDENCY)
    return Exit.OK


def cmd_packages(args: argparse.Namespace) -> int:
    root = repo_root()
    entries = packages.load_index(root / "packages" / "index.toml")
    if args.packages_command == "list":
        for e in entries:
            where = e.path or f"{e.repo}@{e.commit[:12]}"
            print(f"{e.id}  {','.join(e.title_ids)}  {e.status}  {where}")
        return Exit.OK
    tid = titleid.parse(args.id)
    match = next((e for e in entries if e.id == args.id or (tid and tid in e.title_ids)), None)
    if not match:
        raise Metal360Error(f"No package named '{args.id}'. Run: metal360 packages list", Exit.USAGE)
    if args.packages_command == "info":
        print(json.dumps(match.__dict__, indent=2))
        return Exit.OK
    if not match.repo:
        print(f"{match.id} is in this repository ({match.path}); nothing to fetch.")
        return Exit.OK
    print(packages.fetch_external(match, cache_root()))
    return Exit.OK


def cmd_compat(args: argparse.Namespace) -> int:
    root = repo_root()
    entries = compat.load(root / "compat" / "compat.toml")
    if args.title_id:
        tid = titleid.parse(args.title_id) or args.title_id.upper()
        entries = [e for e in entries if e.title_id == tid]
        if not entries:
            raise Metal360Error(f"Title {tid} is not in the compatibility list.", Exit.USAGE)
    if args.markdown:
        sys.stdout.write(compat.render_markdown(entries))
    elif args.json:
        print(json.dumps([e.__dict__ for e in entries], indent=2))
    else:
        for e in entries:
            print(f"{e.title_id}  {compat.LEVEL_LABELS[e.level]:<21}  {e.name}")
    return Exit.OK


def cmd_migrate_saves(args: argparse.Namespace) -> int:
    if not args.support_root.is_dir():
        raise Metal360Error(f"{args.support_root} is not a folder.", Exit.INPUT_REFUSED)
    print(migrate_saves.format_results(migrate_saves.migrate(args.support_root, args.apply), args.apply))
    return Exit.OK


def cmd_clean(args: argparse.Namespace) -> int:
    from metal360.pipeline import storage
    if not (args.work or args.cache):
        raise Metal360Error("Say what to clean: --work and/or --cache.", Exit.USAGE)
    storage.clean(doctor.default_work_dir() / "work", cache_root(), args.work, args.cache, args.dry_run)
    return Exit.OK


def cmd_not_yet(args: argparse.Namespace) -> int:
    raise Metal360Error(
        f"metal360 {args.command} is not implemented yet in this version (follow-on: metal360-cli-build).",
        Exit.INTERNAL)


def cmd_identify(args: argparse.Namespace) -> int:
    ident = identify.annotate(identify.read_identity(args.input), repo_root())
    print(identify.format_identity(ident))
    return Exit.OK


def cmd_build(args: argparse.Namespace) -> int:
    return build.run(args, repo_root())


def cmd_split_screen(args: argparse.Namespace) -> int:
    output = split_screen.create_launcher(args.game, args.out, args.copies)
    print(output)
    return Exit.OK


def cmd_shader_prebuild(args: argparse.Namespace) -> int:
    import plistlib
    import tempfile
    from metal360 import prebuild
    info = plistlib.loads((args.app / "Contents" / "Info.plist").read_bytes())
    stored = prebuild.default_shader_set(info.get("Metal360SupportName") or info["Metal360Game"])
    shader_set = args.shader_set or ([stored] if stored else [])
    if not shader_set:
        raise Metal360Error("No stored shader set found; pass --shader-set.", Exit.USAGE)
    with tempfile.TemporaryDirectory() as tmp:
        ok = prebuild.run(args.app, args.work or Path(tmp), shader_set, "-", info["CFBundleExecutable"])
    return Exit.OK if ok else Exit.INSTALL


def cmd_pack_m360(args: argparse.Namespace) -> int:
    info = m360.pack_m360(
        args.out,
        data_dir=args.data_dir,
        game_dir=args.game_dir,
        iso=args.iso,
        gods=args.god or None,
        stfs_packages=args.stfs or None,
        content_tree=args.content_tree,
        update_dir=args.update_dir,
        content_dir=args.content_dir,
        disc2_dir=args.disc2_dir,
        disc3_dir=args.disc3_dir,
        cover=args.cover,
        shader_seed_dirs=args.shader_seed_dir or None,
        shader_prebuild_dirs=args.shader_prebuild_dir or None,
        game_id=args.game_id,
        title_id=titleid.parse(args.title_id) or args.title_id,
        display_name=args.display_name,
        update_label=args.update_label,
        compress=args.compress,
        block_size=args.block_size,
        jobs=args.jobs,
        progress=lambda msg: print(msg, flush=True),
    )
    print(m360.format_info(info, args.out))
    return Exit.OK


def _print_m360_info(info: m360.M360Info, path: Path, as_json: bool, verified: bool = False, check: dict | None = None) -> None:
    if as_json:
        payload = {
            "path": str(path),
            "verified": verified,
            "header": info.header.__dict__,
            "game_id": info.toc.game_id,
            "title_id": info.toc.title_id,
            "display_name": info.toc.display_name,
            "update_label": info.toc.update_label,
            "disc_count": info.toc.disc_count,
            "dlc_count": info.toc.dlc_count,
            "mounts": info.toc.mounts,
            "entry_count": len(info.toc.entries),
            "has_shader_seed": info.toc.has_shader_seed,
            "shader_seed_files": info.toc.shader_seed_files,
            "has_shader_prebuild": info.toc.has_shader_prebuild,
            "shader_prebuild_files": info.toc.shader_prebuild_files,
            "meta": info.meta_summary(),
            "mount_stats": {k: {"files": v[0], "bytes": v[1]} for k, v in info.mount_stats().items()},
            "logical_bytes": info.logical_total,
            "stored_bytes": info.stored_total,
            "codecs": info.codec_stats(),
        }
        if check is not None:
            payload["catalog_check"] = check
        print(json.dumps(payload, indent=2))
    else:
        print(m360.format_info(info, path))
        if check is not None:
            print(catalog.format_check(check))
        if verified:
            print("Status:       OK (header, size, CRC32, bounds, and non-overlap verified)")


def cmd_inspect_m360(args: argparse.Namespace) -> int:
    info = m360.inspect_m360(args.archive)
    try:
        check = catalog.compare_m360_against_catalog(info, catalog.load_catalog())
    except Metal360Error:
        check = None
    _print_m360_info(info, args.archive, args.json, verified=False, check=check)
    return Exit.OK


def cmd_catalog(args: argparse.Namespace) -> int:
    print(catalog.check_target(args.target, online=args.online, as_json=args.json))
    return Exit.OK


def cmd_verify_m360(args: argparse.Namespace) -> int:
    info = m360.verify_m360(args.archive)
    _print_m360_info(info, args.archive, args.json, verified=True)
    return Exit.OK


def cmd_merge_m360(args: argparse.Namespace) -> int:
    info = m360.merge_m360(
        args.base,
        args.addon,
        shader_seed_dirs=args.shader_seed_dir or None,
        shader_prebuild_dirs=args.shader_prebuild_dir or None,
        cover=args.cover,
        progress=None if args.json else (lambda msg: print(msg, flush=True)),
    )
    _print_m360_info(info, args.base, args.json, verified=True)
    return Exit.OK


def cmd_compress_m360(args: argparse.Namespace) -> int:
    t0 = time.monotonic()
    before, after = m360.compress_m360(
        args.input, args.out, compress=args.compress, block_size=args.block_size, jobs=args.jobs,
        in_place=args.in_place, progress=lambda msg: print(msg, flush=True))
    dt = max(time.monotonic() - t0, 1e-9)
    b, a = before.file_size, after.file_size
    print(f"Before: {m360.format_size(b)}  After: {m360.format_size(a)}  "
          f"Saved: {(b - a) / b * 100:.1f}%  Time: {dt:.1f}s  Throughput: {b / dt / 1e6:.0f} MB/s (input)")
    return Exit.OK


HANDLERS = {
    "doctor": cmd_doctor,
    "identify": cmd_identify,
    "build": cmd_build,
    "shader-prebuild": cmd_shader_prebuild,
    "packages": cmd_packages,
    "deps": cmd_deps,
    "compat": cmd_compat,
    "migrate-saves": cmd_migrate_saves,
    "clean": cmd_clean,
    "version": cmd_version,
    "gate": cmd_gate,
    "split-screen": cmd_split_screen,
    "pack-m360": cmd_pack_m360,
    "pack-ipa": lambda args: ios_build.cmd_pack_ipa(args, repo_root()),
    "inspect-m360": cmd_inspect_m360,
    "catalog": cmd_catalog,
    "verify-m360": cmd_verify_m360,
    "merge-m360": cmd_merge_m360,
    "compress-m360": cmd_compress_m360,
}


def main(argv: list[str] | None = None) -> int:
    try:
        args = build_parser().parse_args(argv)
        return int(HANDLERS[args.command](args))
    except Metal360Error as e:
        print(f"metal360: {e.message}", file=sys.stderr)
        return int(e.code)
    except KeyboardInterrupt:
        print("metal360: interrupted.", file=sys.stderr)
        return int(Exit.INTERRUPTED)
    except Exception as e:  # a bug: say so plainly
        print(f"metal360: internal error: {type(e).__name__}: {e}. Please file a bug.", file=sys.stderr)
        return int(Exit.INTERNAL)


def main_entry() -> None:
    sys.exit(main())
