# SPDX-License-Identifier: 0BSD
"""`metal360 build`, stages 1-5 of docs/DESIGN.md section 4: prerequisites,
identify, lay out game data / DLC / title updates. Later stages
(forks, codegen, compile, pack) belong to other streams."""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

from metal360 import doctor, identify, ios_build, layout, discs
from metal360.errors import Exit, Metal360Error


def default_work(title_id: str) -> Path:
    return doctor.default_work_dir() / "work" / title_id


def owner_update_directory(source_app: Path) -> Path:
    """Validate and return an existing app's update folder; protected live owner paths are never read."""
    source_app = source_app.expanduser().resolve()
    protected = (Path.home() / "Games" / "Launchers").resolve(), (Path.home() / "Library" / "Application Support").resolve()
    if any(source_app == root or root in source_app.parents for root in protected):
        raise Metal360Error("--preserve-update-from must point to a clone, not a live install or support folder.",
                            Exit.INPUT_REFUSED)
    source = source_app / "Contents" / "Resources" / "data" / "update"
    if not source_app.name.endswith(".app") or not source.is_dir():
        raise Metal360Error(f"{source_app} has no Contents/Resources/data/update folder.", Exit.INPUT_REFUSED)
    if not any(item.is_file() and not item.is_symlink() for item in source.rglob("*")):
        raise Metal360Error(f"{source} contains no update files to preserve.", Exit.INPUT_REFUSED)
    return source


def preserve_update_assets(source_app: Path, update_dir: Path) -> int:
    """Copy missing update assets from an existing app without overwriting a selected title update."""
    source = owner_update_directory(source_app)
    copied = 0
    for item in sorted(source.rglob("*")):
        relative = item.relative_to(source)
        dest = update_dir / relative
        if item.is_dir() and not item.is_symlink():
            dest.mkdir(parents=True, exist_ok=True)
            continue
        if item.is_symlink():
            raise Metal360Error(f"unsupported symlink in update data: {relative}", Exit.INPUT_REFUSED)
        if not item.is_file():
            raise Metal360Error(f"unsupported update asset type: {item}", Exit.INPUT_REFUSED)
        if dest.exists():
            if layout.sha256_file(item) != layout.sha256_file(dest):
                raise Metal360Error(f"conflicting update asset {relative}; refusing to discard either version.",
                                    Exit.INPUT_REFUSED)
            continue
        dest.parent.mkdir(parents=True, exist_ok=True)
        if not layout.clone(item, dest):
            shutil.copy2(item, dest)
        copied += 1
    return copied


def _image_keys(args, root: Path):
    from metal360.cli import cache_root
    from metal360.formats import xex_image
    from metal360.pipeline import stages
    return xex_image.sdk_keys(stages.sdk_dir_for(args, root, cache_root())[0])


def run(args: argparse.Namespace, root: Path) -> int:
    if args.jobs is not None and args.jobs < 1:
        raise Metal360Error("--jobs must be 1 or more.", Exit.USAGE)
    ios_build.check_build_options(args)
    if not args.input.exists():
        raise Metal360Error(f"{args.input} does not exist.", Exit.INPUT_REFUSED)
    for flag, paths in (("--dlc", args.dlc), ("--title-update", args.title_update)):
        for p in paths:
            if not Path(p).exists():
                raise Metal360Error(f"{flag} {p} does not exist.", Exit.INPUT_REFUSED)

    # Stage 2 first for input errors (cheap, reads headers); stage 1 prerequisites before any heavy work.
    ident = identify.annotate(identify.read_identity(args.input), root)
    media = discs.plan(ident, list(getattr(args, "disc", [])),
                       lambda: _image_keys(args, root))
    app_identity = {key: getattr(args, key) for key in ("bundle_id", "bundle_name") if getattr(args, key, None)}
    args.app_identity_config = app_identity
    preserve_from = getattr(args, "preserve_update_from", None)
    if preserve_from:
        owner_update_directory(preserve_from)
    sel = layout.select_packages(ident.title_id, list(args.dlc), list(args.title_update), args.strict)
    work = args.work or default_work(ident.title_id)

    checks = doctor.run_checks(work_dir=work)
    failed = [c for c in checks if c.required and not c.ok]
    if failed and not args.dry_run:
        raise Metal360Error(failed[0].fix or f"{failed[0].name} check failed.", Exit.PREREQUISITES)

    for n in sel.notes:
        print(f"metal360: {n}", file=sys.stderr)
    print(identify.format_identity(ident))
    print(f"\nPlan: {len(sel.dlc)} DLC package(s); "
          + (f"title update version {sel.title_update.version} (its files, and its executable patches applied when the code is recompiled)" if sel.title_update else "no title update")
          + (f"; {len(media.games)} additional game disc(s); {len(media.content)} add-on disc package(s)" if media.games or media.content else "")
          + f"; work dir {work}")
    if preserve_from:
        print(f"Preserve existing update data from app clone: {preserve_from.expanduser().resolve()}")
    for item in media.content:
        print(f"  Add-on disc {item.kind}: {item.name or item.file}")
    if args.dry_run:
        for c in failed:
            print(f"metal360: prerequisite missing: {c.name}.", file=sys.stderr)
        return Exit.OK

    from metal360.pipeline import stages
    from metal360.cli import cache_root
    # Fetch the pinned forks and build the code generator before the long data layout, not after it.
    stages.ensure_tools(args, root, cache_root(), work)

    work.mkdir(parents=True, exist_ok=True)
    (work / "identity.json").write_text(json.dumps(ident.to_json(), indent=2))
    if media.content:
        add_dlc, add_updates = discs.extract_content(media, work / "disc-inputs")
        sel = layout.select_packages(ident.title_id, list(args.dlc) + add_dlc,
                                     list(args.title_update) + add_updates, args.strict)
        for note in sel.notes:
            print(f"metal360: {note}", file=sys.stderr)
    record = layout.lay_out(ident, sel, work, media=media)
    print("Game data " + ("already laid out (unchanged)." if record.get("skipped") else "laid out.")
          + ("" if record["cloned"] else " Note: this volume cannot clone files, so game data was copied."))
    if preserve_from:
        count = preserve_update_assets(preserve_from, work / "data" / "update")
        print(f"Preserved {count} existing app update asset(s).")
    app = stages.run(args, root, work, ident, cache_root())
    if not getattr(args, "keep_work", False):
        from metal360.pipeline import storage
        freed = storage.scrub_intermediates(work)
        print(f"Removed build intermediates ({freed / 2**30:.1f} GB); pass --keep-work to keep them.")
    print(f"App: {app}")
    return Exit.OK
