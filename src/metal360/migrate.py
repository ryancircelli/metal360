# SPDX-License-Identifier: 0BSD
"""Declarative, idempotent, non-destructive one-time support-folder migration.

When a game switches from a legacy support folder (e.g. ``fh1-360`` or ``bo2-360-nx``)
to a unified support folder (e.g. ``fh1`` or ``bo2``), this module copies user saves,
settings, patches, mods, and shader caches into the unified folder once:

- Never deletes, renames, or modifies any legacy folder.
- Never overwrites an existing file in the unified folder (collision-safe).
- Never writes through a symlink in the destination tree.
- Writes an atomic ``.metal360-migrated.json`` marker on completion so repeated
  calls are fast no-ops.
"""

from __future__ import annotations

import hashlib
import json
import os
import plistlib
import re
import shutil
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

from metal360 import packages
from metal360.errors import Exit, Metal360Error

MARKER_FILENAME = ".metal360-migrated.json"
MARKER_SCHEMA = 1
CONFLICT_POLICIES = ("skip", "error")
_SAFE_FOLDER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._ -]*$")


@dataclass(frozen=True)
class MigrationPlan:
    package_id: str
    target_name: str
    target_dir: Path
    legacy_names: list[str]
    existing_legacy: list[str]
    already_migrated: bool
    marker_path: Path


@dataclass(frozen=True)
class MigrationResult:
    status: str  # "fresh" | "migrated" | "already_migrated" | "dry_run"
    package_id: str
    target_name: str
    target_dir: Path
    migrated_from: list[str] = field(default_factory=list)
    copied_files: list[str] = field(default_factory=list)
    skipped_identical: list[str] = field(default_factory=list)
    skipped_collisions: list[str] = field(default_factory=list)
    carried_shader_cache: bool = False
    marker_path: Path | None = None
    dry_run: bool = False


def default_support_root() -> Path:
    return Path.home() / "Library" / "Application Support"


def _validate_folder_name(name: str, label: str = "support folder name") -> str:
    if not isinstance(name, str) or not name or "/" in name or "\\" in name or name in (".", ".."):
        raise Metal360Error(f"Invalid {label}: {name!r}.", Exit.INPUT_REFUSED)
    if not _SAFE_FOLDER_RE.match(name):
        raise Metal360Error(f"Invalid {label}: {name!r}.", Exit.INPUT_REFUSED)
    return name


def _no_symlink_escape(root: Path, dest: Path) -> None:
    """Refuse to write through a symlink at root or anywhere between root and dest."""
    if root.is_symlink():
        raise Metal360Error(
            f"Support folder {root} is a symlink; refusing to migrate through it.",
            Exit.INPUT_REFUSED,
        )
    rel = dest.relative_to(root)
    cur = root
    for part in rel.parts:
        cur = cur / part
        if cur.is_symlink():
            raise Metal360Error(
                f"Destination path {rel.as_posix()} in {root} crosses a symlink; refusing to write through it.",
                Exit.INPUT_REFUSED,
            )


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _same_file(src: Path, dst: Path) -> bool:
    try:
        if src.stat().st_size != dst.stat().st_size:
            return False
        return _sha256_file(src) == _sha256_file(dst)
    except OSError:
        return False


def _iter_source_entries(src_root: Path, *, include_cache: bool) -> list[tuple[Path, Path]]:
    """Return sorted (relative_path, full_path) pairs for regular files and symlinks under src_root.

    Does not follow directory symlinks; skips the migration marker file.
    """
    entries: list[tuple[Path, Path]] = []
    for dirpath, dirnames, filenames in os.walk(src_root, followlinks=False):
        top = Path(dirpath)
        rel_top = top.relative_to(src_root)
        # Prune top-level cache/ when include_cache is False.
        if not include_cache and rel_top == Path(".") and "cache" in dirnames:
            dirnames.remove("cache")
        dirnames.sort()
        # Separate symlinked directories (treated as symlink entries) from real subdirs.
        real_dirs: list[str] = []
        for d in dirnames:
            full = top / d
            rel = full.relative_to(src_root)
            if full.is_symlink():
                entries.append((rel, full))
            else:
                real_dirs.append(d)
        dirnames[:] = real_dirs
        for name in sorted(filenames):
            full = top / name
            rel = full.relative_to(src_root)
            if rel == Path(MARKER_FILENAME):
                continue
            if not include_cache and rel.parts and rel.parts[0] == "cache":
                continue
            if full.is_symlink() or full.is_file():
                entries.append((rel, full))
    entries.sort(key=lambda pair: pair[0].as_posix())
    return entries


def _write_marker_atomic(marker_path: Path, payload: dict) -> None:
    tmp = marker_path.with_name(f"{marker_path.name}.tmp.{os.getpid()}")
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, marker_path)


