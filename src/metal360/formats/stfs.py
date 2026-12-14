# SPDX-License-Identifier: 0BSD
"""STFS package reader: CON, LIVE and PIRS (public layout: Free60 wiki "STFS").

Header reading is for identification only (title id, content type, versions,
licence entries, names). File extraction walks the file table and the block
hash tables; it is used for title updates, whose files are laid out loose.
Licence data is read, never altered. Signatures are not verified."""

from __future__ import annotations

import struct
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import BinaryIO

from metal360.formats.errors import FormatError

MAGICS = (b"CON ", b"LIVE", b"PIRS")
HEADER_READ = 0x1800
HEADER_FILE_SIZE = 0x971A     # the metadata header a content manager stores beside a package
BLOCK = 0x1000
ENTRIES_L0 = 0xAA
ENTRIES_L1 = ENTRIES_L0 ** 2
ENTRIES_L2 = ENTRIES_L0 ** 3
CONTENT_MARKETPLACE = 0x00000002
CONTENT_TITLE_UPDATE = 0x000B0000

OFF_LICENCES = 0x22C
OFF_HEADER_SIZE = 0x340
OFF_CONTENT_TYPE = 0x344
OFF_CONTENT_SIZE = 0x34C
OFF_MEDIA_ID = 0x354
OFF_VERSION = 0x358
OFF_BASE_VERSION = 0x35C
OFF_TITLE_ID = 0x360
OFF_VOLUME = 0x379
OFF_DISPLAY_NAME = 0x411
OFF_TITLE_NAME = 0x1691


@dataclass(frozen=True)
class StfsHeader:
    magic: str
    content_type: int
    title_id: str
    media_id: str
    version: int
    base_version: int
    content_size: int
    header_size: int
    display_name: str
    title_name: str
    licences: tuple[tuple[int, int, int], ...] = field(default=())  # (licensee id, bits, flags), non-empty only


def _utf16(raw: bytes) -> str:
    return raw.decode("utf-16-be", errors="replace").split("\x00", 1)[0]


def read_stfs_header(data: bytes) -> StfsHeader:
    """Parse the metadata header from at least the first 0x1800 bytes."""
    if len(data) < OFF_TITLE_NAME + 0x80 or data[:4] not in MAGICS:
        raise FormatError("not an STFS package (CON, LIVE or PIRS)")
    be32 = lambda off: struct.unpack(">I", data[off:off + 4])[0]  # noqa: E731
    licences = []
    for i in range(16):
        lid, bits, flags = struct.unpack(">QII", data[OFF_LICENCES + i * 16: OFF_LICENCES + i * 16 + 16])
        if lid or bits or flags:
            licences.append((lid, bits, flags))
    return StfsHeader(
        magic=data[:4].decode("ascii"),
        content_type=be32(OFF_CONTENT_TYPE),
        title_id=f"{be32(OFF_TITLE_ID):08X}",
        media_id=f"{be32(OFF_MEDIA_ID):08X}",
        version=be32(OFF_VERSION),
        base_version=be32(OFF_BASE_VERSION),
        content_size=struct.unpack(">Q", data[OFF_CONTENT_SIZE:OFF_CONTENT_SIZE + 8])[0],
        header_size=be32(OFF_HEADER_SIZE),
        display_name=_utf16(data[OFF_DISPLAY_NAME:OFF_DISPLAY_NAME + 0x80]),
        title_name=_utf16(data[OFF_TITLE_NAME:OFF_TITLE_NAME + 0x80]),
        licences=tuple(licences),
    )


@dataclass(frozen=True)
class StfsFile:
    path: str
    size: int
    start_block: int
    blocks: int
    consecutive: bool
    is_dir: bool


