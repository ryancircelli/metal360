# SPDX-License-Identifier: 0BSD
"""Clean-room .m360 uncompressed seekable single-file container packer, inspector, and verifier.

Format specification: docs/M360-FORMAT.md.
"""

from __future__ import annotations

import ctypes
import dataclasses
import ctypes.util
import json
import os
import struct
import sys
import zlib
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import BinaryIO

from metal360.errors import Exit, Metal360Error
from metal360.formats.errors import FormatError
from metal360.formats.stfs import (
    CONTENT_MARKETPLACE,
    CONTENT_TITLE_UPDATE,
    HEADER_READ as STFS_HEADER_READ,
    StfsPackage,
    read_stfs_header,
)
from metal360.formats.svod import (
    SVOD_CONTENT_TYPES,
    SvodPackage,
    discover_god_headers_in_dir,
    read_svod_header,
)
from metal360.formats.xdvdfs import Xdvdfs
from metal360.formats.xex import parse_xex_header, read_header

MAGIC = b"M360"
VERSION = 2  # every writer emits v2, even when no entry is compressed
LEGACY_VERSION = 1  # still readable (uncompressed only); never written
SUPPORTED_VERSIONS = (LEGACY_VERSION, VERSION)
CODECS = ("none", "lz4", "lzfse", "zlib")
DEFAULT_BLOCK_SIZE = 64 << 10
MIN_BLOCK_SIZE = 4 << 10
MAX_BLOCK_SIZE = 16 << 20
MIN_COMPRESS_SIZE = 4096  # smaller files stay directly readable
RAW_BLOCK_FLAG = 0x80000000
FLAGS = 0
HEADER_SIZE = 64
DEFAULT_ALIGN = 4096
CHUNK_SIZE = 4 << 20  # 4 MiB streaming buffer
MAX_TOC_SIZE = 64 << 20  # 64 MiB safety cap

# <4s magic, u16 version, u16 flags, u64 toc_offset, u64 toc_size,
#  u32 toc_crc32, u32 payload_align, u64 total_size, 24s reserved
HEADER_STRUCT = struct.Struct("<4sHHQQIIQ24s")
assert HEADER_STRUCT.size == HEADER_SIZE


class M360Error(Metal360Error):
    """Raised when packing, inspecting, or verifying an .m360 archive fails."""

    def __init__(self, message: str, code: Exit = Exit.INPUT_REFUSED):
        super().__init__(message, code)


@dataclass(frozen=True)
class M360Entry:
    mount: str
    path: str
    offset: int
    size: int
    disc: int | None = None
    compression: str = "none"
    stored_size: int | None = None  # on-disk bytes; None means size
    block_size: int | None = None
    crc32: int | None = None  # optional IEEE CRC32 of the logical (decoded) bytes; None for archives that omit it

    @property
    def stored(self) -> int:
        return self.size if self.stored_size is None else self.stored_size

    def to_dict(self) -> dict[str, object]:
        d: dict[str, object] = {
            "mount": self.mount,
            "path": self.path,
            "offset": self.offset,
            "size": self.size,
        }
        if self.compression != "none":
            d["compression"] = self.compression
            d["stored_size"] = self.stored
            d["block_size"] = self.block_size or DEFAULT_BLOCK_SIZE
        if self.crc32 is not None:
            d["crc32"] = self.crc32
        if self.disc is not None:
            d["disc"] = self.disc
        return d


@dataclass(frozen=True)
class M360Header:
    version: int
    flags: int
    toc_offset: int
    toc_size: int
    toc_crc32: int
    payload_align: int
    total_size: int


@dataclass(frozen=True)
class M360Toc:
    version: int
    game_id: str
    title_id: str
    display_name: str
    disc_count: int
    mounts: list[str]
    dlc_count: int
    entries: list[M360Entry] = field(default_factory=list)
    update_label: str = ""
    has_shader_seed: bool = False
    shader_seed_files: list[str] = field(default_factory=list)
    has_shader_prebuild: bool = False
    shader_prebuild_files: list[str] = field(default_factory=list)


@dataclass(frozen=True)
class M360Info:
    header: M360Header
    toc: M360Toc
    file_size: int

    @property
    def stored_total(self) -> int:
        return sum(e.stored for e in self.toc.entries)

    @property
    def logical_total(self) -> int:
        return sum(e.size for e in self.toc.entries)

    def codec_stats(self) -> dict[str, dict[str, int]]:
        """Returns {codec: {files, size, stored}}."""
        out: dict[str, dict[str, int]] = {}
        for e in self.toc.entries:
            c = out.setdefault(e.compression, {"files": 0, "size": 0, "stored": 0})
            c["files"] += 1
            c["size"] += e.size
            c["stored"] += e.stored
        return out

    def mount_stats(self) -> dict[str, tuple[int, int]]:
        """Returns {mount: (file_count, total_payload_bytes)}."""
        stats: dict[str, list[int]] = {}
        for e in self.toc.entries:
            cur = stats.setdefault(e.mount, [0, 0])
            cur[0] += 1
            cur[1] += e.size
        return {k: (v[0], v[1]) for k, v in stats.items()}

    def meta_summary(self) -> dict[str, object]:
        """Returns summary of embedded meta mount assets (cover art, shader seeds, iOS shader prebuilds)."""
        cover_entry: M360Entry | None = None
        seed_entries: list[M360Entry] = []
        prebuild_entries: list[M360Entry] = []
        for e in self.toc.entries:
            if e.mount.lower() != "meta":
                continue
            pl = e.path.lower()
            if pl in ("cover.png", "cover.jpg", "cover.jpeg"):
                cover_entry = e
            elif pl.startswith("shader_seed/"):
                seed_entries.append(e)
            elif pl.startswith("shader_prebuild/"):
                prebuild_entries.append(e)
        return {
            "cover": {"path": cover_entry.path, "size": cover_entry.size} if cover_entry else None,
            "shader_seed": {
                "count": len(seed_entries),
                "bytes": sum(e.size for e in seed_entries),
                "files": sorted(e.path for e in seed_entries),
            },
            "shader_prebuild": {
                "count": len(prebuild_entries),
                "bytes": sum(e.size for e in prebuild_entries),
                "files": sorted(e.path for e in prebuild_entries),
            },
        }


def _align_up(value: int, align: int) -> int:
    return ((value + align - 1) // align) * align


def _is_power_of_two(value: int) -> bool:
    return value > 0 and (value & (value - 1)) == 0


def normalize_entry_path(raw: str) -> str:
    """Normalizes a relative archive path to forward slashes and rejects unsafe segments."""
    cleaned = raw.replace("\\", "/").strip("/")
    if not cleaned:
        raise M360Error(f"Empty archive entry path: {raw!r}.")
    parts = cleaned.split("/")
    for part in parts:
        if part in ("", ".", "..") or "\x00" in part:
            raise M360Error(f"Unsafe archive entry path: {raw!r}.")
    return "/".join(parts)


def _should_skip_host_name(name: str) -> bool:
    return name in (".DS_Store", "Thumbs.db") or name.startswith("._")


def is_system_update_path(rel: str) -> bool:
    """True for a file under the console dashboard-update folder `$SystemUpdate/` at the top of a disc."""
    head, sep, _ = rel.partition("/")
    return bool(sep) and head.lower() == "$systemupdate"


def _walk_host_dir(root: Path) -> list[tuple[str, Path]]:
    """Collects (normalized_rel_path, host_path) pairs deterministically."""
    if not root.is_dir():
        raise M360Error(f"Directory does not exist: {root}")
    collected: list[tuple[str, Path]] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if not _should_skip_host_name(d))
        base = Path(dirpath)
        for fname in sorted(filenames):
            if _should_skip_host_name(fname):
                continue
            full = base / fname
            if not full.is_file():
                continue
            rel = full.relative_to(root).as_posix()
            collected.append((normalize_entry_path(rel), full))
    collected.sort(key=lambda item: (item[0].lower(), item[0]))
    return collected


def _detect_title_id_from_dir(game_dir: Path) -> str:
    for candidate in ("default.xex", "default_mp.xex"):
        for root_entry in game_dir.iterdir():
            if root_entry.is_file() and root_entry.name.lower() == candidate:
                try:
                    with open(root_entry, "rb") as f:
                        info = parse_xex_header(read_header(lambda n: os.pread(f.fileno(), n, 0)))
                    return info.title_id
                except (OSError, FormatError):
                    pass
    return ""


def _detect_title_id_from_iso(disc: Xdvdfs) -> str:
    for candidate in ("default.xex", "default_mp.xex"):
        entry = disc.find(candidate)
        if entry and not entry.is_dir:
            try:
                info = parse_xex_header(read_header(lambda n: disc.read_file(entry, limit=n)))
                return info.title_id
            except FormatError:
                pass
    return ""


_CONTENT_TYPE_DIRS = {"00007000", "00004000", "00005000", "000B0000", "00000002"}
_GOD_TYPE_DIRS = ("00007000", "00004000", "00005000")


def _has_content_type_subdirs(directory: Path) -> bool:
    if not directory.is_dir():
        return False
    return any(c.is_dir() and c.name.upper() in _CONTENT_TYPE_DIRS for c in directory.iterdir())


