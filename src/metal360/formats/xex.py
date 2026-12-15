# SPDX-License-Identifier: 0BSD
"""XEX2 header reader (public layout: Free60 wiki "XEX").

Only the unencrypted part is read: the fixed header and the optional-header
table. The execution-info optional header (key 0x00040006) carries the media
id, version, base version and title id. Nothing is decrypted or decompressed."""

from __future__ import annotations

import struct
from dataclasses import dataclass

from metal360.formats.errors import FormatError

MAGICS = (b"XEX2", b"XEX1")
KEY_EXECUTION_INFO = 0x00040006
HEADER_READ = 0x4000  # enough for the magic and module flags; use read_header() to parse
MAX_HEADER = 1 << 20  # cap on a header size taken from the file itself


@dataclass(frozen=True)
class XexInfo:
    title_id: str       # 8 upper-case hex digits
    media_id: str       # 8 upper-case hex digits
    version: int
    base_version: int
    platform: int
    executable_type: int
    disc_number: int
    disc_count: int
    module_flags: int


def read_header(read) -> bytes:
    """The whole XEX header. `read(n)` returns the file's first n bytes. The header size is the PE data offset
    (u32 BE at 0x08), so large headers (execution info past 0x4000) parse; capped at MAX_HEADER."""
    head = read(24)
    if len(head) < 24 or head[:4] not in MAGICS:
        return head
    return read(min(max(struct.unpack_from(">I", head, 8)[0], 24), MAX_HEADER))


def parse_xex_header(data: bytes) -> XexInfo:
    """Parse the first bytes of a XEX file (at least the optional-header table)."""
    if len(data) < 24 or data[:4] not in MAGICS:
        raise FormatError("not a XEX executable (bad magic)")
    module_flags, _pe_off, _res, _sec_off, count = struct.unpack(">5I", data[4:24])
    if count > 256 or 24 + count * 8 > len(data):
        raise FormatError("XEX optional-header table is truncated or implausible")
    exec_off = None
    for i in range(count):
        key, value = struct.unpack(">2I", data[24 + i * 8: 32 + i * 8])
        if key == KEY_EXECUTION_INFO:
            exec_off = value
            break
    if exec_off is None:
        raise FormatError("XEX has no execution-info header, so no title id")
    if exec_off + 24 > len(data):
        raise FormatError("XEX execution-info header lies outside the file header")
    media, version, base, title, plat, etype, disc, discs = struct.unpack(
        ">4I4B", data[exec_off: exec_off + 20])
    return XexInfo(f"{title:08X}", f"{media:08X}", version, base, plat, etype, disc, discs, module_flags)


KEY_RESOURCE_INFO = 0x000002FF
XDBF_TITLE_IMAGE = (2, 0x8000)  # namespace image, id: the title's own icon (a PNG)


def title_icon(xex: bytes, image: bytes) -> bytes | None:
    """The title image (PNG) from the XDBF resource the executable carries, or None. `image` is the loaded image
    (image.bin); the resource table in the XEX header gives each resource's address in it."""
    try:
        _flags, _pe, _res, sec_off, count = struct.unpack(">5I", xex[4:24])
        load = struct.unpack(">I", xex[sec_off + 0x110: sec_off + 0x114])[0]
        heads = dict(struct.unpack(">2I", xex[24 + i * 8: 32 + i * 8]) for i in range(count))
        if KEY_RESOURCE_INFO not in heads:
            return None
        off = heads[KEY_RESOURCE_INFO]
        size = struct.unpack(">I", xex[off: off + 4])[0]
        for e in range(off + 4, off + size, 16):
            addr, length = struct.unpack(">2I", xex[e + 8: e + 16])
            db = image[addr - load: addr - load + length]
            if db[:4] != b"XDBF":
                continue
            _magic, _ver, table_len, n, free_len, _free = struct.unpack(">6I", db[:24])
            data = 24 + table_len * 18 + free_len * 8
            for i in range(n):
                ns, ident, at, ln = struct.unpack(">HQII", db[24 + i * 18: 42 + i * 18])
                png = db[data + at: data + at + ln]
                if (ns, ident) == XDBF_TITLE_IMAGE and png[:8] == b"\x89PNG\r\n\x1a\n":
                    return png
    except (struct.error, IndexError):
        pass
    return None
