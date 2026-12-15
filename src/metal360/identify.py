# SPDX-License-Identifier: 0BSD
"""`metal360 identify` and build stage 2: read the executable header only.

Input is a disc image (XDVDFS/GDFX) or an extracted game folder. The title id
comes from the unencrypted execution-info header of default.xex; the executable
hash is the SHA-256 of the whole file."""

from __future__ import annotations

import hashlib
import os
from dataclasses import asdict, dataclass
from pathlib import Path

from metal360 import compat, packages
from metal360.errors import Exit, Metal360Error
from metal360.formats.errors import FormatError
from metal360.formats.xdvdfs import Xdvdfs
from metal360.formats.xex import XexInfo, parse_xex_header, read_header

EXECUTABLE = "default.xex"


@dataclass
class Identity:
    input: str
    kind: str               # "image" or "folder"
    title_id: str
    media_id: str
    version: int
    base_version: int
    executable: str
    executable_sha256: str
    executable_size: int
    title_name: str = ""    # from the compatibility list; the XEX header carries no name
    slug: str = ""          # the list's short game id (bo2, halo3): names the binaries and io.metal360.<slug>
    package: str = ""       # index match, "" if none
    package_status: str = ""
    compat_level: str = "untested"
    disc_number: int = 1
    disc_count: int = 1

    def to_json(self) -> dict:
        return asdict(self)


def _sha256_stream(f, size: int, chunk: int = 4 << 20) -> str:
    h = hashlib.sha256()
    left = size
    while left:
        buf = f.read(min(chunk, left))
        if not buf:
            raise FormatError("executable is truncated")
        h.update(buf)
        left -= len(buf)
    return h.hexdigest()


def _find_folder_xex(folder: Path) -> Path | None:
    for child in sorted(folder.iterdir()):
        if child.name.lower() == EXECUTABLE and child.is_file():
            return child
    return None


def _read_xex_from_folder(folder: Path) -> tuple[XexInfo, str, int]:
    xex = _find_folder_xex(folder)
    if xex is None:
        raise Metal360Error(
            f"{folder} has no {EXECUTABLE} at its top level; point metal360 at the game's root folder or a disc image.",
            Exit.INPUT_REFUSED)
    with open(xex, "rb") as f:
        info = parse_xex_header(read_header(lambda n: os.pread(f.fileno(), n, 0)))
        size = xex.stat().st_size
        return info, _sha256_stream(f, size), size


def _read_xex_from_image(image: Path) -> tuple[XexInfo, str, int]:
    with Xdvdfs(image) as disc:
        entry = disc.find(EXECUTABLE)
        if entry is None or entry.is_dir:
            raise Metal360Error(f"{image} is a disc image with no {EXECUTABLE} at its top level.",
                                Exit.INPUT_REFUSED)
        info = parse_xex_header(read_header(lambda n: disc.read_file(entry, n)))
        return info, disc.hash_file(entry), entry.size


def read_identity(path: Path) -> Identity:
    """Identify the input; raises Metal360Error (exit 4) when it is not a game metal360 can read."""
    path = Path(path)
    if not path.exists():
        raise Metal360Error(f"{path} does not exist.", Exit.INPUT_REFUSED)
    try:
        if path.is_dir():
            kind, (info, sha, size) = "folder", _read_xex_from_folder(path)
        else:
            kind, (info, sha, size) = "image", _read_xex_from_image(path)
    except FormatError as e:
        raise Metal360Error(f"{path}: {e}; this is not a game metal360 can read.", Exit.INPUT_REFUSED) from e
    except OSError as e:
        raise Metal360Error(f"Cannot read {path}: {e.strerror}.", Exit.INPUT_REFUSED) from e
    return Identity(str(path), kind, info.title_id, info.media_id, info.version, info.base_version,
                    EXECUTABLE, sha, size, disc_number=info.disc_number, disc_count=info.disc_count)


def annotate(ident: Identity, root: Path) -> Identity:
    """Fill in the package match and compatibility level from the checkout's lists."""
    entry = packages.match_title(packages.load_index(root / "packages" / "index.toml"), ident.title_id)
    if entry:
        ident.package, ident.package_status = entry.id, entry.status
    for e in compat.load(root / "compat" / "compat.toml"):
        if e.title_id == ident.title_id:
            ident.title_name, ident.compat_level, ident.slug = e.name, e.level, e.slug
            break
    return ident


def format_identity(i: Identity) -> str:
    rows = [
        ("Title ID", i.title_id),
        ("Title", i.title_name or "(not in the compatibility list)"),
        ("Media ID", i.media_id),
        ("Executable", f"{i.executable}  sha256 {i.executable_sha256}"),
        ("Package", f"{i.package} ({i.package_status})" if i.package else "none needed (modules and optional overrides are discovered from the game)"),
        ("Compatibility", compat.LEVEL_LABELS[i.compat_level]),
    ]
    w = max(len(k) for k, _ in rows)
    return "\n".join(f"{k.ljust(w)}  {v}" for k, v in rows)
