# SPDX-License-Identifier: 0BSD
"""Disk use of the work dir and cache: sizes, the heavy build intermediates, and `metal360 clean`."""

from __future__ import annotations

import os
import shutil
from pathlib import Path

# Relative to the work dir and to each mod-* sub work dir: compiled objects, CMake cache, generated sources.
INTERMEDIATES = ("build", "build-ios", "codegen/out")


def tree_bytes(p: Path) -> int:
    """Bytes in files under p (logical sizes; APFS clones count in full, so this over-reports shared blocks)."""
    if p.is_symlink() or not p.exists():
        return 0
    if p.is_file():
        return p.stat().st_size
    total = 0
    for root, _, files in os.walk(p):
        for f in files:
            try:
                total += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return total


def intermediate_dirs(work: Path) -> list[Path]:
    roots = [work] + sorted(p for p in work.glob("mod-*") if p.is_dir() and not p.is_symlink())
    return [r / rel for r in roots for rel in INTERMEDIATES if (r / rel).is_dir()]


def scrub_intermediates(work: Path) -> int:
    """Delete the heavy build intermediates (logs, manifests, data and analysis stay). Returns bytes freed."""
    freed = 0
    for d in intermediate_dirs(work):
        freed += tree_bytes(d)
        shutil.rmtree(d, ignore_errors=True)
    return freed


def clean_targets(work_root: Path, cache_root: Path, work: bool, cache: bool) -> list[Path]:
    out: list[Path] = []
    if work and work_root.is_dir():
        out.append(work_root)
    if cache and cache_root.is_dir():
        out += [p for p in sorted(cache_root.iterdir()) if p.resolve() != work_root.resolve()]
    return out


def clean(work_root: Path, cache_root: Path, work: bool, cache: bool, dry_run: bool) -> int:
    """Delete (or with dry_run only list) the work dir and/or cache contents. Returns reclaimable bytes."""
    total = 0
    for p in clean_targets(work_root, cache_root, work, cache):
        n = tree_bytes(p)
        total += n
        print(f"{'would delete' if dry_run else 'deleting'} {p} ({n / 2**30:.2f} GB)")
        if not dry_run:
            shutil.rmtree(p) if p.is_dir() and not p.is_symlink() else p.unlink()
    print(f"{'Reclaimable' if dry_run else 'Reclaimed'}: {total} bytes ({total / 2**30:.2f} GB)")
    return total
