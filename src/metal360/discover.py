# SPDX-License-Identifier: 0BSD
"""Zero-boilerplate build inputs: everything a game needs is read from the game itself.

Without a package manifest, a game folder is enough: the title id comes from default.xex, and every other file that
starts with an XEX2 header is a module: a DLL-flagged image or one in a subfolder is a companion DLL module of the
main executable; a top-level executable of the same title (default_mp.xex) is a launch module with its own binary.
Skipped: .xexp delta patches, the console `$SystemUpdate` payload, and executables of another title (ME2's Unreap.xex).
Per-title overrides are optional files looked up by title id (`overrides/<title_id>[ name].toml` or
`packages/<title_id>[ name]/overrides.toml`); with none, the build proceeds with no overrides."""

from __future__ import annotations

import hashlib
import os
import re
from dataclasses import dataclass, field
from pathlib import Path

from metal360 import titleid
from metal360.formats.errors import FormatError
from metal360.formats.xex import HEADER_READ, MAGICS, parse_xex_header, read_header

MODULE_FLAG_DLL = 0x8   # XEX2 module flag: a DLL module, not a title executable


@dataclass
class Discovered:
    overrides: Path | None = None
    modules: list[dict] = field(default_factory=list)          # DLL modules of the main executable
    launch_modules: list[dict] = field(default_factory=list)   # other title executables, each its own binary


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def find_overrides(root: Path, title_id: str, name: str = "overrides.toml") -> Path | None:
    """`overrides/<title_id>[ name].toml` (name = overrides.toml only) or `packages/<title_id>[ name]/<name>`."""
    title_id = title_id.upper()
    if name == "overrides.toml":
        for p in titleid.find(root / "overrides", title_id, dirs=False):
            if p.suffix == ".toml":
                return p
    for d in titleid.find(root / "packages", title_id, dirs=True):
        if (d / name).is_file():
            return d / name
    return None


def _binary_name(stem: str, game_id: str, taken: set[str]) -> str:
    if stem.lower().startswith("default_"):   # default_mp.xex of bo1 -> bo1_mp
        stem = f"{game_id}_{stem[len('default_'):]}"
    name = re.sub(r"[^a-z0-9_]", "_", stem.lower())
    name = name if name[:1].isalpha() else "m" + name
    base, n = name, 2
    while name in taken:
        name, n = f"{base}{n}", n + 1
    taken.add(name)
    return name


def _title_id(path: Path) -> str | None:
    """The title id in the module's execution-info header, or None when the header cannot be read."""
    try:
        with open(path, "rb") as f:
            return parse_xex_header(read_header(lambda n: os.pread(f.fileno(), n, 0))).title_id
    except (FormatError, OSError):
        return None


def discover(root: Path, game_dir: Path, executable: str, title_id: str, game_id: str) -> Discovered:
    """Scan `game_dir` for XEX2 modules besides `executable` and look up optional overrides for `title_id`."""
    out = Discovered(overrides=find_overrides(root, title_id))
    taken = {game_id}
    title_id = title_id.upper()
    for path in sorted(p for p in game_dir.rglob("*") if p.is_file() and not p.is_symlink()):
        rel = path.relative_to(game_dir).as_posix()
        if rel.lower() == executable.lower() or path.suffix.lower() == ".xexp" or rel.lower().startswith("$systemupdate/"):
            continue   # .xexp is a title-update delta patch; $SystemUpdate holds the console's dashboard modules
        with open(path, "rb") as f:
            head = f.read(HEADER_READ)
        if head[:4] not in MAGICS:
            continue
        flags = int.from_bytes(head[4:8], "big")   # module flags follow the magic; DLLs carry no execution info
        dll = flags & MODULE_FLAG_DLL or "/" in rel
        if not dll and _title_id(path) not in (None, title_id):
            continue   # another title's executable on the disc, never launched by this one
        entry = {"file": rel, "sha256": _sha256(path)}
        if dll:
            entry["guest_path"] = rel
            out.modules.append(entry)
        else:
            entry["binary"] = _binary_name(path.stem, game_id, taken)
            over = find_overrides(root, title_id, f"{path.stem}-overrides.toml")
            if over:
                entry["overrides"] = str(over)
            out.launch_modules.append(entry)
    return out