def _resolve_content_tree_title_dir(root: Path) -> Path | None:
    """Resolve `Content/0000000000000000/<TitleID>/`, `0000000000000000/<TitleID>/`, or `<TitleID>/`."""
    root = Path(root)
    if not root.is_dir():
        return None
    if _has_content_type_subdirs(root):
        return root

    cur = root
    # Step into Content/ if present
    for child in cur.iterdir():
        if child.is_dir() and child.name.lower() == "content":
            cur = child
            break
    # Step into 0000000000000000/ if present
    for child in cur.iterdir():
        if child.is_dir() and child.name == "0000000000000000":
            cur = child
            break

    title_dirs = sorted(
        (c for c in cur.iterdir() if c.is_dir() and _has_content_type_subdirs(c)),
        key=lambda p: p.name.upper(),
    )
    if len(title_dirs) == 1:
        return title_dirs[0]
    if len(title_dirs) > 1:
        names = ", ".join(p.name for p in title_dirs)
        raise M360Error(
            f"Content tree {root} contains multiple Title IDs ({names}); "
            "pass the specific <TitleID> directory."
        )
    return None


def _discover_content_tree(title_dir: Path) -> tuple[list[Path], list[Path]]:
    """Discover `(god_headers, stfs_packages)` inside an Xbox 360 `<TitleID>/` folder."""
    subdirs = {c.name.upper(): c for c in title_dir.iterdir() if c.is_dir()}

    god_entries: list[tuple[int, str, Path]] = []
    for type_dir in _GOD_TYPE_DIRS:
        folder = subdirs.get(type_dir)
        if folder is None:
            continue
        for hdr_path in discover_god_headers_in_dir(folder):
            disc_no = 99
            try:
                with open(hdr_path, "rb") as f:
                    hdr = read_svod_header(f.read(STFS_HEADER_READ))
                if hdr.disc_number > 0:
                    disc_no = hdr.disc_number
            except (OSError, FormatError):
                pass
            god_entries.append((disc_no, hdr_path.name.lower(), hdr_path))
    god_entries.sort(key=lambda item: (item[0], item[1]))
    god_headers = [item[2] for item in god_entries]

    stfs_files: list[Path] = []
    # Title Updates (000B0000): pick highest-version TU when multiple exist.
    tu_dir = subdirs.get("000B0000")
    if tu_dir is not None:
        tu_candidates: list[tuple[int, int, str, Path]] = []
        for child in sorted(tu_dir.iterdir(), key=lambda p: p.name.lower()):
            if not child.is_file() or _should_skip_host_name(child.name):
                continue
            try:
                with open(child, "rb") as f:
                    hdr = read_stfs_header(f.read(STFS_HEADER_READ))
                if hdr.content_type == CONTENT_TITLE_UPDATE:
                    tu_candidates.append((hdr.version, hdr.base_version, child.name.lower(), child))
            except (OSError, FormatError):
                pass
        if tu_candidates:
            tu_candidates.sort(key=lambda item: (item[0], item[1], item[2]))
            stfs_files.append(tu_candidates[-1][3])

    # Marketplace DLC (00000002): include every valid DLC package.
    dlc_dir = subdirs.get("00000002")
    if dlc_dir is not None:
        for child in sorted(dlc_dir.iterdir(), key=lambda p: p.name.lower()):
            if not child.is_file() or _should_skip_host_name(child.name):
                continue
            try:
                with open(child, "rb") as f:
                    hdr = read_stfs_header(f.read(STFS_HEADER_READ))
                if hdr.content_type == CONTENT_MARKETPLACE:
                    stfs_files.append(child)
            except (OSError, FormatError):
                pass

    return god_headers, stfs_files


def _count_dlc_packages(content_paths: list[str]) -> int:
    """Counts unique marketplace DLC package folders under 0000000000000000/<tid>/00000002/<pkg>/."""
    packages: set[str] = set()
    for p in content_paths:
        parts = p.split("/")
        # 0000000000000000/<TID>/00000002/<PKG_NAME>/...
        if len(parts) >= 5 and parts[2].upper() == "00000002":
            packages.add(f"{parts[0].upper()}/{parts[1].upper()}/{parts[3].upper()}")
    return len(packages)


def _pad_to(out: BinaryIO, target: int) -> None:
    pos = out.tell()
    if target > pos:
        pad = target - pos
        zeros = b"\x00" * min(pad, 65536)
        while pad > 0:
            step = min(pad, len(zeros))
            out.write(zeros[:step])
            pad -= step


def _stream_file(src: Path, out: BinaryIO, chunk_size: int = CHUNK_SIZE) -> int:
    written = 0
    with open(src, "rb") as f:
        while True:
            buf = f.read(chunk_size)
            if not buf:
                break
            out.write(buf)
            written += len(buf)
    return written


def _stream_chunks(chunks: Iterator[bytes], out: BinaryIO) -> int:
    written = 0
    for buf in chunks:
        if buf:
            out.write(buf)
            written += len(buf)
    return written


# --- block compression (M360 v2) -------------------------------------------------

# Apple <compression.h> algorithm ids for the codecs libcompression handles (zlib uses the stdlib instead).
_APPLE_ALGORITHM = {"lz4": 0x101, "lzfse": 0x801}
_libcompression: ctypes.CDLL | None = None
if sys.platform == "darwin":
    try:
        _libcompression = ctypes.CDLL("/usr/lib/libcompression.dylib")
        for _fn in (_libcompression.compression_encode_buffer, _libcompression.compression_decode_buffer):
            _fn.restype = ctypes.c_size_t
            _fn.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t,
                            ctypes.c_void_p, ctypes.c_int]
    except (OSError, AttributeError):
        _libcompression = None

try:  # optional pip fallback for lz4 off macOS
    import lz4.block as _lz4_block
except ImportError:
    _lz4_block = None


def codec_available(codec: str) -> bool:
    if codec in ("none", "zlib"):
        return True
    if codec == "lzfse":
        return _libcompression is not None
    return codec == "lz4" and (_libcompression is not None or _lz4_block is not None)


def forward_compat_message(version: object, codec: object) -> str:
    return f"This .m360 archive (version {version} / codec '{codec}') requires a newer version of Metal360"


def _keep_plain(mount: str, path: str) -> bool:
    """meta entries and .xex/.xexp stay uncompressed (title-update patches hash the stored XEX bytes); matches Swift."""
    return mount.lower() == "meta" or path.lower().endswith((".xex", ".xexp"))


def _require_codec(codec: str) -> None:
    if codec not in CODECS:
        raise M360Error(f"Unknown compression '{codec}' (expected one of {', '.join(CODECS)}).", Exit.USAGE)
    if not codec_available(codec):
        if codec == "lzfse":
            raise M360Error("lzfse needs Apple's libcompression (macOS only); use lz4 or zlib on this platform.")
        raise M360Error("lz4 needs macOS libcompression or the 'lz4' Python package (pip install lz4).")


def _compress_block(codec: str, raw: bytes) -> bytes:
    """Returns the block's stored form: compressed bytes if strictly smaller, otherwise raw."""
    if codec == "zlib":
        c = zlib.compressobj(9, zlib.DEFLATED, -15)  # stdlib level 9 beats libcompression's fixed level
        z = c.compress(raw) + c.flush()
    elif _libcompression is not None:
        buf = ctypes.create_string_buffer(len(raw))
        n = _libcompression.compression_encode_buffer(buf, len(raw), raw, len(raw), None, _APPLE_ALGORITHM[codec])
        z = buf.raw[:n] if n else raw  # 0 = did not fit in len(raw) bytes -> incompressible
    else:
        z = _lz4_block.compress(raw, store_size=False)
    return z if len(z) < len(raw) else raw


def _decompress_block(codec: str, data: bytes, raw_len: int) -> bytes:
    if codec == "zlib":
        d = zlib.decompressobj(-15)
        out = d.decompress(data)
        if not d.eof or d.unused_data:
            raise ValueError("deflate stream does not end at block boundary")
    elif _libcompression is not None:
        buf = ctypes.create_string_buffer(raw_len)
        n = _libcompression.compression_decode_buffer(buf, raw_len, data, len(data), None, _APPLE_ALGORITHM[codec])
        out = buf.raw[:n]
    else:
        out = _lz4_block.decompress(data, uncompressed_size=raw_len)
    if len(out) != raw_len:
        raise ValueError(f"decoded {len(out)} bytes, expected {raw_len}")
    return out


def _file_chunks(src: Path, chunk_size: int = CHUNK_SIZE) -> Iterator[bytes]:
    with open(src, "rb") as f:
        while buf := f.read(chunk_size):
            yield buf


