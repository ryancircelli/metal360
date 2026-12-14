# SPDX-License-Identifier: 0BSD
"""`metal360 migrate-saves`: move old per-game support folders (bo2-360-nx, nfsmw, ...) to `<title_id>/`.

Dry run by default. Never overwrites: a file already present in the target stays, an identical source copy is
dropped, and a differing one is left where it is and reported. Symlinks are never followed or moved."""

from __future__ import annotations

import filecmp
import os
from dataclasses import dataclass, field
from pathlib import Path

from metal360 import titleid

# Old support folder names (package slugs and their "-360" forms) -> canonical title id.
LEGACY_NAMES = {
    "bo2-360-nx": "415608C3", "bo2-plain": "415608C3", "bo2": "415608C3",
    "nfsmw-360": "454107D9", "nfsmw": "454107D9",
    "halo3-360": "4D5307E6", "halo3": "4D5307E6",
    "fh1-360": "4D5309C9", "fh1": "4D5309C9",
    "bo1-360": "41560855", "bo1": "41560855",
    "gears-360": "4D5307D5", "gears": "4D5307D5",
    "fallout3-360": "425307D5", "fallout3": "425307D5",
    "me2-360": "454108CE", "me2": "454108CE",
    "ac1-360": "555307D4", "ac1": "555307D4",
    "nfshp-360": "45410903", "nfshp": "45410903",
    "nfsmw2012-360": "45410961", "nfsmw2012": "45410961",
}


@dataclass
class Result:
    source: Path
    target: Path
    moved: list[str] = field(default_factory=list)
    dropped_identical: list[str] = field(default_factory=list)
    collisions: list[str] = field(default_factory=list)
    skipped_symlinks: list[str] = field(default_factory=list)


def plan(support_root: Path) -> list[tuple[Path, Path]]:
    """(source, target) pairs: legacy-named folders and `<title_id> [name]` folders, in a stable order."""
    pairs = []
    for d in sorted(p for p in support_root.iterdir() if p.is_dir() and not p.is_symlink()):
        tid = LEGACY_NAMES.get(d.name) or titleid.parse(d.name)
        if tid and d.name != tid:
            pairs.append((d, support_root / tid))
    return pairs


def _merge(src: Path, dst: Path, res: Result, apply: bool) -> None:
    for cur, dirs, files in os.walk(src, followlinks=False):
        rel = Path(cur).relative_to(src)
        for n in list(dirs):
            if (Path(cur) / n).is_symlink():
                res.skipped_symlinks.append(str(rel / n))
                dirs.remove(n)
        for n in files:
            f, rf, t = Path(cur) / n, str(rel / n), dst / rel / n
            if f.is_symlink():
                res.skipped_symlinks.append(rf)
            elif not t.exists():
                res.moved.append(rf)
                if apply:
                    t.parent.mkdir(parents=True, exist_ok=True)
                    os.rename(f, t) if f.stat().st_dev == t.parent.stat().st_dev else (t.write_bytes(f.read_bytes()), f.unlink())
            elif t.is_file() and filecmp.cmp(f, t, shallow=False):
                res.dropped_identical.append(rf)
                if apply:
                    f.unlink()
            else:
                res.collisions.append(rf)
    if apply:   # prune what is now empty; a folder that still holds collisions or symlinks stays
        for cur, _dirs, _files in os.walk(src, topdown=False):
            try:
                os.rmdir(cur)
            except OSError:
                pass


def migrate(support_root: Path, apply: bool = False) -> list[Result]:
    results = []
    for src, dst in plan(support_root):
        res = Result(src, dst)
        _merge(src, dst, res, apply)
        results.append(res)
    return results


def format_results(results: list[Result], apply: bool) -> str:
    if not results:
        return "Nothing to migrate."
    lines = []
    for r in results:
        lines.append(f"{r.source.name} -> {r.target.name}: {len(r.moved)} moved, {len(r.dropped_identical)} identical, "
                     f"{len(r.collisions)} kept apart")
        lines += [f"  conflict, left in {r.source.name}: {c}" for c in r.collisions]
        lines += [f"  symlink not followed: {s}" for s in r.skipped_symlinks]
    if not apply:
        lines.append("Dry run: nothing changed. Run again with --apply to move the files.")
    return "\n".join(lines)
