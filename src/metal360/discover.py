# SPDX-License-Identifier: 0BSD
"""Zero-boilerplate build inputs: everything a game needs is read from the game itself.

Without a package manifest, a game folder is enough: the title id comes from default.xex, and every other file that
starts with an XEX2 header is a module (companion executables such as default_mp.xex, DLL modules in any folder).
Per-title overrides are optional files looked up by title id (`overrides/<title_id>[ name].toml` or
`packages/<title_id>[ name]/overrides.toml`); with none, the build proceeds with no overrides."""

from __future__ import annotations

import hashlib
import re
from dataclasses import dataclass, field
from pathlib import Path

from metal360 import titleid
from metal360.formats.xex import HEADER_READ, MAGICS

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


def _binary_name(stem: str, taken: set[str]) -> str:
    name = re.sub(r"[^a-z0-9_]", "_", stem.lower())
    name = name if name[:1].isalpha() else "m" + name
    base, n = name, 2
    while name in taken:
        name, n = f"{base}{n}", n + 1
    taken.add(name)
    return name


def discover(root: Path, game_dir: Path, executable: str, title_id: str, game_id: str) -> Discovered:
    """Scan `game_dir` for XEX2 modules besides `executable` and look up optional overrides for `title_id`."""
    out = Discovered(overrides=find_overrides(root, title_id))
    taken = {game_id}
    for path in sorted(p for p in game_dir.rglob("*") if p.is_file() and not p.is_symlink()):
        rel = path.relative_to(game_dir).as_posix()
        if rel.lower() == executable.lower() or path.suffix.lower() == ".xexp":
            continue   # .xexp is a title-update delta patch, not an executable
        with open(path, "rb") as f:
            head = f.read(HEADER_READ)
        if head[:4] not in MAGICS:
            continue
        flags = int.from_bytes(head[4:8], "big")   # module flags follow the magic; DLLs carry no execution info
        entry = {"file": rel, "sha256": _sha256(path)}
        if flags & MODULE_FLAG_DLL or "/" in rel:
            entry["guest_path"] = rel
            out.modules.append(entry)
        else:
            entry["binary"] = _binary_name(path.stem, taken)
            over = find_overrides(root, title_id, f"{path.stem}-overrides.toml")
            if over:
                entry["overrides"] = str(over)
            out.launch_modules.append(entry)
    return out
