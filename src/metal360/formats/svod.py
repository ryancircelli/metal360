# SPDX-License-Identifier: 0BSD
"""SVOD / Games on Demand (GOD) reader (public layout: Free60 wiki "SVOD", "XContent").

Read-only. Parses LIVE/PIRS/CON XContent headers carrying an SVOD volume
descriptor at 0x379, locates the sibling `<header>.data/Data0000...DataNNNN`
chunk files, and exposes a seekable binary stream over the logical GDFX disc
image that transparently skips level-0 and level-1 SHA-1 hash blocks.

Supports both standard SVOD layout and enhanced-GDFX layout (bit 6 / 0x40 of
the SVOD volume descriptor features byte). Signatures are not verified."""

from __future__ import annotations

import io
import os
import re
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from metal360.formats.errors import FormatError
from metal360.formats.stfs import (
    HEADER_READ,
    MAGICS,
    OFF_BASE_VERSION,
    OFF_CONTENT_SIZE,
    OFF_CONTENT_TYPE,
    OFF_DISPLAY_NAME,
    OFF_HEADER_SIZE,
    OFF_MEDIA_ID,
    OFF_TITLE_ID,
    OFF_TITLE_NAME,
    OFF_VERSION,
    OFF_VOLUME,
    _utf16,
)
from metal360.formats.xdvdfs import DESCRIPTOR_AT, MAGIC as GDFX_MAGIC, Xdvdfs

CONTENT_GAMES_ON_DEMAND = 0x00007000
CONTENT_INSTALLED_XBOX360 = 0x00004000
CONTENT_XBOX_ORIGINAL = 0x00005000
SVOD_CONTENT_TYPES = (
    CONTENT_GAMES_ON_DEMAND,
    CONTENT_INSTALLED_XBOX360,
    CONTENT_XBOX_ORIGINAL,
)

OFF_DISC_NUMBER = 0x366
OFF_DISC_IN_SET = 0x367
OFF_DATA_FILE_COUNT = 0x39D
OFF_DATA_FILE_COMBINED_SIZE = 0x3A1
OFF_VOLUME_TYPE = 0x3A9

VOLUME_TYPE_STFS = 0
VOLUME_TYPE_SVOD = 1

SVOD_DESC_SIZE = 0x24
FEATURE_ENHANCED_GDFX = 0x40
FEATURE_ZERO_PADDED = 0x80

BLOCK_SIZE = 0x1000  # 4096 bytes per hash/data block
L0_GROUP_DATA_BLOCKS = 0xCC  # 204 data blocks per level-0 hash block
L0_GROUP_TOTAL_BLOCKS = 1 + L0_GROUP_DATA_BLOCKS  # 205 blocks (1 L0 hash + 204 data)
L0_GROUPS_PER_FILE = 0xCC  # 204 level-0 groups per DataNNNN file
DATA_BLOCKS_PER_FILE = L0_GROUP_DATA_BLOCKS * L0_GROUPS_PER_FILE  # 41,616 (0xA290)
DATA_BYTES_PER_FILE = DATA_BLOCKS_PER_FILE * BLOCK_SIZE  # 170,459,136 (0xA290000)

_DATA_FILE_RE = re.compile(r"^data(\d{4})$", re.IGNORECASE)


@dataclass(frozen=True)
class SvodVolumeDescriptor:
    size: int
    block_cache_element_count: int
    worker_thread_processor: int
    worker_thread_priority: int
    root_hash: bytes
    features: int
    data_block_count: int
    data_block_offset: int

    @property
    def device_features(self) -> int:
        return self.features

    @property
    def enhanced_gdfx(self) -> bool:
        return bool(self.features & FEATURE_ENHANCED_GDFX)


@dataclass(frozen=True)
class SvodHeader:
    magic: str
    content_type: int
    title_id: str
    media_id: str
    version: int
    base_version: int
    content_size: int
    header_size: int
    disc_number: int
    disc_in_set: int
    data_file_count: int
    data_file_combined_size: int
    volume_type: int
    display_name: str
    title_name: str
    volume: SvodVolumeDescriptor


