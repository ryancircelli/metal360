# SPDX-License-Identifier: 0BSD
"""`metal360 build`, stages 1-5 of docs/DESIGN.md section 4: prerequisites,
identify, choose package, lay out game data / DLC / title updates. Later stages
(forks, codegen, compile, pack) belong to other streams."""

from __future__ import annotations

import argparse
import json
import shutil
import sys
from pathlib import Path

from metal360 import doctor, identify, ios_build, layout, packages, discs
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


def check_preserve_update_allowed(manifest: packages.Manifest | None, identity: str | None) -> None:
    """Validate --preserve-update-from against the package manifest's [migrate] capability."""
    if manifest is None:
        raise Metal360Error(
            "--preserve-update-from requires a package manifest with [migrate].allow_preserve_update = true.",
            Exit.USAGE,
        )
    migrate = manifest.migrate
    if not migrate.get("allow_preserve_update", False):
        raise Metal360Error(
            f"Package {manifest.id} does not allow --preserve-update-from "
            "(declare [migrate].allow_preserve_update = true in its manifest).",
            Exit.USAGE,
        )
    allowed_identities = migrate.get("preserve_update_identities") or []
    if allowed_identities and identity not in allowed_identities:
        names = ", ".join(allowed_identities)
        raise Metal360Error(
            f"--preserve-update-from for package {manifest.id} requires --identity to be one of: {names}.",
            Exit.USAGE,
        )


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


def choose_package(ident: identify.Identity, root: Path, args: argparse.Namespace) -> dict:
    """Stage 3: the index match (or --package), or the generic one. Checks the executable hash when the
    package manifest is available locally."""
    entries = packages.load_index(root / "packages" / "index.toml")
    if args.generic:
        return {"id": "generic", "status": "generic", "manifest_checked": False}
    entry = None
    if args.package:
        pp = Path(args.package)
        if pp.exists():
            manifest_path = pp / "metal360-package.toml" if pp.is_dir() else pp
            m = packages.load_manifest(manifest_path)
            return _check_exe(ident, m, str(manifest_path))
        entry = next((e for e in entries if e.id == args.package), None)
        if not entry:
            raise Metal360Error(f"No package named '{args.package}'. Run: metal360 packages list", Exit.USAGE)
        if ident.title_id not in entry.title_ids:
            raise Metal360Error(f"Package {entry.id} is for title {','.join(entry.title_ids)}, not {ident.title_id}.",
                                Exit.INPUT_REFUSED)
    else:
        entry = packages.match_title(entries, ident.title_id)
        if entry is None:   # no package is needed: modules and optional overrides are discovered from the game
            return {"id": "generic", "status": "auto-discovered", "manifest_checked": False}
    if entry.repo and getattr(args, "dry_run", False):
        return {"id": entry.id, "status": entry.status, "manifest_checked": False}  # a dry run fetches nothing
    if entry.repo:
        from metal360.cli import cache_root
        manifest_file = packages.fetch_external(entry, cache_root()) / "metal360-package.toml"
    else:
        manifest_file = root / entry.path / "metal360-package.toml"
    if entry.repo and not manifest_file.is_file():
        raise Metal360Error(f"Package {entry.id} at {entry.repo}@{entry.commit[:12]} has no "
                            f"{entry.subdir}/metal360-package.toml.", Exit.DEPENDENCY)
    if manifest_file.is_file():
        return _check_exe(ident, packages.load_manifest(manifest_file), str(manifest_file), entry.status)
    return {"id": entry.id, "status": entry.status, "manifest_checked": False}


def _check_exe(ident: identify.Identity, m: packages.Manifest, origin: str, status: str = "") -> dict:
    if ident.title_id not in m.title_ids:
        raise Metal360Error(f"Package {m.id} is for title {','.join(m.title_ids)}, not {ident.title_id}.",
                            Exit.INPUT_REFUSED)
    if ident.executable_sha256 not in m.accepted_sha256:
        known = ", ".join(label or sha[:8] for sha, label in sorted(m.accepted_sha256.items(), key=lambda kv: kv[1]))
        raise Metal360Error(
            f"This is title {ident.title_id} but its {ident.executable} (sha256 {ident.executable_sha256[:8]}…) is not a "
            f"version the {m.id} package knows. Supported: {known}.", Exit.INPUT_REFUSED)
    return {"id": m.id, "version": m.version, "status": status, "manifest_checked": True, "manifest": origin}


def _image_keys(args, root: Path):
    from metal360.cli import cache_root
    from metal360.formats import xex_image
    from metal360.pipeline import stages
    return xex_image.sdk_keys(stages.sdk_dir_for(args, root, cache_root())[0])


def run(args: argparse.Namespace, root: Path) -> int:
    if args.generic and args.package:
        raise Metal360Error("Use either --package or --generic, not both.", Exit.USAGE)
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
    pkg = choose_package(ident, root, args)
    manifest = packages.load_manifest(Path(pkg["manifest"])) if pkg.get("manifest") else None
    if getattr(args, "identity", None) and (args.generic or manifest is None):
        raise Metal360Error("--identity requires a package manifest.", Exit.USAGE)
    app_identity = packages.resolve_app_identity(manifest, getattr(args, "identity", None)) if manifest else {}
    for key in ("bundle_id", "bundle_name"):   # explicit flags beat the package and the derived defaults
        if getattr(args, key, None):
            app_identity[key] = getattr(args, key)
    args.app_identity_config = app_identity
    preserve_from = getattr(args, "preserve_update_from", None)
    if preserve_from:
        check_preserve_update_allowed(manifest, getattr(args, "identity", None))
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
    print(f"\nPlan: package {pkg['id']}" + (f" ({pkg['status']})" if pkg.get("status") else "")
          + f"; {len(sel.dlc)} DLC package(s); "
          + (f"title update version {sel.title_update.version} (its files, and its executable patches applied when the code is recompiled)" if sel.title_update else "no title update")
          + (f"; {len(media.games)} additional game disc(s); {len(media.content)} add-on disc package(s)" if media.games or media.content else "")
          + f"; work dir {work}")
    if manifest:
        print(f"App identity: {app_identity.get('bundle_name', manifest.name)}; bundle id "
              f"{packages.effective_bundle_id(manifest, app_identity)}; support folder "
              f"{ident.title_id}")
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
    app = stages.run(args, root, work, pkg, ident, cache_root())
    if not getattr(args, "keep_work", False):
        from metal360.pipeline import storage
        freed = storage.scrub_intermediates(work)
        print(f"Removed build intermediates ({freed / 2**30:.1f} GB); pass --keep-work to keep them.")
    print(f"App: {app}")
    return Exit.OK
