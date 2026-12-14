# SPDX-License-Identifier: 0BSD
"""The canonical title id: 8 upper-case hex digits (e.g. 415608C3).

Everywhere a game is named (folders, files, settings keys, CLI arguments) the title id is the one identifier.
A human-readable suffix is allowed for organisation and ignored: `415608C3`, `415608C3 [Call of Duty Black Ops II]`,
`415608C3 - Black Ops II` and `415608c3 [x].m360` all mean `415608C3`."""

from __future__ import annotations

import re
from pathlib import Path

_LEAD = re.compile(r"^\s*([0-9A-Fa-f]{8})(?![0-9A-Za-z])")


def parse(text: str | Path) -> str | None:
    """The canonical title id at the start of `text` (a name or a path's last component), else None."""
    return m.group(1).upper() if (m := _LEAD.match(Path(str(text)).name)) else None


def find(parent: Path, title_id: str, *, dirs: bool | None = None) -> list[Path]:
    """Entries of `parent` whose name starts with `title_id` (any suffix), sorted; `dirs` filters dir/file."""
    title_id = title_id.upper()
    if not parent.is_dir():
        return []
    return sorted(p for p in parent.iterdir()
                  if parse(p.name) == title_id and (dirs is None or p.is_dir() == dirs))