def read_svod_header(data: bytes) -> SvodHeader:
    """Parse an SVOD/GOD XContent header from at least the first 0x1800 bytes."""
    if len(data) < OFF_TITLE_NAME + 0x80 or data[:4] not in MAGICS:
        raise FormatError("not an XContent SVOD/GOD header (expected LIVE, PIRS, or CON )")

    be32 = lambda off: struct.unpack(">I", data[off:off + 4])[0]  # noqa: E731
    content_type = be32(OFF_CONTENT_TYPE)
    if content_type not in SVOD_CONTENT_TYPES:
        raise FormatError(
            f"not an SVOD/GOD package (content_type=0x{content_type:08X}, expected 0x00007000)"
        )

    vol = data[OFF_VOLUME:OFF_VOLUME + SVOD_DESC_SIZE]
    if len(vol) < SVOD_DESC_SIZE or vol[0] != SVOD_DESC_SIZE:
        raise FormatError("SVOD volume descriptor is missing or has an invalid size")

    volume_type = be32(OFF_VOLUME_TYPE)
    if volume_type not in (VOLUME_TYPE_STFS, VOLUME_TYPE_SVOD):
        raise FormatError(f"unsupported XContent volume type {volume_type}")

    volume = SvodVolumeDescriptor(
        size=vol[0],
        block_cache_element_count=vol[1],
        worker_thread_processor=vol[2],
        worker_thread_priority=vol[3],
        root_hash=vol[4:24],
        features=vol[24],
        data_block_count=int.from_bytes(vol[25:28], "little"),
        data_block_offset=int.from_bytes(vol[28:31], "big"),
    )

    return SvodHeader(
        magic=data[:4].decode("ascii"),
        content_type=content_type,
        title_id=f"{be32(OFF_TITLE_ID):08X}",
        media_id=f"{be32(OFF_MEDIA_ID):08X}",
        version=be32(OFF_VERSION),
        base_version=be32(OFF_BASE_VERSION),
        content_size=struct.unpack(">Q", data[OFF_CONTENT_SIZE:OFF_CONTENT_SIZE + 8])[0],
        header_size=be32(OFF_HEADER_SIZE),
        disc_number=data[OFF_DISC_NUMBER],
        disc_in_set=data[OFF_DISC_IN_SET],
        data_file_count=be32(OFF_DATA_FILE_COUNT),
        data_file_combined_size=struct.unpack(
            ">Q", data[OFF_DATA_FILE_COMBINED_SIZE:OFF_DATA_FILE_COMBINED_SIZE + 8]
        )[0],
        volume_type=volume_type,
        display_name=_utf16(data[OFF_DISPLAY_NAME:OFF_DISPLAY_NAME + 0x80]),
        title_name=_utf16(data[OFF_TITLE_NAME:OFF_TITLE_NAME + 0x80]),
        volume=volume,
    )


def _find_data_dir_for_header(header_path: Path) -> Path | None:
    """Locate `<header>.data` beside `header_path` (case-insensitive fallback)."""
    exact = header_path.parent / (header_path.name + ".data")
    if exact.is_dir():
        return exact
    target_lower = (header_path.name + ".data").lower()
    if header_path.parent.is_dir():
        for child in header_path.parent.iterdir():
            if child.is_dir() and child.name.lower() == target_lower:
                return child
    return None


def _collect_data_files(data_dir: Path) -> list[Path]:
    """Collect contiguous Data0000..DataNNNN files inside a `.data` folder."""
    indexed: dict[int, Path] = {}
    for child in data_dir.iterdir():
        if not child.is_file():
            continue
        m = _DATA_FILE_RE.match(child.name)
        if m:
            idx = int(m.group(1))
            indexed[idx] = child
    if not indexed:
        raise FormatError(f"no Data0000..DataNNNN chunk files found in {data_dir}")
    count = len(indexed)
    files: list[Path] = []
    for idx in range(count):
        if idx not in indexed:
            raise FormatError(f"missing SVOD chunk Data{idx:04d} in {data_dir}")
        files.append(indexed[idx])
    return files


def discover_god_headers_in_dir(directory: Path) -> list[Path]:
    """Find all GOD header files (with a sibling `<name>.data/` folder) directly inside `directory`."""
    directory = Path(directory)
    if not directory.is_dir():
        return []
    found: list[Path] = []
    for child in sorted(directory.iterdir(), key=lambda p: p.name.lower()):
        if not child.is_file():
            continue
        if child.name.startswith(".") or child.name.lower().endswith(".data"):
            continue
        if _find_data_dir_for_header(child) is not None:
            found.append(child)
    return found