def plan_support_migration(
    manifest: packages.Manifest,
    *,
    identity: str | None = None,
    support_root: Path | None = None,
) -> MigrationPlan:
    """Compute the declarative one-time support-folder migration plan for a package manifest."""
    root = Path(support_root) if support_root is not None else default_support_root()
    app_cfg = packages.resolve_app_identity(manifest, identity)
    target_name = _validate_folder_name(packages.effective_support_name(manifest, app_cfg), "target support folder")
    raw_legacy = list(manifest.migrate.get("legacy_support_names") or [])
    legacy_names: list[str] = []
    for name in raw_legacy:
        validated = _validate_folder_name(name, "legacy support folder")
        if validated != target_name and validated not in legacy_names:
            legacy_names.append(validated)
    target_dir = root / target_name
    marker_path = target_dir / MARKER_FILENAME
    existing_legacy = [
        name for name in legacy_names
        if (root / name).is_dir() and not (root / name).is_symlink()
    ]
    return MigrationPlan(
        package_id=manifest.id,
        target_name=target_name,
        target_dir=target_dir,
        legacy_names=legacy_names,
        existing_legacy=existing_legacy,
        already_migrated=marker_path.is_file(),
        marker_path=marker_path,
    )


def migrate_support_folder(
    target_name: str,
    legacy_names: list[str] | tuple[str, ...],
    *,
    support_root: Path | None = None,
    package_id: str = "",
    on_conflict: str = "skip",
    include_cache: bool = True,
    dry_run: bool = False,
    force: bool = False,
) -> MigrationResult:
    """Safely copy legacy support data into ``support_root / target_name`` once.

    Guarantees:
    - Idempotent: if ``<target>/.metal360-migrated.json`` already exists (and ``force=False``),
      returns ``status="already_migrated"`` without reading or modifying any files.
    - Fresh-install safe: if no legacy folder exists, returns ``status="fresh"`` without touching disk.
    - Non-destructive: legacy folders are never modified, renamed, or deleted.
    - Collision-safe: existing files in ``target_dir`` are NEVER overwritten. When ``on_conflict="skip"``
      (default), conflicting paths are left untouched in ``target_dir`` and recorded in
      ``skipped_collisions``; when ``on_conflict="error"``, the migration aborts before writing anything.
    """
    if on_conflict not in CONFLICT_POLICIES:
        raise Metal360Error(
            f"Unsupported on_conflict policy {on_conflict!r}; expected one of {', '.join(CONFLICT_POLICIES)}.",
            Exit.USAGE,
        )
    target_name = _validate_folder_name(target_name, "target support folder")
    root = Path(support_root) if support_root is not None else default_support_root()
    target_dir = root / target_name
    marker_path = target_dir / MARKER_FILENAME

    if target_dir.is_symlink():
        raise Metal360Error(
            f"Support folder {target_dir} is a symlink; refusing to migrate through it.",
            Exit.INPUT_REFUSED,
        )

    if marker_path.is_file() and not force:
        return MigrationResult(
            status="already_migrated",
            package_id=package_id,
            target_name=target_name,
            target_dir=target_dir,
            marker_path=marker_path,
            dry_run=dry_run,
        )

    candidates: list[str] = []
    for name in legacy_names:
        validated = _validate_folder_name(name, "legacy support folder")
        if validated != target_name and validated not in candidates:
            candidates.append(validated)

    existing_legacy = [
        name for name in candidates
        if (root / name).is_dir() and not (root / name).is_symlink()
    ]
    if not existing_legacy:
        return MigrationResult(
            status="fresh",
            package_id=package_id,
            target_name=target_name,
            target_dir=target_dir,
            dry_run=dry_run,
        )

    # Pre-flight scan across all legacy folders in priority order.
    planned_copies: list[tuple[str, Path, Path]] = []  # (rel_posix, src_path, dst_path)
    seen_rel: set[str] = set()
    skipped_identical: list[str] = []
    skipped_collisions: list[str] = []
    used_sources: list[str] = []

    for legacy_name in existing_legacy:
        src_root = root / legacy_name
        entries = _iter_source_entries(src_root, include_cache=include_cache)
        source_contributed = False
        for rel, src_path in entries:
            rel_key = rel.as_posix()
            if rel_key in seen_rel:
                continue
            seen_rel.add(rel_key)
            dst_path = target_dir / rel
            if target_dir.exists():
                _no_symlink_escape(target_dir, dst_path)

            if os.path.lexists(dst_path):
                if src_path.is_symlink() and dst_path.is_symlink():
                    if os.readlink(src_path) == os.readlink(dst_path):
                        skipped_identical.append(rel_key)
                    else:
                        skipped_collisions.append(rel_key)
                elif not src_path.is_symlink() and not dst_path.is_symlink() and dst_path.is_file() and _same_file(src_path, dst_path):
                    skipped_identical.append(rel_key)
                else:
                    skipped_collisions.append(rel_key)
            else:
                planned_copies.append((rel_key, src_path, dst_path))
                source_contributed = True
        if source_contributed or entries:
            used_sources.append(legacy_name)

    if on_conflict == "error" and skipped_collisions:
        sample = ", ".join(skipped_collisions[:5])
        raise Metal360Error(
            f"Refusing to overwrite existing unified support file(s) in {target_dir}: {sample}.",
            Exit.INPUT_REFUSED,
        )

    copied_rel = [rel_key for rel_key, _, _ in planned_copies]
    carried_cache = any(rel_key == "cache" or rel_key.startswith("cache/") for rel_key in copied_rel)

    if dry_run:
        return MigrationResult(
            status="dry_run",
            package_id=package_id,
            target_name=target_name,
            target_dir=target_dir,
            migrated_from=used_sources,
            copied_files=copied_rel,
            skipped_identical=skipped_identical,
            skipped_collisions=skipped_collisions,
            carried_shader_cache=carried_cache,
            marker_path=marker_path,
            dry_run=True,
        )

    target_dir.mkdir(parents=True, exist_ok=True)
    for rel_key, src_path, dst_path in planned_copies:
        _no_symlink_escape(target_dir, dst_path)
        dst_path.parent.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(dst_path):
            # Defensive double-check: never clobber an existing file.
            skipped_collisions.append(rel_key)
            continue
        if src_path.is_symlink():
            os.symlink(os.readlink(src_path), dst_path)
        else:
            shutil.copy2(src_path, dst_path)

    payload = {
        "schema": MARKER_SCHEMA,
        "package_id": package_id,
        "target_support_name": target_name,
        "migrated_from": used_sources,
        "migrated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "copied_files": copied_rel,
        "skipped_identical": skipped_identical,
        "skipped_collisions": skipped_collisions,
        "carried_shader_cache": carried_cache,
    }
    _write_marker_atomic(marker_path, payload)

    return MigrationResult(
        status="migrated",
        package_id=package_id,
        target_name=target_name,
        target_dir=target_dir,
        migrated_from=used_sources,
        copied_files=copied_rel,
        skipped_identical=skipped_identical,
        skipped_collisions=skipped_collisions,
        carried_shader_cache=carried_cache,
        marker_path=marker_path,
        dry_run=False,
    )