def _write_compressed(
    out: BinaryIO,
    chunks: Iterator[bytes],
    size: int,
    codec: str,
    block_size: int,
    pool: ThreadPoolExecutor | None,
) -> int:
    """Streams `chunks` into `out` as a v2 block table plus blocks. Returns stored_size."""
    n_blocks = -(-size // block_size)
    start = out.tell()
    out.write(b"\x00" * (4 + 4 * n_blocks))  # table is patched in once block sizes are known
    words: list[int] = []
    batch_blocks = 64 if pool else 1
    buf = bytearray()
    total = 0

    def flush(blocks: list[bytes]) -> None:
        results = pool.map(lambda b: _compress_block(codec, b), blocks) if pool else map(
            lambda b: _compress_block(codec, b), blocks)
        for raw, z in zip(blocks, results):
            words.append((RAW_BLOCK_FLAG | len(raw)) if z is raw or len(z) == len(raw) else len(z))
            out.write(z)

    for chunk in chunks:
        total += len(chunk)
        buf += chunk
        if len(buf) >= block_size * batch_blocks:
            cut = len(buf) // block_size * block_size
            flush([bytes(buf[i:i + block_size]) for i in range(0, cut, block_size)])
            del buf[:cut]
    if buf:
        flush([bytes(buf[i:i + block_size]) for i in range(0, len(buf), block_size)])
    if total != size or len(words) != n_blocks:
        raise M360Error(f"Short read while packing compressed entry: expected {size}, got {total}.")
    end = out.tell()
    out.seek(start)
    out.write(struct.pack(f"<I{n_blocks}I", n_blocks, *words))
    out.seek(end)
    return end - start


def _check_compressed_entry(f: BinaryIO, e: M360Entry, decode: bool) -> None:
    """Validates a compressed entry's block table (and decodes every block when `decode`)."""
    where = f"'{e.mount}:{e.path}'"
    bs = e.block_size or DEFAULT_BLOCK_SIZE
    n_blocks = -(-e.size // bs)
    f.seek(e.offset)
    head = f.read(4)
    if len(head) != 4 or struct.unpack("<I", head)[0] != n_blocks:
        raise M360Error(f"Entry {where}: block_count does not match size/block_size ({n_blocks} expected).")
    table = f.read(4 * n_blocks)
    if len(table) != 4 * n_blocks:
        raise M360Error(f"Entry {where}: truncated block table.")
    words = struct.unpack(f"<{n_blocks}I", table)
    total = 4 + 4 * n_blocks
    for i, w in enumerate(words):
        raw_len = min(bs, e.size - i * bs)
        if w & RAW_BLOCK_FLAG:
            if (w & 0x7FFFFFFF) != raw_len:
                raise M360Error(f"Entry {where}: raw block {i} length {w & 0x7FFFFFFF} != {raw_len}.")
            total += raw_len
        else:
            if not 0 < w < raw_len:
                raise M360Error(f"Entry {where}: compressed block {i} length {w} invalid (logical {raw_len}).")
            total += w
    if total != e.stored:
        raise M360Error(f"Entry {where}: block table sums to {total} bytes but stored_size is {e.stored}.")
    if not decode:
        return
    for i, w in enumerate(words):
        if w & RAW_BLOCK_FLAG:
            f.seek(w & 0x7FFFFFFF, os.SEEK_CUR)
            continue
        data = f.read(w)
        try:
            _decompress_block(e.compression, data, min(bs, e.size - i * bs))
        except Exception as exc:
            raise M360Error(f"Entry {where}: block {i} failed to decode ({exc}).") from exc


def _crc_tap(chunks: Iterator[bytes], state: list[int]) -> Iterator[bytes]:
    """Passes `chunks` through while folding them into the running CRC32 held in state[0]."""
    for chunk in chunks:
        state[0] = zlib.crc32(chunk, state[0])
        yield chunk


def _file_crc32(path: Path) -> int:
    state = [0]
    for _ in _crc_tap(_file_chunks(path), state):
        pass
    return state[0] & 0xFFFFFFFF


def _cover_entry_name(cover_path: Path) -> str:
    """Returns canonical meta mount cover filename (`cover.png` or `cover.jpg`)."""
    ext = cover_path.suffix.lower()
    if ext in (".jpg", ".jpeg"):
        return "cover.jpg"
    return "cover.png"


SHADER_SEED_SUFFIXES = (".xsh", ".metal.xpso")
# The files the engine's iOS shader prebuild loader reads from meta/shader_prebuild/;
# the *.mtlp-json pipeline scripts beside them are build inputs and are not packed.
SHADER_PREBUILD_SUFFIXES = (".ios.metallib", ".binarchive", ".ios-prebuild.json")


def _collect_meta_dir_files(
    dirs: list[Path] | tuple[Path, ...] | Path | None,
    subdir: str,
    suffixes: tuple[str, ...],
    kind: str,
) -> list[tuple[str, Path]]:
    """Collects files ending in `suffixes` from one or more directories.

    Returns sorted `(meta_rel_path, host_path)` pairs where `meta_rel_path` is
    `<subdir>/<filename>`. Later directories override earlier ones on
    case-insensitive filename collision.
    """
    if dirs is None:
        return []
    dir_list = [Path(dirs)] if isinstance(dirs, (str, Path)) else [Path(d) for d in dirs]
    by_lower: dict[str, tuple[str, Path]] = {}
    for d in dir_list:
        if not d.is_dir():
            raise M360Error(f"{kind} directory does not exist: {d}")
        found_in_dir = 0
        for child in sorted(d.iterdir(), key=lambda p: (p.name.lower(), p.name)):
            if not child.is_file() or _should_skip_host_name(child.name):
                continue
            if not child.name.lower().endswith(suffixes):
                continue
            rel = normalize_entry_path(f"{subdir}/{child.name}")
            by_lower[rel.lower()] = (rel, child)
            found_in_dir += 1
        if found_in_dir == 0:
            patterns = " or ".join(f"*{x}" for x in suffixes)
            raise M360Error(f"{kind} directory contains no {patterns} files: {d}")
    return sorted(by_lower.values(), key=lambda item: (item[0].lower(), item[0]))


def _collect_shader_meta_files(
    shader_seed_dirs: list[Path] | tuple[Path, ...] | Path | None,
    shader_prebuild_dirs: list[Path] | tuple[Path, ...] | Path | None,
) -> list[tuple[str, Path]]:
    return _collect_meta_dir_files(
        shader_seed_dirs, "shader_seed", SHADER_SEED_SUFFIXES, "Shader seed"
    ) + _collect_meta_dir_files(
        shader_prebuild_dirs, "shader_prebuild", SHADER_PREBUILD_SUFFIXES, "Shader prebuild"
    )


def _extract_meta_dir_files(entries: list[M360Entry], subdir: str) -> list[str]:
    prefix = subdir + "/"
    return sorted(e.path for e in entries if e.mount.lower() == "meta" and e.path.lower().startswith(prefix))


def pack_m360(
    output: Path,
    *,
    data_dir: Path | None = None,
    game_dir: Path | None = None,
    iso: Path | None = None,
    gods: list[Path] | tuple[Path, ...] | None = None,
    stfs_packages: list[Path] | tuple[Path, ...] | None = None,
    content_tree: Path | None = None,
    update_dir: Path | None = None,
    content_dir: Path | None = None,
    disc2_dir: Path | None = None,
    disc3_dir: Path | None = None,
    cover: Path | None = None,
    shader_seed_dirs: list[Path] | tuple[Path, ...] | Path | None = None,
    shader_prebuild_dirs: list[Path] | tuple[Path, ...] | Path | None = None,
    game_id: str = "",
    title_id: str = "",
    display_name: str = "",
    update_label: str = "",
    align: int = DEFAULT_ALIGN,
    compress: str = "none",
    block_size: int = DEFAULT_BLOCK_SIZE,
    jobs: int = 1,
    include_system_update: bool = False,
    progress: Callable[[str], None] | None = None,
) -> M360Info:
    """Packs game/update/content/disc/meta assets into a single aligned .m360 file.

    The disc's `$SystemUpdate/` folder (unused Xbox 360 dashboard update files, ~100 MB a disc) is left out unless
    `include_system_update` is set; progress reports how many files and bytes were skipped.

    `compress` ("none", "lz4", "lzfse", "zlib") block-compresses game/update/content/disc payloads;
    every entry records its crc32, and the archive is always written as v2;
    `meta/*` and files under 4096 bytes always stay uncompressed.
    """
    _require_codec(compress)
    if not _is_power_of_two(block_size) or not MIN_BLOCK_SIZE <= block_size <= MAX_BLOCK_SIZE:
        raise M360Error(f"Invalid block size {block_size}: must be a power of two in [4096, 16777216].", Exit.USAGE)
    if not _is_power_of_two(align) or align < HEADER_SIZE:
        raise M360Error(f"Invalid payload alignment {align}: must be a power of two >= {HEADER_SIZE}.")

    output = Path(output)

    resolved_gods: list[Path] = []
    resolved_stfs: list[Path] = []

    if content_tree is not None:
        tree_path = Path(content_tree)
        title_dir = _resolve_content_tree_title_dir(tree_path)
        if title_dir is None:
            raise M360Error(
                f"Not an Xbox 360 Content/<TitleID> tree (no 00007000/000B0000/00000002 folders): {tree_path}"
            )
        tree_gods, tree_stfs = _discover_content_tree(title_dir)
        resolved_gods.extend(tree_gods)
        resolved_stfs.extend(tree_stfs)

    if gods:
        for raw_god in gods:
            gp = Path(raw_god)
            if gp.is_dir():
                title_dir = _resolve_content_tree_title_dir(gp)
                if title_dir is not None:
                    tree_gods, tree_stfs = _discover_content_tree(title_dir)
                    if not tree_gods:
                        raise M360Error(f"Content tree {gp} contains no GOD (00007000) package.")
                    resolved_gods.extend(tree_gods)
                    resolved_stfs.extend(tree_stfs)
                    continue
            resolved_gods.append(gp)

    if stfs_packages:
        for raw_stfs in stfs_packages:
            sp = Path(raw_stfs)
            if not sp.is_file():
                raise M360Error(f"STFS package does not exist: {sp}")
            resolved_stfs.append(sp)

    if data_dir is not None:
        data_dir = Path(data_dir)
        if not data_dir.is_dir():
            raise M360Error(f"--data-dir does not exist: {data_dir}")
        if game_dir is None and iso is None and not resolved_gods:
            cand = data_dir / "game"
            if cand.is_dir():
                game_dir = cand
        if update_dir is None and (data_dir / "update").is_dir():
            update_dir = data_dir / "update"
        if content_dir is None and (data_dir / "content").is_dir():
            content_dir = data_dir / "content"
        if disc2_dir is None and (data_dir / "disc2").is_dir():
            disc2_dir = data_dir / "disc2"
        if disc3_dir is None and (data_dir / "disc3").is_dir():
            disc3_dir = data_dir / "disc3"

    primary_sources = int(game_dir is not None) + int(iso is not None) + int(bool(resolved_gods))
    if primary_sources > 1:
        raise M360Error("Pass only one primary game source: --game-dir, --iso, or --god / --content-tree.")
    if primary_sources == 0:
        raise M360Error("No game source provided: pass --data-dir, --game-dir, --iso, --god, or --content-tree.")

    if iso is not None:
        iso = Path(iso)
        if not iso.is_file():
            raise M360Error(f"ISO file does not exist: {iso}")
    if game_dir is not None:
        game_dir = Path(game_dir)
        if not game_dir.is_dir():
            raise M360Error(f"Game directory does not exist: {game_dir}")
    if cover is not None:
        cover = Path(cover)
        if not cover.is_file():
            raise M360Error(f"Cover image does not exist: {cover}")
    collected_seeds = _collect_shader_meta_files(shader_seed_dirs, shader_prebuild_dirs)

    resolved_game_id = game_id.strip() or output.stem
    resolved_display_name = display_name.strip()
    resolved_title_id = title_id.strip().upper()

    if resolved_gods and (not resolved_title_id or not resolved_display_name):
        try:
            with SvodPackage(resolved_gods[0]) as first_god:
                if not resolved_display_name:
                    resolved_display_name = first_god.header.display_name or first_god.header.title_name
                if not resolved_title_id:
                    with first_god.open_xdvdfs() as disc:
                        resolved_title_id = _detect_title_id_from_iso(disc) or first_god.header.title_id
        except FormatError as e:
            raise M360Error(f"Cannot read GOD package {resolved_gods[0]}: {e}") from e

    if not resolved_display_name:
        resolved_display_name = resolved_game_id

    if not resolved_title_id:
        if game_dir is not None:
            resolved_title_id = _detect_title_id_from_dir(game_dir)
        elif iso is not None:
            try:
                with Xdvdfs(iso) as disc:
                    resolved_title_id = _detect_title_id_from_iso(disc)
            except FormatError as e:
                raise M360Error(f"Cannot read ISO {iso}: {e}") from e

    disc_count = max(1, len(resolved_gods))
    if disc2_dir is not None:
        disc_count = max(disc_count, 2)
    if disc3_dir is not None:
        disc_count = max(disc_count, 3)

    output.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = output.with_name(output.name + ".partial")
    if tmp_path.exists():
        tmp_path.unlink()

    entries: list[M360Entry] = []
    mounts_order: list[str] = []
    seen_case_paths: dict[str, set[str]] = {}

    def record_mount(m: str) -> None:
        if m not in mounts_order:
            mounts_order.append(m)

    stripped = [0, 0]   # files, bytes of $SystemUpdate left out

    def strip_system_update(items, rel_of, size_of):
        if include_system_update:
            return items
        kept = []
        for item in items:
            if is_system_update_path(rel_of(item)):
                stripped[0] += 1
                stripped[1] += size_of(item)
            else:
                kept.append(item)
        return kept

    pool = ThreadPoolExecutor(max_workers=jobs) if compress != "none" and jobs > 1 else None

    def put(out: BinaryIO, chunks: Iterator[bytes], size: int, mount: str, rel: str, disc: int | None) -> M360Entry:
        """Writes one entry's payload (aligned) and returns its TOC entry."""
        if size == 0:
            return M360Entry(mount=mount, path=rel, offset=0, size=0, disc=disc, crc32=0)
        _pad_to(out, _align_up(out.tell(), align))
        offset = out.tell()
        crc = [0]
        chunks = _crc_tap(chunks, crc)
        if compress != "none" and not _keep_plain(mount, rel) and size >= MIN_COMPRESS_SIZE:
            stored = _write_compressed(out, chunks, size, compress, block_size, pool)
            return M360Entry(mount=mount, path=rel, offset=offset, size=size, disc=disc,
                             compression=compress, stored_size=stored, block_size=block_size,
                             crc32=crc[0] & 0xFFFFFFFF)
        written = _stream_chunks(chunks, out)
        if written != size:
            raise M360Error(f"Short read while packing {mount}:{rel}: expected {size}, got {written}.")
        return M360Entry(mount=mount, path=rel, offset=offset, size=size, disc=disc, crc32=crc[0] & 0xFFFFFFFF)

    def add_host_mount(mount_name: str, src_dir: Path, disc_num: int | None, out: BinaryIO) -> None:
        files = strip_system_update(_walk_host_dir(src_dir), lambda f: f[0], lambda f: f[1].stat().st_size)
        if not files:
            return
        record_mount(mount_name)
        seen = seen_case_paths.setdefault(mount_name.lower(), set())
        total_files = len(files)
        if progress:
            progress(f"Packing mount '{mount_name}' ({total_files} files from {src_dir})...")
        for idx, (rel, full_path) in enumerate(files, 1):
            lower = rel.lower()
            if lower in seen:
                raise M360Error(f"Case-insensitive path collision in mount '{mount_name}': {rel}")
            seen.add(lower)
            fsize = full_path.stat().st_size
            entries.append(put(out, _file_chunks(full_path), fsize, mount_name, rel, disc_num))
            if progress and (idx % 200 == 0 or idx == total_files):
                progress(f"  [{mount_name}] {idx}/{total_files} files ({out.tell() / (1 << 30):.2f} GiB written)")

    def add_xdvdfs_mount(
        mount_name: str,
        disc: Xdvdfs,
        source_label: str,
        disc_num: int | None,
        out: BinaryIO,
    ) -> None:
        iso_files = strip_system_update([e for e in disc.walk() if not e.is_dir],
                                        lambda e: normalize_entry_path(e.path), lambda e: e.size)
        if not iso_files:
            return
        record_mount(mount_name)
        seen = seen_case_paths.setdefault(mount_name.lower(), set())
        iso_files.sort(key=lambda e: (e.path.lower(), e.path))
        total_files = len(iso_files)
        if progress:
            progress(f"Packing mount '{mount_name}' ({total_files} files from {source_label})...")
        for idx, entry in enumerate(iso_files, 1):
            rel = normalize_entry_path(entry.path)
            lower = rel.lower()
            if lower in seen:
                raise M360Error(f"Case-insensitive path collision in mount '{mount_name}': {rel}")
            seen.add(lower)
            entries.append(put(out, disc.iter_file(entry, chunk=CHUNK_SIZE), entry.size, mount_name, rel, disc_num))
            if progress and (idx % 200 == 0 or idx == total_files):
                progress(
                    f"  [{mount_name}] {idx}/{total_files} files ({out.tell() / (1 << 30):.2f} GiB written)"
                )

    def add_iso_mount(mount_name: str, iso_path: Path, disc_num: int | None, out: BinaryIO) -> None:
        try:
            with Xdvdfs(iso_path) as disc:
                add_xdvdfs_mount(mount_name, disc, str(iso_path), disc_num, out)
        except FormatError as e:
            raise M360Error(f"Invalid ISO {iso_path}: {e}") from e

    def add_god_mount(mount_name: str, god_path: Path, disc_num: int | None, out: BinaryIO) -> None:
        try:
            with SvodPackage(god_path) as svod, svod.open_xdvdfs() as disc:
                add_xdvdfs_mount(mount_name, disc, str(svod.header_path), disc_num, out)
        except FormatError as e:
            raise M360Error(f"Invalid GOD package {god_path}: {e}") from e

    def add_stfs_package(stfs_path: Path, out: BinaryIO) -> None:
        try:
            with StfsPackage(stfs_path) as pkg:
                ct = pkg.header.content_type
                if ct == CONTENT_TITLE_UPDATE:
                    mount_name = "update"
                    prefix = ""
                elif ct == CONTENT_MARKETPLACE:
                    mount_name = "content"
                    tid = (pkg.header.title_id or resolved_title_id or "00000000").upper()
                    pkg_id = stfs_path.name
                    prefix = f"0000000000000000/{tid}/00000002/{pkg_id}/"
                elif ct in SVOD_CONTENT_TYPES:
                    raise M360Error(
                        f"{stfs_path.name}: SVOD/GOD package (content_type=0x{ct:08X}); "
                        "pass it via --god instead of --stfs."
                    )
                else:
                    raise M360Error(
                        f"{stfs_path.name}: unsupported STFS content_type 0x{ct:08X} "
                        "(expected Title Update 0x000B0000 or Marketplace DLC 0x00000002)."
                    )

                pkg_files = sorted(pkg.files(), key=lambda f: (f.path.lower(), f.path))
                if not pkg_files:
                    return
                record_mount(mount_name)
                seen = seen_case_paths.setdefault(mount_name.lower(), set())
                total_files = len(pkg_files)
                if progress:
                    progress(f"Packing mount '{mount_name}' ({total_files} files from STFS {stfs_path.name})...")
                for idx, sf in enumerate(pkg_files, 1):
                    rel = normalize_entry_path(prefix + sf.path)
                    lower = rel.lower()
                    if lower in seen:
                        raise M360Error(f"Case-insensitive path collision in mount '{mount_name}': {rel}")
                    seen.add(lower)
                    entries.append(put(out, pkg.read_file(sf), sf.size, mount_name, rel, None))
                    if progress and (idx % 200 == 0 or idx == total_files):
                        progress(
                            f"  [{mount_name}] {idx}/{total_files} files ({out.tell() / (1 << 30):.2f} GiB written)"
                        )
        except FormatError as e:
            raise M360Error(f"Invalid STFS package {stfs_path}: {e}") from e

    try:
        with open(tmp_path, "wb") as out:
            # Reserve 64-byte header + initial alignment padding.
            out.write(b"\x00" * HEADER_SIZE)

            if game_dir is not None:
                add_host_mount("game", game_dir, 1 if disc_count > 1 else None, out)
            elif iso is not None:
                add_iso_mount("game", iso, 1 if disc_count > 1 else None, out)
            elif resolved_gods:
                add_god_mount("game", resolved_gods[0], 1 if disc_count > 1 else None, out)

            if update_dir is not None:
                add_host_mount("update", Path(update_dir), None, out)

            if content_dir is not None:
                add_host_mount("content", Path(content_dir), None, out)

            for stfs_path in resolved_stfs:
                add_stfs_package(stfs_path, out)

            for disc_idx, extra_god in enumerate(resolved_gods[1:], start=2):
                add_god_mount(f"disc{disc_idx}", extra_god, disc_idx, out)

            if disc2_dir is not None:
                add_host_mount("disc2", Path(disc2_dir), 2, out)

            if disc3_dir is not None:
                add_host_mount("disc3", Path(disc3_dir), 3, out)

            if cover is not None:
                record_mount("meta")
                seen_meta = seen_case_paths.setdefault("meta", set())
                csize = cover.stat().st_size
                if csize > 0:
                    aligned = _align_up(out.tell(), align)
                    _pad_to(out, aligned)
                    offset = out.tell()
                    _stream_file(cover, out)
                else:
                    offset = 0
                cover_name = _cover_entry_name(cover)
                seen_meta.add(cover_name.lower())
                entries.append(M360Entry(mount="meta", path=cover_name, offset=offset, size=csize,
                                         crc32=_file_crc32(cover)))

            if collected_seeds:
                record_mount("meta")
                seen_meta = seen_case_paths.setdefault("meta", set())
                if progress:
                    progress(f"Packing mount 'meta' ({len(collected_seeds)} shader seed/prebuild file(s))...")
                for rel, seed_path in collected_seeds:
                    lower = rel.lower()
                    if lower in seen_meta:
                        raise M360Error(f"Case-insensitive path collision in mount 'meta': {rel}")
                    seen_meta.add(lower)
                    ssize = seed_path.stat().st_size
                    if ssize > 0:
                        aligned = _align_up(out.tell(), align)
                        _pad_to(out, aligned)
                        offset = out.tell()
                        written = _stream_file(seed_path, out)
                        if written != ssize:
                            raise M360Error(
                                f"Short read while packing {seed_path}: expected {ssize}, got {written}."
                            )
                    else:
                        offset = 0
                    entries.append(M360Entry(mount="meta", path=rel, offset=offset, size=ssize,
                                             crc32=_file_crc32(seed_path)))

            if not any(e.mount == "game" for e in entries):
                raise M360Error("Game source contained zero files; refusing to write an empty .m360 archive.")
            if stripped[0] and progress:
                progress(f"Left out $SystemUpdate: {stripped[0]} file(s), {format_size(stripped[1])} "
                         "(pass --include-system-update to keep them).")

            toc_offset = _align_up(out.tell(), align)
            _pad_to(out, toc_offset)

            dlc_count = _count_dlc_packages([e.path for e in entries if e.mount == "content"])
            shader_seed_files = _extract_meta_dir_files(entries, "shader_seed")
            has_shader_seed = bool(shader_seed_files)
            shader_prebuild_files = _extract_meta_dir_files(entries, "shader_prebuild")
            has_shader_prebuild = bool(shader_prebuild_files)

            version = VERSION
            toc_obj: dict[str, object] = {
                "version": version,
                "game_id": resolved_game_id,
                "title_id": resolved_title_id,
                "display_name": resolved_display_name,
                "disc_count": disc_count,
                "mounts": mounts_order,
                "dlc_count": dlc_count,
                "entries": [e.to_dict() for e in entries],
            }
            if update_label.strip():
                toc_obj["update_label"] = update_label.strip()
            if has_shader_seed:
                toc_obj["has_shader_seed"] = True
                toc_obj["shader_seed_files"] = shader_seed_files
            if has_shader_prebuild:
                toc_obj["has_shader_prebuild"] = True
                toc_obj["shader_prebuild_files"] = shader_prebuild_files

            toc_bytes = json.dumps(toc_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            toc_size = len(toc_bytes)
            toc_crc32 = zlib.crc32(toc_bytes) & 0xFFFFFFFF

            out.write(toc_bytes)
            total_size = out.tell()

            header_bytes = HEADER_STRUCT.pack(
                MAGIC,
                version,
                FLAGS,
                toc_offset,
                toc_size,
                toc_crc32,
                align,
                total_size,
                b"\x00" * 24,
            )
            out.seek(0)
            out.write(header_bytes)
            out.flush()
            os.fsync(out.fileno())

        os.replace(tmp_path, output)
    except BaseException:
        if tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass
        raise
    finally:
        if pool:
            pool.shutdown()

    header = M360Header(
        version=version,
        flags=FLAGS,
        toc_offset=toc_offset,
        toc_size=toc_size,
        toc_crc32=toc_crc32,
        payload_align=align,
        total_size=total_size,
    )
    toc = M360Toc(
        version=version,
        game_id=resolved_game_id,
        title_id=resolved_title_id,
        display_name=resolved_display_name,
        disc_count=disc_count,
        mounts=mounts_order,
        dlc_count=dlc_count,
        entries=entries,
        update_label=update_label.strip(),
        has_shader_seed=has_shader_seed,
        shader_seed_files=shader_seed_files,
        has_shader_prebuild=has_shader_prebuild,
        shader_prebuild_files=shader_prebuild_files,
    )
    return M360Info(header=header, toc=toc, file_size=total_size)


def _read_and_validate(path: Path, *, check_overlaps: bool) -> M360Info:
    path = Path(path)
    if not path.is_file():
        raise M360Error(f"M360 archive does not exist: {path}")
    file_size = path.stat().st_size
    if file_size < HEADER_SIZE:
        raise M360Error(f"{path.name}: file too small ({file_size} bytes, minimum {HEADER_SIZE}).")

    with open(path, "rb") as f:
        raw_header = f.read(HEADER_SIZE)
        if len(raw_header) != HEADER_SIZE:
            raise M360Error(f"{path.name}: failed to read 64-byte header.")
        magic, version, flags, toc_offset, toc_size, toc_crc32, payload_align, total_size, _reserved = (
            HEADER_STRUCT.unpack(raw_header)
        )
        if magic != MAGIC:
            raise M360Error(f"{path.name}: invalid magic {magic!r} (expected {MAGIC!r}).")
        if version > VERSION:
            raise M360Error(forward_compat_message(version, "unknown"))
        if version not in SUPPORTED_VERSIONS:
            raise M360Error(f"{path.name}: unsupported version {version} (expected 1 or 2).")
        if flags != 0:
            raise M360Error(f"{path.name}: unsupported header flags {flags:#x}.")
        if not _is_power_of_two(payload_align):
            raise M360Error(f"{path.name}: invalid payload_align {payload_align}.")
        if file_size < total_size:
            raise M360Error(
                f"{path.name}: truncated archive (header expects {total_size} bytes, file has {file_size} bytes)."
            )
        if toc_offset < HEADER_SIZE or toc_offset > total_size:
            raise M360Error(f"{path.name}: toc_offset {toc_offset} out of bounds.")
        if toc_size == 0 or toc_size > MAX_TOC_SIZE:
            raise M360Error(f"{path.name}: invalid toc_size {toc_size}.")
        if toc_offset + toc_size != total_size:
            raise M360Error(
                f"{path.name}: toc_offset ({toc_offset}) + toc_size ({toc_size}) != total_size ({total_size})."
            )
        f.seek(toc_offset)
        toc_bytes = f.read(toc_size)
        if len(toc_bytes) != toc_size:
            raise M360Error(f"{path.name}: unexpected EOF reading TOC.")

    actual_crc = zlib.crc32(toc_bytes) & 0xFFFFFFFF
    if actual_crc != toc_crc32:
        raise M360Error(
            f"{path.name}: TOC CRC32 mismatch (expected {toc_crc32:#010x}, computed {actual_crc:#010x})."
        )

    try:
        raw_toc = json.loads(toc_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as e:
        raise M360Error(f"{path.name}: invalid TOC JSON: {e}") from e

    if not isinstance(raw_toc, dict) or raw_toc.get("version") != version:
        raise M360Error(f"{path.name}: TOC missing or unsupported version.")

    raw_entries = raw_toc.get("entries")
    if not isinstance(raw_entries, list):
        raise M360Error(f"{path.name}: TOC missing 'entries' list.")

    entries: list[M360Entry] = []
    seen_per_mount: dict[str, set[str]] = {}
    ranges: list[tuple[int, int, str]] = []

    for idx, item in enumerate(raw_entries):
        if not isinstance(item, dict):
            raise M360Error(f"{path.name}: TOC entry {idx} is not an object.")
        mount = item.get("mount")
        rel_path = item.get("path")
        offset = item.get("offset")
        size = item.get("size")
        disc = item.get("disc")
        codec = item.get("compression", "none")
        stored_size = item.get("stored_size")
        blk = item.get("block_size")
        crc = item.get("crc32")
        if codec not in CODECS:
            raise M360Error(forward_compat_message(version, codec))
        if crc is not None and (not isinstance(crc, int) or isinstance(crc, bool) or not 0 <= crc <= 0xFFFFFFFF):
            raise M360Error(f"{path.name}: TOC entry {idx} has invalid crc32 {crc!r}.")
        if codec != "none":
            if version < VERSION:
                raise M360Error(f"{path.name}: TOC entry {idx} is compressed but archive is version {version}.")
            if blk is None:
                blk = DEFAULT_BLOCK_SIZE
            if (not isinstance(blk, int) or isinstance(blk, bool) or not _is_power_of_two(blk)
                    or not MIN_BLOCK_SIZE <= blk <= MAX_BLOCK_SIZE):
                raise M360Error(f"{path.name}: TOC entry {idx} has invalid block_size {blk!r}.")
            if not isinstance(stored_size, int) or isinstance(stored_size, bool) or stored_size < 0:
                raise M360Error(f"{path.name}: TOC entry {idx} compressed entry needs integer stored_size.")
        elif stored_size is not None and stored_size != size:
            raise M360Error(f"{path.name}: TOC entry {idx} stored_size != size for uncompressed entry.")
        else:
            stored_size = blk = None
        if (
            not isinstance(mount, str)
            or not mount
            or not isinstance(rel_path, str)
            or not isinstance(offset, int)
            or isinstance(offset, bool)
            or not isinstance(size, int)
            or isinstance(size, bool)
        ):
            raise M360Error(f"{path.name}: TOC entry {idx} missing valid mount/path/offset/size.")
        norm = normalize_entry_path(rel_path)
        if norm != rel_path:
            raise M360Error(f"{path.name}: TOC entry {idx} path is not normalized: {rel_path!r}.")
        stored = size if stored_size is None else stored_size
        if offset < 0 or size < 0 or offset > toc_offset or stored > toc_offset - offset:
            raise M360Error(
                f"{path.name}: TOC entry {idx} ('{mount}:{rel_path}') slice [{offset}, +{stored}) exceeds toc_offset {toc_offset}."
            )
        if size > 0 and offset < HEADER_SIZE:
            raise M360Error(f"{path.name}: TOC entry {idx} ('{mount}:{rel_path}') overlaps header.")
        m_seen = seen_per_mount.setdefault(mount.lower(), set())
        if rel_path.lower() in m_seen:
            raise M360Error(f"{path.name}: duplicate case-insensitive entry '{mount}:{rel_path}'.")
        m_seen.add(rel_path.lower())
        if check_overlaps and stored > 0:
            ranges.append((offset, offset + stored, f"{mount}:{rel_path}"))
        entries.append(
            M360Entry(
                mount=mount,
                path=rel_path,
                offset=offset,
                size=size,
                disc=disc if isinstance(disc, int) and not isinstance(disc, bool) else None,
                compression=codec,
                stored_size=stored_size if codec != "none" else None,
                block_size=blk if codec != "none" else None,
                crc32=crc,
            )
        )

    if check_overlaps and len(ranges) > 1:
        ranges.sort(key=lambda r: r[0])
        for i in range(1, len(ranges)):
            prev_start, prev_end, prev_name = ranges[i - 1]
            cur_start, _cur_end, cur_name = ranges[i]
            if cur_start < prev_end:
                raise M360Error(
                    f"{path.name}: overlapping slices '{prev_name}' (end {prev_end}) and '{cur_name}' (start {cur_start})."
                )

    raw_mounts = raw_toc.get("mounts")
    mounts = [str(m) for m in raw_mounts] if isinstance(raw_mounts, list) else []

    raw_seed_files = raw_toc.get("shader_seed_files")
    if isinstance(raw_seed_files, list):
        shader_seed_files = [str(s) for s in raw_seed_files]
    else:
        shader_seed_files = _extract_meta_dir_files(entries, "shader_seed")
    has_shader_seed = bool(raw_toc.get("has_shader_seed", False)) or bool(shader_seed_files)
    shader_prebuild_files = _extract_meta_dir_files(entries, "shader_prebuild")

    header = M360Header(
        version=version,
        flags=flags,
        toc_offset=toc_offset,
        toc_size=toc_size,
        toc_crc32=toc_crc32,
        payload_align=payload_align,
        total_size=total_size,
    )
    toc = M360Toc(
        version=version,
        game_id=str(raw_toc.get("game_id", "")),
        title_id=str(raw_toc.get("title_id", "")),
        display_name=str(raw_toc.get("display_name", "")),
        disc_count=int(raw_toc.get("disc_count", 1)),
        mounts=mounts,
        dlc_count=int(raw_toc.get("dlc_count", 0)),
        entries=entries,
        update_label=str(raw_toc.get("update_label", "")),
        has_shader_seed=has_shader_seed,
        shader_seed_files=shader_seed_files,
        has_shader_prebuild=bool(shader_prebuild_files),
        shader_prebuild_files=shader_prebuild_files,
    )
    return M360Info(header=header, toc=toc, file_size=file_size)


def inspect_m360(path: Path) -> M360Info:
    """Reads and validates the 64-byte header + JSON TOC of an .m360 archive in O(TOC size)."""
    return _read_and_validate(path, check_overlaps=False)


def verify_m360(path: Path) -> M360Info:
    """Thoroughly verifies an .m360 archive: header, total_size, CRC32, bounds, uniqueness, non-overlap,
    block tables plus a full decode of every compressed block, and every entry's optional crc32."""
    info = _read_and_validate(path, check_overlaps=True)
    with open(path, "rb") as f:
        for e in info.toc.entries:
            if e.compression != "none":
                _require_codec(e.compression)
                _check_compressed_entry(f, e, decode=True)
            if e.crc32 is not None:
                state = [0]
                for _ in _crc_tap(_entry_chunks(f, e), state):
                    pass
                if state[0] & 0xFFFFFFFF != e.crc32:
                    raise M360Error(
                        f"Entry '{e.mount}:{e.path}': CRC32 mismatch "
                        f"(expected {e.crc32:#010x}, computed {state[0] & 0xFFFFFFFF:#010x})."
                    )
    return info


def _entry_chunks(f: BinaryIO, e: M360Entry) -> Iterator[bytes]:
    """Yields an entry's logical (decoded) bytes in streaming fashion; flat RAM for any entry size."""
    f.seek(e.offset)
    if e.compression == "none":
        remaining = e.size
        while remaining > 0:
            buf = f.read(min(CHUNK_SIZE, remaining))
            if not buf:
                raise M360Error(f"Unexpected EOF reading '{e.mount}:{e.path}'.")
            remaining -= len(buf)
            yield buf
        return
    bs = e.block_size or DEFAULT_BLOCK_SIZE
    n_blocks = -(-e.size // bs)
    f.read(4)
    words = struct.unpack(f"<{n_blocks}I", f.read(4 * n_blocks))
    for i, w in enumerate(words):
        raw_len = min(bs, e.size - i * bs)
        data = f.read(w & 0x7FFFFFFF)
        yield data if w & RAW_BLOCK_FLAG else _decompress_block(e.compression, data, raw_len)


def compress_m360(
    src: Path,
    dst: Path,
    *,
    compress: str = "lz4",
    block_size: int = DEFAULT_BLOCK_SIZE,
    jobs: int = 1,
    in_place: bool = False,
    progress: Callable[[str], None] | None = None,
) -> tuple[M360Info, M360Info]:
    """Re-packs `src` with `compress` ("none"/"lz4"/"lzfse"/"zlib") into `dst`, streaming entry by entry.

    Every TOC field and entry is preserved; `meta/*` and files under MIN_COMPRESS_SIZE stay raw.
    Writes `<dst>.tmp`, fully verifies it, then atomically `os.replace()`s `dst` (`src` itself if `in_place`).
    Returns (info_before, info_after).
    """
    src = Path(src)
    _require_codec(compress)
    if not _is_power_of_two(block_size) or not MIN_BLOCK_SIZE <= block_size <= MAX_BLOCK_SIZE:
        raise M360Error("block_size must be a power of two between 4 KiB and 16 MiB.", Exit.USAGE)
    if in_place:
        dst = src
    elif dst is None:
        raise M360Error("Pass an output path or --in-place.", Exit.USAGE)
    dst = Path(dst)
    if not in_place and dst.exists() and dst.resolve() == src.resolve():
        raise M360Error("Output is the input file; use --in-place to replace it.", Exit.USAGE)
    before = verify_m360(src)
    toc, align = before.toc, before.header.payload_align
    tmp = dst.with_name(dst.name + ".tmp")
    pool = ThreadPoolExecutor(max_workers=jobs) if compress != "none" and jobs > 1 else None
    try:
        with open(src, "rb") as f, open(tmp, "wb") as out:
            out.write(b"\x00" * HEADER_SIZE)
            entries: list[M360Entry] = []
            for idx, e in enumerate(toc.entries, 1):
                if e.size == 0:
                    entries.append(dataclasses.replace(e, offset=0, crc32=0))
                    continue
                _pad_to(out, _align_up(out.tell(), align))
                offset = out.tell()
                crc = [0]
                if compress != "none" and not _keep_plain(e.mount, e.path) and e.size >= MIN_COMPRESS_SIZE:
                    if e.compression == compress and e.block_size == block_size:
                        f.seek(e.offset)  # same codec and block size: copy stored bytes verbatim
                        remaining = e.stored
                        while remaining > 0:
                            out.write(f.read(min(CHUNK_SIZE, remaining)))
                            remaining -= min(CHUNK_SIZE, remaining)
                        stored = e.stored
                        if e.crc32 is None:  # decode once (no re-encode) to record the checksum
                            for _ in _crc_tap(_entry_chunks(f, e), crc):
                                pass
                    else:
                        stored = _write_compressed(out, _crc_tap(_entry_chunks(f, e), crc), e.size, compress,
                                                   block_size, pool)
                    entries.append(dataclasses.replace(
                        e, offset=offset, compression=compress, stored_size=stored, block_size=block_size,
                        crc32=e.crc32 if e.crc32 is not None else crc[0] & 0xFFFFFFFF))
                else:
                    if _stream_chunks(_crc_tap(_entry_chunks(f, e), crc), out) != e.size:
                        raise M360Error(f"Short read re-packing '{e.mount}:{e.path}'.")
                    entries.append(dataclasses.replace(e, offset=offset, compression="none",
                                                       stored_size=None, block_size=None,
                                                       crc32=e.crc32 if e.crc32 is not None else crc[0] & 0xFFFFFFFF))
                if progress and (idx % 200 == 0 or idx == len(toc.entries)):
                    progress(f"  [compress] {idx}/{len(toc.entries)} entries")
            toc_offset = _align_up(out.tell(), align)
            _pad_to(out, toc_offset)
            version = VERSION
            toc_obj: dict[str, object] = {
                "version": version,
                "game_id": toc.game_id,
                "title_id": toc.title_id,
                "display_name": toc.display_name,
                "disc_count": toc.disc_count,
                "mounts": toc.mounts,
                "dlc_count": toc.dlc_count,
                "entries": [e.to_dict() for e in entries],
            }
            if toc.update_label:
                toc_obj["update_label"] = toc.update_label
            if toc.has_shader_seed:
                toc_obj["has_shader_seed"] = True
                toc_obj["shader_seed_files"] = toc.shader_seed_files
            if toc.has_shader_prebuild:
                toc_obj["has_shader_prebuild"] = True
                toc_obj["shader_prebuild_files"] = toc.shader_prebuild_files
            toc_bytes = json.dumps(toc_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            out.write(toc_bytes)
            out.seek(0)
            out.write(HEADER_STRUCT.pack(MAGIC, version, FLAGS, toc_offset, len(toc_bytes),
                                         zlib.crc32(toc_bytes) & 0xFFFFFFFF, align,
                                         toc_offset + len(toc_bytes), b"\x00" * 24))
            out.flush()
            os.fsync(out.fileno())
        verify_m360(tmp)  # never replace the destination unless the new archive is fully valid
        os.replace(tmp, dst)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
    finally:
        if pool:
            pool.shutdown()
    return before, inspect_m360(dst)


def merge_m360(
    base_path: Path,
    addon_path: Path | None = None,
    *,
    shader_seed_dirs: list[Path] | tuple[Path, ...] | Path | None = None,
    shader_prebuild_dirs: list[Path] | tuple[Path, ...] | Path | None = None,
    cover: Path | None = None,
    progress: Callable[[str], None] | None = None,
) -> M360Info:
    """Crash-safe tail-append in-place merge of add-on `.m360`, shader seeds/prebuilds, and/or cover art into `base_path`.

    Protocol (zero base recopy):
    1. Validate base archive and all inputs.
    2. Seek past base's existing `total_size` (aligned to base's `payload_align`), leaving base's
       existing payload AND old TOC untouched while streaming appended payloads.
    3. Append the merged JSON TOC (new entries override duplicate case-insensitive `(mount, path)`).
    4. `flush()` + `fsync()`, then atomically overwrite the 64-byte header at offset 0 + `fsync()`.
    """
    base_path = Path(base_path)
    addon_info: M360Info | None = None
    if addon_path is not None:
        addon_path = Path(addon_path)
        if base_path.resolve() == addon_path.resolve():
            raise M360Error("Refusing to merge an .m360 archive into itself.")

    collected_seeds = _collect_shader_meta_files(shader_seed_dirs, shader_prebuild_dirs)
    if cover is not None:
        cover = Path(cover)
        if not cover.is_file():
            raise M360Error(f"Cover image does not exist: {cover}")

    if addon_path is None and not collected_seeds and cover is None:
        raise M360Error(
            "Nothing to merge: pass an add-on .m360 archive, --shader-seed-dir, --shader-prebuild-dir, and/or --cover.",
            Exit.USAGE,
        )

    base_info = verify_m360(base_path)
    if addon_path is not None:
        addon_info = verify_m360(addon_path)
    align = base_info.header.payload_align

    # Build merged entry table preserving base order; appended entries override duplicate (mount, path).
    merged_entries: list[M360Entry] = list(base_info.toc.entries)
    index_by_key: dict[tuple[str, str], int] = {
        (e.mount.lower(), e.path.lower()): idx for idx, e in enumerate(merged_entries)
    }
    mounts_order: list[str] = list(base_info.toc.mounts)

    def ensure_mount(m: str) -> None:
        if not any(existing.lower() == m.lower() for existing in mounts_order):
            mounts_order.append(m)

    def upsert_entry(entry: M360Entry) -> None:
        key = (entry.mount.lower(), entry.path.lower())
        if key in index_by_key:
            merged_entries[index_by_key[key]] = entry
        else:
            index_by_key[key] = len(merged_entries)
            merged_entries.append(entry)
        ensure_mount(entry.mount)

    if addon_info is not None:
        for m in addon_info.toc.mounts:
            ensure_mount(m)

    if progress:
        parts: list[str] = []
        if addon_path is not None and addon_info is not None:
            parts.append(f"{addon_path.name} ({len(addon_info.toc.entries)} entries)")
        if collected_seeds:
            parts.append(f"{len(collected_seeds)} shader seed/prebuild file(s)")
        if cover is not None:
            parts.append(f"cover {cover.name}")
        progress(
            f"Merging {', '.join(parts)} into {base_path.name} "
            f"(tail-append after {base_info.header.total_size:,} bytes, zero base recopy)..."
        )

    with open(base_path, "r+b") as out:
        out.seek(0, os.SEEK_END)
        eof = max(out.tell(), base_info.header.total_size)
        append_start = _align_up(eof, align)
        _pad_to(out, append_start)

        if addon_path is not None and addon_info is not None:
            with open(addon_path, "rb") as src:
                total_addon = len(addon_info.toc.entries)
                for idx, entry in enumerate(addon_info.toc.entries, 1):
                    if entry.size > 0:
                        aligned = _align_up(out.tell(), align)
                        _pad_to(out, aligned)
                        new_offset = out.tell()
                        src.seek(entry.offset)
                        remaining = entry.stored
                        while remaining > 0:
                            chunk = src.read(min(CHUNK_SIZE, remaining))
                            if not chunk:
                                raise M360Error(
                                    f"Unexpected EOF reading {addon_path.name} entry '{entry.mount}:{entry.path}'."
                                )
                            out.write(chunk)
                            remaining -= len(chunk)
                    else:
                        new_offset = 0

                    upsert_entry(dataclasses.replace(entry, offset=new_offset))
                    if progress and (idx % 200 == 0 or idx == total_addon):
                        progress(f"  [merge] {idx}/{total_addon} add-on files appended")

        if collected_seeds:
            for rel, seed_path in collected_seeds:
                ssize = seed_path.stat().st_size
                if ssize > 0:
                    aligned = _align_up(out.tell(), align)
                    _pad_to(out, aligned)
                    new_offset = out.tell()
                    written = _stream_file(seed_path, out)
                    if written != ssize:
                        raise M360Error(
                            f"Short read while merging {seed_path}: expected {ssize}, got {written}."
                        )
                else:
                    new_offset = 0
                upsert_entry(M360Entry(mount="meta", path=rel, offset=new_offset, size=ssize,
                                       crc32=_file_crc32(seed_path)))

        if cover is not None:
            cover_name = _cover_entry_name(cover)
            # Remove any conflicting cover filename (e.g. replacing cover.png with cover.jpg).
            alt_cover_keys = {
                ("meta", alt) for alt in ("cover.png", "cover.jpg", "cover.jpeg") if alt != cover_name.lower()
            }
            if any(k in index_by_key for k in alt_cover_keys):
                merged_entries = [
                    e for e in merged_entries if (e.mount.lower(), e.path.lower()) not in alt_cover_keys
                ]
                index_by_key = {
                    (e.mount.lower(), e.path.lower()): idx for idx, e in enumerate(merged_entries)
                }

            csize = cover.stat().st_size
            if csize > 0:
                aligned = _align_up(out.tell(), align)
                _pad_to(out, aligned)
                new_offset = out.tell()
                written = _stream_file(cover, out)
                if written != csize:
                    raise M360Error(f"Short read while merging {cover}: expected {csize}, got {written}.")
            else:
                new_offset = 0
            upsert_entry(M360Entry(mount="meta", path=cover_name, offset=new_offset, size=csize,
                                   crc32=_file_crc32(cover)))

        new_toc_offset = _align_up(out.tell(), align)
        _pad_to(out, new_toc_offset)

        dlc_count = _count_dlc_packages([e.path for e in merged_entries if e.mount.lower() == "content"])
        disc_count = max(base_info.toc.disc_count, addon_info.toc.disc_count if addon_info else 1)
        if any(m.lower() == "disc2" for m in mounts_order):
            disc_count = max(disc_count, 2)
        if any(m.lower() == "disc3" for m in mounts_order):
            disc_count = max(disc_count, 3)

        merged_game_id = base_info.toc.game_id or (addon_info.toc.game_id if addon_info else "")
        merged_title_id = base_info.toc.title_id or (addon_info.toc.title_id if addon_info else "")
        merged_display_name = base_info.toc.display_name or (addon_info.toc.display_name if addon_info else "")
        merged_update_label = (addon_info.toc.update_label if addon_info else "") or base_info.toc.update_label
        shader_seed_files = _extract_meta_dir_files(merged_entries, "shader_seed")
        has_shader_seed = bool(shader_seed_files)
        shader_prebuild_files = _extract_meta_dir_files(merged_entries, "shader_prebuild")
        has_shader_prebuild = bool(shader_prebuild_files)

        version = VERSION
        toc_obj: dict[str, object] = {
            "version": version,
            "game_id": merged_game_id,
            "title_id": merged_title_id,
            "display_name": merged_display_name,
            "disc_count": disc_count,
            "mounts": mounts_order,
            "dlc_count": dlc_count,
            "entries": [e.to_dict() for e in merged_entries],
        }
        if merged_update_label:
            toc_obj["update_label"] = merged_update_label
        if has_shader_seed:
            toc_obj["has_shader_seed"] = True
            toc_obj["shader_seed_files"] = shader_seed_files
        if has_shader_prebuild:
            toc_obj["has_shader_prebuild"] = True
            toc_obj["shader_prebuild_files"] = shader_prebuild_files

        toc_bytes = json.dumps(toc_obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        new_toc_size = len(toc_bytes)
        new_toc_crc32 = zlib.crc32(toc_bytes) & 0xFFFFFFFF

        out.write(toc_bytes)
        new_total_size = out.tell()
        out.flush()
        os.fsync(out.fileno())

        # Atomic commit point: swap the 64-byte header at offset 0.
        header_bytes = HEADER_STRUCT.pack(
            MAGIC,
            version,
            FLAGS,
            new_toc_offset,
            new_toc_size,
            new_toc_crc32,
            align,
            new_total_size,
            b"\x00" * 24,
        )
        out.seek(0)
        out.write(header_bytes)
        out.flush()
        os.fsync(out.fileno())

    return M360Info(
        header=M360Header(
            version=version,
            flags=FLAGS,
            toc_offset=new_toc_offset,
            toc_size=new_toc_size,
            toc_crc32=new_toc_crc32,
            payload_align=align,
            total_size=new_total_size,
        ),
        toc=M360Toc(
            version=version,
            game_id=merged_game_id,
            title_id=merged_title_id,
            display_name=merged_display_name,
            disc_count=disc_count,
            mounts=mounts_order,
            dlc_count=dlc_count,
            entries=merged_entries,
            update_label=merged_update_label,
            has_shader_seed=has_shader_seed,
            shader_seed_files=shader_seed_files,
            has_shader_prebuild=has_shader_prebuild,
            shader_prebuild_files=shader_prebuild_files,
        ),
        file_size=new_total_size,
    )


def format_size(size_bytes: int) -> str:
    if size_bytes >= 1 << 30:
        return f"{size_bytes / (1 << 30):.2f} GiB"
    if size_bytes >= 1 << 20:
        return f"{size_bytes / (1 << 20):.1f} MiB"
    if size_bytes >= 1 << 10:
        return f"{size_bytes / (1 << 10):.1f} KiB"
    return f"{size_bytes} B"


def format_info(info: M360Info, path: Path) -> str:
    lines = [
        f"Archive:      {path}",
        f"Display Name: {info.toc.display_name}",
        f"Game ID:      {info.toc.game_id}",
        f"Title ID:     {info.toc.title_id or '(unknown)'}",
        f"Format:       M360 v{info.header.version} (align {info.header.payload_align} B)",
        f"Total Size:   {info.header.total_size:,} bytes ({format_size(info.header.total_size)})",
        f"TOC:          offset {info.header.toc_offset:,}, size {info.header.toc_size:,} bytes, CRC32 0x{info.header.toc_crc32:08X}",
        f"Discs / DLCs: {info.toc.disc_count} disc(s), {info.toc.dlc_count} DLC(s)",
        f"Total Files:  {len(info.toc.entries):,}",
    ]
    if info.toc.update_label:
        lines.append(f"Update:       {info.toc.update_label}")
    with_crc = sum(e.crc32 is not None for e in info.toc.entries)
    lines.append(f"Checksums:    {with_crc:,}/{len(info.toc.entries):,} entries carry a crc32")
    if any(e.compression != "none" for e in info.toc.entries):
        logical, stored = info.logical_total, info.stored_total
        pct = 100.0 * stored / logical if logical else 100.0
        lines.append(
            f"Stored:       {format_size(stored)} ({pct:.1f}% of {format_size(logical)} - "
            f"saved {format_size(logical - stored)})"
        )
        parts = [
            f"{c} {v['files']:,} file(s) {format_size(v['stored'])}/{format_size(v['size'])}"
            for c, v in sorted(info.codec_stats().items())
        ]
        lines.append(f"Codecs:       {'; '.join(parts)}")
    stats = info.mount_stats()
    lines.append("Mounts:")
    for mount in info.toc.mounts:
        count, nbytes = stats.get(mount, (0, 0))
        lines.append(f"  - {mount:<10} {count:>6,} file(s)   {format_size(nbytes)}")
    meta = info.meta_summary()
    cover_meta = meta["cover"]
    seed_meta = meta["shader_seed"]
    prebuild_meta = meta["shader_prebuild"]
    assert isinstance(seed_meta, dict) and isinstance(prebuild_meta, dict)
    if cover_meta is not None or seed_meta["count"] > 0 or prebuild_meta["count"] > 0:
        lines.append("Meta:")
        if isinstance(cover_meta, dict):
            lines.append(f"  - cover:       {cover_meta['path']} ({format_size(int(cover_meta['size']))})")
        if int(seed_meta["count"]) > 0:
            lines.append(
                f"  - shader_seed: {seed_meta['count']} file(s), {format_size(int(seed_meta['bytes']))}"
            )
        if int(prebuild_meta["count"]) > 0:
            lines.append(
                f"  - shader_prebuild: {prebuild_meta['count']} file(s), "
                f"{format_size(int(prebuild_meta['bytes']))}"
            )
    return "\n".join(lines)