def resolve_god_paths(path: Path) -> tuple[Path, Path, list[Path]]:
    """Resolve a GOD header file or folder into `(header_path, data_dir, data_files)`."""
    path = Path(path)
    if path.is_file():
        data_dir = _find_data_dir_for_header(path)
        if data_dir is None:
            raise FormatError(f"missing sibling .data directory for GOD header: {path}")
        return path, data_dir, _collect_data_files(data_dir)
    if path.is_dir():
        headers = discover_god_headers_in_dir(path)
        if len(headers) == 1:
            hdr = headers[0]
            data_dir = _find_data_dir_for_header(hdr)
            assert data_dir is not None
            return hdr, data_dir, _collect_data_files(data_dir)
        if len(headers) > 1:
            raise FormatError(
                f"directory {path} contains multiple GOD packages ({len(headers)}); "
                "pass each GOD header file explicitly or use --content-tree"
            )
        raise FormatError(f"no GOD header + .data directory found in {path}")
    raise FormatError(f"GOD path does not exist: {path}")


def _data_bytes_in_chunk(file_size: int) -> int:
    """Compute how many payload (non-hash) bytes exist in a DataNNNN file of `file_size` bytes."""
    if file_size <= 2 * BLOCK_SIZE:
        return 0
    rem = file_size - BLOCK_SIZE  # skip leading L1 hash block
    group_bytes = L0_GROUP_TOTAL_BLOCKS * BLOCK_SIZE
    full_groups, tail = divmod(rem, group_bytes)
    if full_groups >= L0_GROUPS_PER_FILE:
        return DATA_BYTES_PER_FILE
    data_bytes = full_groups * L0_GROUP_DATA_BLOCKS * BLOCK_SIZE
    if tail > BLOCK_SIZE:
        extra = min(tail - BLOCK_SIZE, L0_GROUP_DATA_BLOCKS * BLOCK_SIZE)
        data_bytes += extra
    return data_bytes


