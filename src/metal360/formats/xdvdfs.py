# SPDX-License-Identifier: 0BSD
"""XDVDFS / GDFX disc-image reader (public layout: Free60 wiki "XISO", "GDFX").

Read-only. The volume descriptor lives 32 sectors (0x10000 bytes) into the game
partition, which starts at one of a few known offsets depending on the image
kind (bare XISO, XGD2 full dump, XGD3, XGD1). A directory is a binary search
tree of entries packed into 2048-byte sectors."""

from __future__ import annotations

import struct
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from metal360.formats.errors import FormatError

SECTOR = 2048
MAGIC = b"MICROSOFT*XBOX*MEDIA"
PARTITION_STARTS = (0x0, 0xFD90000, 0x2080000, 0x18300000)
DESCRIPTOR_AT = 32 * SECTOR
ATTR_DIRECTORY = 0x10
MAX_ENTRIES = 1 << 20


@dataclass(frozen=True)
class DiscEntry:
    path: str          # '/'-joined, no leading slash
    size: int
    sector: int
    is_dir: bool


class Xdvdfs:
    """An open disc image. Use as a context manager."""

    def __init__(
        self,
        path: Path | None = None,
        *,
        stream: BinaryIO | None = None,
        close_stream: bool = True,
    ):
        if path is None and stream is None:
            raise ValueError("Pass either path or stream to Xdvdfs")
        if stream is not None:
            self.path = Path(path) if path is not None else Path("<stream>")
            self._f: BinaryIO = stream
            self._owns_stream = close_stream
        else:
            assert path is not None
            self.path = Path(path)
            self._f = open(self.path, "rb")
            self._owns_stream = True
        try:
            self._start, self._root_sector, self._root_size = self._find_volume()
        except BaseException:
            if self._owns_stream:
                self._f.close()
            raise

    @classmethod
    def from_stream(
        cls,
        stream: BinaryIO,
        *,
        path: Path | None = None,
        close_stream: bool = False,
    ) -> "Xdvdfs":
        """Open an XDVDFS image from an already-open seekable binary stream (e.g. SvodStream)."""
        return cls(path=path, stream=stream, close_stream=close_stream)

    def __enter__(self) -> "Xdvdfs":
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def close(self) -> None:
        if self._owns_stream:
            self._f.close()

    def _find_volume(self) -> tuple[int, int, int]:
        for start in PARTITION_STARTS:
            self._f.seek(start + DESCRIPTOR_AT)
            block = self._f.read(0x800)
            if len(block) < 0x20 or block[:20] != MAGIC:
                continue
            root_sector, root_size = struct.unpack("<2I", block[20:28])
            if len(block) >= 0x7EC + 20 and block[0x7EC:0x7EC + 20] != MAGIC:
                continue
            return start, root_sector, root_size
        raise FormatError("not an Xbox 360 disc image (no XDVDFS volume descriptor)")

    def _read(self, sector: int, size: int) -> bytes:
        self._f.seek(self._start + sector * SECTOR)
        data = self._f.read(size)
        if len(data) != size:
            raise FormatError("disc image is truncated")
        return data

    def _dir_entries(self, sector: int, size: int) -> Iterator[tuple[str, int, int, int]]:
        if size == 0 or sector == 0:
            return
        data = self._read(sector, size)
        seen: set[int] = set()
        stack = [0]
        while stack:
            off = stack.pop()
            if off in seen:
                raise FormatError("disc directory has a cycle")
            seen.add(off)
            if len(seen) > MAX_ENTRIES:
                raise FormatError("disc directory is implausibly large")
            if off + 14 > len(data):
                raise FormatError("disc directory entry lies outside its directory")
            left, right, start, fsize, attrs, nlen = struct.unpack("<HHIIBB", data[off:off + 14])
            if left == 0xFFFF and right == 0xFFFF and start == 0xFFFFFFFF:
                continue  # padding sector
            if off + 14 + nlen > len(data):
                raise FormatError("disc directory entry name is truncated")
            name = data[off + 14: off + 14 + nlen].decode("latin-1")
            yield name, start, fsize, attrs
            if left not in (0, 0xFFFF):
                stack.append(left * 4)
            if right not in (0, 0xFFFF):
                stack.append(right * 4)

    def walk(self, max_depth: int = 32) -> Iterator[DiscEntry]:
        """Every file and directory, depth-first, directories before their children."""
        todo: list[tuple[str, int, int, int]] = [("", self._root_sector, self._root_size, 0)]
        while todo:
            prefix, sector, size, depth = todo.pop()
            if depth > max_depth:
                raise FormatError("disc directories nest too deeply")
            children = sorted(self._dir_entries(sector, size), key=lambda e: e[0].lower())
            for name, start, fsize, attrs in reversed(children):
                if "/" in name or name in ("", ".", ".."):
                    raise FormatError("disc entry has an unsafe name")
                is_dir = bool(attrs & ATTR_DIRECTORY)
                rel = f"{prefix}{name}"
                if is_dir:
                    todo.append((rel + "/", start, fsize, depth + 1))
            for name, start, fsize, attrs in children:
                is_dir = bool(attrs & ATTR_DIRECTORY)
                yield DiscEntry(f"{prefix}{name}", fsize, start, is_dir)

    def find(self, path: str) -> DiscEntry | None:
        """Look up a file by path, case-insensitively, without walking everything."""
        parts = [p for p in path.split("/") if p]
        sector, size = self._root_sector, self._root_size
        for i, part in enumerate(parts):
            hit = next((e for e in self._dir_entries(sector, size) if e[0].lower() == part.lower()), None)
            if hit is None:
                return None
            name, start, fsize, attrs = hit
            if i == len(parts) - 1:
                return DiscEntry("/".join(parts[:-1] + [name]), fsize, start, bool(attrs & ATTR_DIRECTORY))
            if not attrs & ATTR_DIRECTORY:
                return None
            sector, size = start, fsize
        return None

    def read_file(self, entry: DiscEntry, limit: int | None = None) -> bytes:
        n = entry.size if limit is None else min(limit, entry.size)
        return self._read(entry.sector, n)

    def iter_file(self, entry: DiscEntry, chunk: int = 4 << 20) -> Iterator[bytes]:
        """Stream a file without keeping a whole executable or content package in memory."""
        self._f.seek(self._start + entry.sector * SECTOR)
        left = entry.size
        while left:
            buf = self._f.read(min(chunk, left))
            if not buf:
                raise FormatError("disc image is truncated")
            yield buf
            left -= len(buf)

    def hash_file(self, entry: DiscEntry, algo: str = "sha256", chunk: int = 4 << 20) -> str:
        import hashlib
        h = hashlib.new(algo)
        self._f.seek(self._start + entry.sector * SECTOR)
        left = entry.size
        while left:
            buf = self._f.read(min(chunk, left))
            if not buf:
                raise FormatError("disc image is truncated")
            h.update(buf)
            left -= len(buf)
        return h.hexdigest()

    def copy_file(self, entry: DiscEntry, dest: Path, chunk: int = 8 << 20) -> None:
        self._f.seek(self._start + entry.sector * SECTOR)
        left = entry.size
        with open(dest, "wb") as out:
            while left:
                buf = self._f.read(min(chunk, left))
                if not buf:
                    raise FormatError("disc image is truncated")
                out.write(buf)
                left -= len(buf)