def migrate_for_manifest(
    manifest: packages.Manifest,
    *,
    identity: str | None = None,
    support_root: Path | None = None,
    on_conflict: str = "skip",
    include_cache: bool = True,
    dry_run: bool = False,
    force: bool = False,
) -> MigrationResult:
    """Run one-time support-folder migration declared by ``manifest`` for ``identity``."""
    plan = plan_support_migration(manifest, identity=identity, support_root=support_root)
    return migrate_support_folder(
        plan.target_name,
        plan.legacy_names,
        support_root=support_root,
        package_id=manifest.id,
        on_conflict=on_conflict,
        include_cache=include_cache,
        dry_run=dry_run,
        force=force,
    )


def migrate_from_app(
    app_path: Path,
    *,
    support_root: Path | None = None,
    on_conflict: str = "skip",
    include_cache: bool = True,
    dry_run: bool = False,
    force: bool = False,
) -> MigrationResult:
    """Run one-time support-folder migration using an app bundle's ``Contents/Info.plist``."""
    plist_path = Path(app_path) / "Contents" / "Info.plist"
    try:
        with plist_path.open("rb") as f:
            info = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException) as e:
        raise Metal360Error(f"Cannot read {plist_path}: {e}.", Exit.INPUT_REFUSED) from e
    game_id = info.get("Metal360Game") or ""
    target_name = info.get("Metal360SupportName") or game_id
    if not target_name:
        raise Metal360Error(f"{plist_path} has neither Metal360SupportName nor Metal360Game.", Exit.INPUT_REFUSED)
    raw_legacy = info.get("Metal360LegacySupportNames") or []
    if not isinstance(raw_legacy, list) or not all(isinstance(v, str) for v in raw_legacy):
        raise Metal360Error(f"{plist_path} has invalid Metal360LegacySupportNames.", Exit.INPUT_REFUSED)
    return migrate_support_folder(
        target_name,
        raw_legacy,
        support_root=support_root,
        package_id=game_id,
        on_conflict=on_conflict,
        include_cache=include_cache,
        dry_run=dry_run,
        force=force,
    )