class SvodStream(io.RawIOBase):
    """Seekable read-only binary stream over the logical GDFX disc inside an SVOD/GOD volume.

    Translates virtual GDFX byte offsets into `(DataNNNN, physical_offset)` reads
    while transparently skipping the 4096-byte level-1 and level-0 hash tables.
    """

    def __init__(
        self,
        header: SvodHeader,
        data_files: list[Path],
    ):
        if not data_files:
            raise FormatError("SVOD stream requires at least one DataNNNN file")
        self.header = header
        self._data_files = list(data_files)
        self._open_idx: int = -1
        self._open_fp: BinaryIO | None = None
        self._pos: int = 0
        self._closed: bool = False

        available_data_bytes = sum(_data_bytes_in_chunk(p.stat().st_size) for p in self._data_files)
        if header.volume.data_block_count > 0:
            header_data_bytes = header.volume.data_block_count * BLOCK_SIZE
            self._total_data_bytes = min(available_data_bytes, header_data_bytes)
        else:
            self._total_data_bytes = available_data_bytes

        # In Enhanced GDFX (features & 0x40), Data0000 block 0 (physical 0x2000) holds
        # GDFX sector 32 (virtual 0x10000), omitting the 32 unused leading sectors.
        # In standard SVOD, Data0000 block 0 holds GDFX byte 0 (so sector 32 is at 0x10000).
        self._virtual_base = self._detect_virtual_base()
        self._virtual_size = self._virtual_base + self._total_data_bytes

    def _detect_virtual_base(self) -> int:
        # Check the expected layout first based on the header's enhanced_gdfx flag,
        # falling back to the alternate offset if the GDFX magic lives there.
        candidates = (DESCRIPTOR_AT, 0) if self.header.volume.enhanced_gdfx else (0, DESCRIPTOR_AT)
        for base in candidates:
            svod_off = DESCRIPTOR_AT - base
            if svod_off + 20 <= self._total_data_bytes:
                try:
                    probe = self._read_svod_raw(svod_off, 20)
                    if probe == GDFX_MAGIC:
                        return base
                except FormatError:
                    pass
        return DESCRIPTOR_AT if self.header.volume.enhanced_gdfx else 0

    @property
    def virtual_base(self) -> int:
        return self._virtual_base

    @property
    def virtual_size(self) -> int:
        return self._virtual_size

    def readable(self) -> bool:
        return True

    def seekable(self) -> bool:
        return True

    def _get_fp(self, file_idx: int) -> BinaryIO:
        if file_idx < 0 or file_idx >= len(self._data_files):
            raise FormatError(f"SVOD read references missing chunk Data{file_idx:04d}")
        if self._open_idx != file_idx or self._open_fp is None:
            if self._open_fp is not None:
                self._open_fp.close()
            self._open_fp = open(self._data_files[file_idx], "rb")
            self._open_idx = file_idx
        return self._open_fp

    def _read_svod_raw(self, svod_off: int, size: int) -> bytes:
        """Read `size` bytes starting at logical SVOD payload offset `svod_off`."""
        if size <= 0 or svod_off >= self._total_data_bytes:
            return b""
        remaining = min(size, self._total_data_bytes - svod_off)
        out = bytearray()
        cur = svod_off
        while remaining > 0:
            data_block_index, in_block_off = divmod(cur, BLOCK_SIZE)
            file_idx, block_in_file = divmod(data_block_index, DATA_BLOCKS_PER_FILE)
            l0_group, block_in_group = divmod(block_in_file, L0_GROUP_DATA_BLOCKS)

            # Physical layout in DataNNNN:
            #   block 0: L1 hash table
            #   for each L0 group g (0..203):
            #     1 L0 hash block + 204 data blocks
            phys_block = 1 + l0_group * L0_GROUP_TOTAL_BLOCKS + 1 + block_in_group
            phys_offset = phys_block * BLOCK_SIZE + in_block_off

            blocks_left_in_group = L0_GROUP_DATA_BLOCKS - block_in_group
            max_contiguous = blocks_left_in_group * BLOCK_SIZE - in_block_off
            step = min(remaining, max_contiguous)

            fp = self._get_fp(file_idx)
            fp.seek(phys_offset)
            buf = fp.read(step)
            if len(buf) != step:
                raise FormatError(
                    f"SVOD chunk Data{file_idx:04d} is truncated at physical offset 0x{phys_offset:x}"
                )
            out.extend(buf)
            cur += step
            remaining -= step
        return bytes(out)

    def tell(self) -> int:
        if self._closed:
            raise ValueError("I/O operation on closed stream")
        return self._pos

    def seek(self, offset: int, whence: int = os.SEEK_SET) -> int:
        if self._closed:
            raise ValueError("I/O operation on closed stream")
        if whence == os.SEEK_SET:
            target = offset
        elif whence == os.SEEK_CUR:
            target = self._pos + offset
        elif whence == os.SEEK_END:
            target = self._virtual_size + offset
        else:
            raise ValueError(f"Invalid whence: {whence}")
        if target < 0:
            raise ValueError(f"Negative seek position: {target}")
        self._pos = target
        return self._pos

    def read(self, size: int = -1) -> bytes:
        if self._closed:
            raise ValueError("I/O operation on closed stream")
        if size is None or size < 0:
            size = max(0, self._virtual_size - self._pos)
        if size == 0 or self._pos >= self._virtual_size:
            return b""

        chunks: list[bytes] = []
        remaining = min(size, self._virtual_size - self._pos)

        # Enhanced GDFX omits virtual bytes [0 .. 0x10000); serve zeros if read.
        if self._pos < self._virtual_base:
            pad = min(remaining, self._virtual_base - self._pos)
            chunks.append(b"\x00" * pad)
            self._pos += pad
            remaining -= pad

        if remaining > 0:
            svod_off = self._pos - self._virtual_base
            data = self._read_svod_raw(svod_off, remaining)
            chunks.append(data)
            self._pos += len(data)

        return b"".join(chunks) if len(chunks) != 1 else chunks[0]

    def readinto(self, b) -> int:  # type: ignore[override]
        data = self.read(len(b))
        n = len(data)
        b[:n] = data
        return n

    def close(self) -> None:
        if not self._closed:
            self._closed = True
            if self._open_fp is not None:
                self._open_fp.close()
                self._open_fp = None
                self._open_idx = -1
        super().close()


class SvodPackage:
    """An open SVOD/GOD package. Use as a context manager."""

    def __init__(self, path: Path):
        self.header_path, self.data_dir, self.data_files = resolve_god_paths(Path(path))
        with open(self.header_path, "rb") as f:
            raw = f.read(HEADER_READ)
        self.header = read_svod_header(raw)
        self._stream: SvodStream | None = None

    def __enter__(self) -> "SvodPackage":
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def open_stream(self) -> SvodStream:
        """Return a new seekable SvodStream over the GOD disc image."""
        return SvodStream(self.header, self.data_files)

    def open_xdvdfs(self) -> Xdvdfs:
        """Open the GOD disc's embedded GDFX/XDVDFS filesystem directly with zero temp extraction."""
        stream = self.open_stream()
        try:
            return Xdvdfs.from_stream(stream, path=self.header_path, close_stream=True)
        except BaseException:
            stream.close()
            raise

    def close(self) -> None:
        if self._stream is not None:
            self._stream.close()
            self._stream = None