class StfsPackage:
    """An open package. Use as a context manager."""

    def __init__(self, path: Path):
        self.path = Path(path)
        self._f: BinaryIO = open(self.path, "rb")
        try:
            self.header = read_stfs_header(self._f.read(HEADER_READ))
            self._parse_volume()
        except BaseException:
            self._f.close()
            raise

    def __enter__(self) -> "StfsPackage":
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def close(self) -> None:
        self._f.close()

    def _parse_volume(self) -> None:
        self._f.seek(OFF_VOLUME)
        vol = self._f.read(0x24)
        if len(vol) < 0x24 or vol[0] != 0x24:
            raise FormatError("STFS volume descriptor is missing or has an unknown size")
        self.read_only = bool(vol[2] & 1)
        self.table_blocks = 1 if self.read_only else 2
        self.file_table_blocks = struct.unpack("<H", vol[3:5])[0]
        self.file_table_start = int.from_bytes(vol[5:8], "little")
        hs = self.header.header_size or 0xAD0E
        self._first_block = (hs + 0xFFF) & ~0xFFF
        size = self.path.stat().st_size
        self._total_blocks = max(0, (size - self._first_block) // BLOCK)

    # --- block addressing -------------------------------------------------
    def _l0_table_real(self, group: int) -> int:
        """Block (counting tables) of the level-0 hash table that precedes `group`'s data blocks.
        Layout checked against a real package: [L0][170 data][L1][L0][170 data][L0]... - the
        level-1 table follows the data of group 0 and of every 170th group after it, and a single
        level-2 table follows once 170 groups are behind (that last case is unverified on real data)."""
        t = self.table_blocks
        real = group * (ENTRIES_L0 + t)
        if group > 0:
            real += t * ((group - 1) // ENTRIES_L0 + 1)
        if group >= ENTRIES_L0:
            real += t
        return real

    def _data_real(self, n: int) -> int:
        return self._l0_table_real(n // ENTRIES_L0) + self.table_blocks + n % ENTRIES_L0

    def _block_offset(self, real: int) -> int:
        return self._first_block + real * BLOCK

    def _read_block(self, n: int) -> bytes:
        if n >= self._total_blocks:
            raise FormatError("STFS block number lies outside the package")
        self._f.seek(self._block_offset(self._data_real(n)))
        data = self._f.read(BLOCK)
        if len(data) != BLOCK:
            raise FormatError("STFS package is truncated")
        return data

    def _next_block(self, n: int, copy: int) -> int:
        real = self._l0_table_real(n // ENTRIES_L0) + (copy if self.table_blocks == 2 else 0)
        self._f.seek(self._block_offset(real) + (n % ENTRIES_L0) * 0x18 + 21)
        raw = self._f.read(3)
        if len(raw) != 3:
            raise FormatError("STFS package is truncated")
        return int.from_bytes(raw, "big")

    def _chain(self, start: int, count: int) -> list[int]:
        """Follow the hash-table chain; read-write packages keep two tables, so
        try each copy and take the one that yields a well-formed chain."""
        last: FormatError | None = None
        for copy in range(self.table_blocks):
            try:
                out, n = [], start
                for _ in range(count):
                    if len(out) >= self._total_blocks:
                        raise FormatError("STFS block chain is longer than the package")
                    out.append(n)
                    n = self._next_block(n, copy)
                if count and n != 0xFFFFFF:
                    raise FormatError("STFS block chain does not end where the file does")
                return out
            except FormatError as e:
                last = e
        raise last or FormatError("STFS block chain is invalid")

    # --- file table ---------------------------------------------------------
    def _file_table_bytes(self) -> bytes:
        if self.file_table_blocks > 1:
            try:
                blocks = self._chain(self.file_table_start, self.file_table_blocks)
            except FormatError:  # file tables are written consecutively
                blocks = list(range(self.file_table_start, self.file_table_start + self.file_table_blocks))
        else:
            blocks = [self.file_table_start]
        return b"".join(self._read_block(b) for b in blocks)

    def entries(self) -> list[StfsFile]:
        raw = self._file_table_bytes()
        names: list[tuple[str, int, StfsFile | None]] = []
        parents: list[int] = []
        for i in range(0, len(raw), 0x40):
            e = raw[i:i + 0x40]
            flags = e[0x28]
            nlen = flags & 0x3F
            if nlen == 0:
                break
            name = e[:nlen].decode("ascii", errors="replace")
            if "/" in name or name in (".", ".."):
                raise FormatError("STFS file entry has an unsafe name")
            blocks = int.from_bytes(e[0x29:0x2C], "little")
            start = int.from_bytes(e[0x2F:0x32], "little")
            parent = struct.unpack(">H", e[0x32:0x34])[0]
            size = struct.unpack(">I", e[0x34:0x38])[0]
            names.append((name, parent, StfsFile("", size, start, blocks, bool(flags & 0x40), bool(flags & 0x80))))
            parents.append(parent)
        out: list[StfsFile] = []
        paths: list[str] = []
        for idx, (name, parent, f) in enumerate(names):
            if parent == 0xFFFF:
                path = name
            elif parent < idx:
                path = f"{paths[parent]}/{name}"
            else:
                raise FormatError("STFS file table refers to a later parent entry")
            paths.append(path)
            out.append(StfsFile(path, f.size, f.start_block, f.blocks, f.consecutive, f.is_dir))
        return out

    def files(self) -> list[StfsFile]:
        return [e for e in self.entries() if not e.is_dir]

    def read_file(self, f: StfsFile) -> Iterator[bytes]:
        """Yield the file's bytes in block-sized pieces."""
        if f.blocks == 0 or f.size == 0:
            return
        if (f.size + BLOCK - 1) // BLOCK > f.blocks:
            raise FormatError("STFS file is larger than its allocated blocks")
        blocks = list(range(f.start_block, f.start_block + f.blocks)) if f.consecutive \
            else self._chain(f.start_block, f.blocks)
        left = f.size
        for b in blocks:
            data = self._read_block(b)
            yield data[:left]
            left -= min(left, BLOCK)
            if not left:
                break

    def extract(self, dest: Path) -> list[Path]:
        """Write every file under dest (new directory contents only); returns paths written."""
        dest = Path(dest)
        written = []
        for e in self.entries():
            target = dest / e.path
            if e.is_dir:
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with open(target, "wb") as out:
                for piece in self.read_file(e):
                    out.write(piece)
            written.append(target)
        return written
