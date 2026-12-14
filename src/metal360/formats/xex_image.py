# SPDX-License-Identifier: 0BSD
"""XEX2 image extractor: the decrypted, decompressed executable image (`image.bin`).

Clean-room from the public layout documents (Free60 wiki "XEX", the LZX format in MS-PATCH 2.2) and the public
AES-128 standard. Reads the file-format-info header (key 0x000003FF) and the security info, then:

  1. decrypts the payload (AES-128-CBC, zero IV) with the session key, which is the file key from the security
     info decrypted (AES-128-ECB) with a console key the caller supplies;
  2. expands it: none, "basic" (data/zero-run pairs) or "normal" (LZX).

The result is `image_size` bytes that start at the load address (the `REX_IMAGE_BASE` of the generated code).
No key material lives in this repository (docs/content-safety.md): `sdk_keys` reads the retail key from the
pinned SDK source tree the build already needs, which carries it for its own loader. AES uses the macOS system library through ctypes, so there is no third-party dependency."""

from __future__ import annotations

import ctypes
import hashlib
import struct
from dataclasses import dataclass

from metal360.formats.errors import FormatError

KEY_FILE_FORMAT_INFO = 0x000003FF
KEY_BASE_ADDRESS = 0x00010201

DEV_KEY = bytes(16)   # the development-kit key is all zero

ENC_NONE, ENC_NORMAL = 0, 1
COMP_NONE, COMP_BASIC, COMP_NORMAL = 0, 1, 2


@dataclass(frozen=True)
class XexFormat:
    encryption: int
    compression: int
    pe_offset: int          # where the payload starts in the file
    image_size: int
    load_address: int
    file_key: bytes         # 16 bytes, encrypted
    basic_blocks: tuple[tuple[int, int], ...] = ()   # (data size, zero size)
    window_size: int = 0
    first_block_size: int = 0


def _u32(d: bytes, o: int) -> int:
    return struct.unpack(">I", d[o:o + 4])[0]


def _opt_headers(data: bytes) -> dict[int, int]:
    count = _u32(data, 20)
    if count > 256 or 24 + count * 8 > len(data):
        raise FormatError("XEX optional-header table is truncated or implausible")
    return dict(struct.unpack(">2I", data[24 + i * 8: 32 + i * 8]) for i in range(count))


def read_format(data: bytes) -> XexFormat:
    """Parse the headers needed to extract the image from the start of a XEX file."""
    if len(data) < 24 or data[:4] != b"XEX2":
        raise FormatError("not a XEX2 executable (bad magic)")
    pe_offset, sec_off = _u32(data, 8), _u32(data, 16)
    opt = _opt_headers(data)
    if KEY_FILE_FORMAT_INFO not in opt:
        raise FormatError("XEX has no file-format header, so its payload cannot be read")
    off = opt[KEY_FILE_FORMAT_INFO]
    size, enc, comp = struct.unpack(">IHH", data[off:off + 8])
    image_size = _u32(data, sec_off + 4)
    load = _u32(data, sec_off + 0x110)
    file_key = data[sec_off + 0x150: sec_off + 0x160]
    if len(file_key) != 16:
        raise FormatError("XEX security info is truncated")
    blocks: tuple[tuple[int, int], ...] = ()
    window = first = 0
    if comp == COMP_BASIC:
        n = (size - 8) // 8
        blocks = tuple(struct.unpack(">2I", data[off + 8 + 8 * i: off + 16 + 8 * i]) for i in range(n))
    elif comp == COMP_NORMAL:
        window, first = struct.unpack(">2I", data[off + 8: off + 16])
    elif comp != COMP_NONE:
        raise FormatError(f"XEX compression type {comp} is not known")
    if enc not in (ENC_NONE, ENC_NORMAL):
        raise FormatError(f"XEX encryption type {enc} is not known")
    return XexFormat(enc, comp, pe_offset, image_size, load, file_key, blocks, window, first)


# ---- AES-128 through CommonCrypto ------------------------------------------------------------------------------

_cc = None


def _commoncrypto():
    global _cc
    if _cc is None:
        try:
            _cc = ctypes.CDLL("/usr/lib/system/libcommonCrypto.dylib")
        except OSError as e:  # not macOS
            raise FormatError("reading an encrypted XEX needs the macOS CommonCrypto library") from e
        _cc.CCCrypt.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t,
                                ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t,
                                ctypes.POINTER(ctypes.c_size_t)]
        _cc.CCCrypt.restype = ctypes.c_int32
    return _cc


def aes128_decrypt(key: bytes, data: bytes, cbc: bool) -> bytes:
    """AES-128 decrypt of whole 16-byte blocks: CBC with a zero IV, or ECB. No padding."""
    if len(data) % 16:
        raise FormatError("encrypted data is not a whole number of AES blocks")
    out = ctypes.create_string_buffer(len(data))
    moved = ctypes.c_size_t(0)
    k_decrypt, k_aes, k_ecb = 1, 0, 2
    rc = _commoncrypto().CCCrypt(k_decrypt, k_aes, 0 if cbc else k_ecb, key, 16, bytes(16) if cbc else None,
                                 data, len(data), out, len(data), ctypes.byref(moved))
    if rc != 0:
        raise FormatError(f"AES decrypt failed (CommonCrypto status {rc})")
    return out.raw[:moved.value]


# ---- expansion -------------------------------------------------------------------------------------------------

def expand_basic(payload: bytes, blocks, image_size: int) -> bytes:
    out = bytearray()
    pos = 0
    for data_size, zero_size in blocks:
        if pos + data_size > len(payload):
            raise FormatError("XEX payload ends inside a data block")
        out += payload[pos:pos + data_size]
        pos += data_size
        out += bytes(zero_size)
    if len(out) < image_size:
        out += bytes(image_size - len(out))
    return bytes(out[:image_size])


FRAME = 0x8000
MIN_MATCH = 2
NUM_CHARS = 256
NUM_PRIMARY_LEN = 7
NUM_SECONDARY_LEN = 249
ALIGNED_SYMBOLS = 8
PRETREE_SYMBOLS = 20


def _extra_bits(slots: int) -> list[int]:
    return [0 if i < 4 else (i - 2) >> 1 if i < 36 else 17 for i in range(slots)]


def _position_base(extra: list[int]) -> list[int]:
    base, acc = [], 0
    for e in extra:
        base.append(acc)
        acc += 1 << e
    return base


def _slots_for_window(window_bits: int) -> int:
    table = {15: 30, 16: 32, 17: 34, 18: 36, 19: 38, 20: 42, 21: 50, 22: 66, 23: 98, 24: 162, 25: 290}
    if window_bits not in table:
        raise FormatError(f"LZX window of {window_bits} bits is not supported")
    return table[window_bits]


def _build_table(lengths: list[int]):
    """Canonical Huffman decode table: (table, maxlen); index = next maxlen bits, entry = (symbol << 5) | length."""
    maxlen = max(lengths) if lengths else 0
    if maxlen == 0:
        return [0], 0
    count = [0] * (maxlen + 1)
    for l in lengths:
        if l:
            count[l] += 1
    code = 0
    next_code = [0] * (maxlen + 2)
    for l in range(1, maxlen + 1):
        code = (code + count[l - 1]) << 1 if l > 1 else 0
        next_code[l] = code
    table = [0] * (1 << maxlen)
    for sym, l in enumerate(lengths):
        if not l:
            continue
        c = next_code[l]
        next_code[l] += 1
        lo = c << (maxlen - l)
        if lo + (1 << (maxlen - l)) > len(table):
            raise FormatError("LZX Huffman lengths over-subscribe the code")
        entry = (sym << 5) | l
        for i in range(lo, lo + (1 << (maxlen - l))):
            table[i] = entry
    return table, maxlen


class _Bits:
    """MSB-first bits out of 16-bit little-endian words (the LZX bit order)."""

    def __init__(self, buf: bytes):
        self.buf = buf if len(buf) % 2 == 0 else buf + b"\0"
        self.pos = 0
        self.val = 0
        self.n = 0

    def need(self, n: int):
        while self.n < n:
            if self.pos >= len(self.buf):
                self.val <<= 16
            else:
                self.val = (self.val << 16) | (self.buf[self.pos] | (self.buf[self.pos + 1] << 8))
                self.pos += 2
            self.n += 16

    def read(self, n: int) -> int:
        if n == 0:
            return 0
        self.need(n)
        self.n -= n
        v = (self.val >> self.n) & ((1 << n) - 1)
        self.val &= (1 << self.n) - 1
        return v

    def to_bytes(self):
        """Drop the bit buffer back to a byte position (whole words only): for uncompressed blocks."""
        self.n -= self.n % 16
        self.pos -= (self.n // 16) * 2
        self.val = 0
        self.n = 0

    def raw(self, count: int) -> bytes:
        self.to_bytes()
        got = self.buf[self.pos:self.pos + count]
        if len(got) != count:
            raise FormatError("LZX uncompressed block runs past its chunk")
        self.pos += count
        return got

    def sym(self, table, maxlen: int) -> int:
        if maxlen == 0:
            return table[0] >> 5
        self.need(maxlen)
        e = table[(self.val >> (self.n - maxlen)) & ((1 << maxlen) - 1)]
        l = e & 31
        if not l:
            raise FormatError("LZX stream has an invalid Huffman code")
        self.n -= l
        self.val &= (1 << self.n) - 1
        return e >> 5


class _Lzx:
    def __init__(self, window_size: int):
        bits = window_size.bit_length() - 1
        if window_size != 1 << bits:
            raise FormatError("LZX window size is not a power of two")
        self.slots = _slots_for_window(bits)
        self.extra = _extra_bits(self.slots)
        self.base = _position_base(self.extra)
        self.main_symbols = NUM_CHARS + self.slots * 8
        self.main_len = [0] * self.main_symbols
        self.len_len = [0] * NUM_SECONDARY_LEN
        self.r = [1, 1, 1]
        self.out = bytearray()
        self.header_read = False
        self.block_type = 0
        self.block_remaining = 0
        self.block_length = 0
        self.main_table = self.len_table = self.aligned_table = None
        self.pending = 0         # match bytes carried across a frame boundary

    def _read_lengths(self, b: _Bits, lengths: list[int], first: int, last: int):
        pre = [b.read(4) for _ in range(PRETREE_SYMBOLS)]
        ptable = _build_table(pre)
        i = first
        while i < last:
            z = b.sym(*ptable)
            if z == 17:
                run = b.read(4) + 4
                lengths[i:i + run] = [0] * min(run, last - i)
                i += run
            elif z == 18:
                run = b.read(5) + 20
                lengths[i:i + run] = [0] * min(run, last - i)
                i += run
            elif z == 19:
                run = b.read(1) + 4
                z2 = b.sym(*ptable)
                v = (lengths[i] - z2 + 17) % 17
                for j in range(min(run, last - i)):
                    lengths[i + j] = v
                i += run
            else:
                lengths[i] = (lengths[i] - z + 17) % 17
                i += 1

    def _block_header(self, b: _Bits):
        if self.block_type == 3 and self.block_length & 1:
            pass  # the pad byte of an odd-length uncompressed block is consumed with the block
        if not self.header_read:
            if b.read(1):
                raise FormatError("LZX stream asks for E8 translation, which XEX images do not use")
            self.header_read = True
        self.block_type = b.read(3)
        hi = b.read(16)
        lo = b.read(8)
        self.block_length = self.block_remaining = (hi << 8) | lo
        if self.block_type in (1, 2):
            if self.block_type == 2:
                aligned = [b.read(3) for _ in range(ALIGNED_SYMBOLS)]
                self.aligned_table = _build_table(aligned)
            self._read_lengths(b, self.main_len, 0, NUM_CHARS)
            self._read_lengths(b, self.main_len, NUM_CHARS, self.main_symbols)
            self.main_table = _build_table(self.main_len)
            self._read_lengths(b, self.len_len, 0, NUM_SECONDARY_LEN)
            self.len_table = _build_table(self.len_len)
        elif self.block_type == 3:
            # Uncompressed: re-align to the byte, then three little-endian repeat offsets.
            self.r = list(struct.unpack("<3I", b.raw(12)))
        else:
            raise FormatError(f"LZX block type {self.block_type} is invalid")

    def frame(self, b: _Bits, want: int):
        """Decode one frame of input into `want` more output bytes."""
        out = self.out
        target = len(out) + want
        main_t, main_m = None, 0
        # carried-over match
        if self.pending:
            n = min(self.pending, target - len(out))
            off = self.r[0]
            for _ in range(n):
                out.append(out[-off])
            self.pending -= n
            self.block_remaining -= n
        r0, r1, r2 = self.r
        while len(out) < target:
            if self.block_remaining <= 0:
                self.r = [r0, r1, r2]
                self._block_header(b)
                r0, r1, r2 = self.r
                continue
            if self.block_type == 3:
                n = min(self.block_remaining, target - len(out))
                out += b.raw(n)
                if n == self.block_remaining and self.block_length & 1:
                    b.pos += 1  # the pad byte after an odd-length block
                self.block_remaining -= n
                continue
            main_t, main_m = self.main_table
            len_t, len_m = self.len_table
            aligned = self.block_type == 2
            while self.block_remaining > 0 and len(out) < target:
                s = b.sym(main_t, main_m)
                if s < NUM_CHARS:
                    out.append(s)
                    self.block_remaining -= 1
                    continue
                s -= NUM_CHARS
                length = s & 7
                if length == NUM_PRIMARY_LEN:
                    length += b.sym(len_t, len_m)
                length += MIN_MATCH
                slot = s >> 3
                if slot == 0:
                    off = r0
                elif slot == 1:
                    off = r1
                    r1, r0 = r0, r1
                elif slot == 2:
                    off = r2
                    r2, r0 = r0, r2
                else:
                    e = self.extra[slot]
                    if aligned and e >= 3:
                        v = (b.read(e - 3) << 3) | b.sym(*self.aligned_table)
                    else:
                        v = b.read(e)
                    off = self.base[slot] - 2 + v
                    r2, r1, r0 = r1, r0, off
                if off <= 0 or off > len(out):
                    raise FormatError("LZX match points before the start of the image")
                room = target - len(out)
                n = min(length, room)
                start = len(out) - off
                if off >= n:
                    out += out[start:start + n]
                else:
                    for i in range(n):
                        out.append(out[start + i])
                self.block_remaining -= n
                if n < length:
                    self.pending = length - n
                    self.r = [r0, r1, r2]
                    return
        self.r = [r0, r1, r2]


def expand_lzx(payload: bytes, window_size: int, first_block_size: int, image_size: int) -> bytes:
    """The payload is a chain of blocks. The file-format header gives the size of the first one; the data of each
    block starts with a 24-byte record (u32 size of the NEXT block, 20-byte hash), then chunks up to the block's
    end. A chunk is [u16 big-endian length][LZX data for one 32 KiB frame]; the LZX state carries across chunks."""
    lz = _Lzx(window_size)
    pos, cur = 0, first_block_size
    while cur and len(lz.out) < image_size:
        if pos + 24 > len(payload) or pos + cur > len(payload):
            raise FormatError("XEX payload ends before the image is complete")
        nxt = struct.unpack(">I", payload[pos:pos + 4])[0]
        end = pos + cur
        pos += 24
        while pos < end and len(lz.out) < image_size:
            (clen,) = struct.unpack(">H", payload[pos:pos + 2])
            pos += 2
            if clen == 0:
                break
            lz.frame(_Bits(payload[pos:pos + clen]), min(FRAME, image_size - len(lz.out)))
            pos += clen
        pos, cur = end, nxt
    if len(lz.out) < image_size:
        raise FormatError("LZX stream is shorter than the image")
    return bytes(lz.out[:image_size])


def sdk_keys(sdk_dir) -> tuple[bytes, ...]:
    """The keys to try, from the SDK source tree's own XEX loader (retail, then development)."""
    import re
    from pathlib import Path
    # v0.11 layout: kMasterKeys in src/filesystem/xex.cpp, retail first. Older: xe_xex2_retail_key in src/system.
    root = Path(sdk_dir) / "src"
    src = root / "filesystem" / "xex.cpp"
    pat = r"kMasterKeys\s*=\s*\{\{\s*\{([^}]*)\}"
    if not src.is_file():
        src = root / "system" / "xex_module.cpp"
        pat = r"xe_xex2_retail_key\s*\[\s*16\s*\]\s*=\s*\{([^}]*)\}"
    try:
        text = src.read_text(encoding="utf-8", errors="replace")
    except OSError as e:
        raise FormatError(f"Cannot read the SDK's XEX loader at {src} to find the decryption key: {e}") from e
    m = re.search(pat, text)
    if not m:
        raise FormatError(f"The SDK's XEX loader ({src}) has no retail key this extractor can read.")
    nums = re.findall(r"0[xX]([0-9a-fA-F]{2})", m.group(1))
    if len(nums) != 16:
        raise FormatError(f"The SDK's XEX loader ({src}) lists {len(nums)} key bytes, not 16.")
    return (bytes(int(n, 16) for n in nums), DEV_KEY)


def extract_image(data: bytes, keys: tuple[bytes, ...] = (DEV_KEY,)) -> bytes:
    """The executable image of a whole XEX2 file; `keys` are the console keys to try (see sdk_keys)."""
    fmt = read_format(data)
    payload = data[fmt.pe_offset:]
    if fmt.encryption == ENC_NORMAL:
        payload = payload[: len(payload) - len(payload) % 16]
        last = None
        for retail in keys:
            session = aes128_decrypt(retail, fmt.file_key, cbc=False)
            plain = aes128_decrypt(session, payload[:64], cbc=True)
            last = (session, plain)
            if _plausible(fmt, plain):
                break
        else:
            raise FormatError("XEX payload does not decrypt with any key given")
        payload = aes128_decrypt(last[0], payload, cbc=True)
    if fmt.compression == COMP_NONE:
        image = payload[:fmt.image_size]
    elif fmt.compression == COMP_BASIC:
        image = expand_basic(payload, fmt.basic_blocks, fmt.image_size)
    else:
        image = expand_lzx(payload, fmt.window_size, fmt.first_block_size, fmt.image_size)
    if len(image) != fmt.image_size:
        raise FormatError(f"image is {len(image)} bytes, the header says {fmt.image_size}")
    return image


def _plausible(fmt: XexFormat, plain: bytes) -> bool:
    """A decrypted payload start: the image begins with a PE header (basic/none), or the LZX block lead-in."""
    if fmt.compression == COMP_NORMAL:
        size = struct.unpack(">I", plain[:4])[0]
        return size < 0x10000000 and 0 < struct.unpack(">H", plain[24:26])[0] <= 0x8000 + 0x1000
    if fmt.compression == COMP_BASIC and fmt.basic_blocks:
        return plain[:2] == b"MZ"
    return plain[:2] == b"MZ"


# ---- title-update delta patches (.xexp) ---------------------------------------------------------------------------

KEY_DELTA_PATCH_DESCRIPTOR = 0x000005FF


def apply_delta(dest: bytearray, records: bytes, window_size: int):
    """Apply LZX delta records to `dest` in place. A record is {u32 old, u32 new, u16 size, u16 data size, data}:
    data size 0 zero-fills new..+size, 1 copies old to new, otherwise the data is an LZX stream whose window
    already holds dest[old:old+size] (the bytes being replaced). An all-zero record or the end stops the walk."""
    pos = 0
    while pos + 12 <= len(records):
        old, new, size, clen = struct.unpack(">2IHH", records[pos:pos + 12])
        if not (old or new or size or clen):
            break
        if new + size > len(dest) or old + size > len(dest):
            raise FormatError("XEX delta patch writes outside the image")
        if clen == 0:
            dest[new:new + size] = bytes(size)
        elif clen == 1:
            dest[new:new + size] = dest[old:old + size]
        else:
            if size > window_size:
                raise FormatError("XEX delta patch record is larger than its LZX window")
            lz = _Lzx(window_size)
            lz.out = bytearray(window_size - size) + dest[old:old + size]
            b = _Bits(records[pos + 12:pos + 12 + clen])
            for start in range(0, size, FRAME):
                if start:
                    b.to_bytes()  # each 32 KiB frame starts on a 16-bit boundary
                lz.frame(b, min(FRAME, size - start))
            dest[new:new + size] = lz.out[window_size:window_size + size]
        pos += 12 + (clen if clen > 1 else 0)


def apply_patch(base: bytes, patch: bytes, keys: tuple[bytes, ...] = (DEV_KEY,)) -> bytes:
    """The executable image of `base` with the title-update delta patch `patch` (its `.xexp`) applied, as the
    console loader does: patch the headers, re-derive the keys from them, then patch the image block by block."""
    retail = image = None
    for k in keys:
        try:
            image, retail = bytearray(extract_image(base, (k,))), k
            break
        except FormatError:
            continue
    if image is None:
        raise FormatError("the base XEX does not decrypt with any key given")
    if len(patch) < 24 or patch[:4] != b"XEX2":
        raise FormatError("title-update patch is not a XEX2 file (bad magic)")
    popt = _opt_headers(patch)
    if KEY_DELTA_PATCH_DESCRIPTOR not in popt or KEY_FILE_FORMAT_INFO not in popt:
        raise FormatError("title-update patch has no delta descriptor (a full replacement executable?)")
    d, f = popt[KEY_DELTA_PATCH_DESCRIPTOR], popt[KEY_FILE_FORMAT_INFO]
    dsize = _u32(patch, d)
    sot, hsrc, hsrc_n, htgt, isrc, isrc_n, itgt = struct.unpack(">7I", patch[d + 0x30:d + 0x4C])
    _, penc, _ = struct.unpack(">IHH", patch[f:f + 8])
    window, block = _u32(patch, f + 8), _u32(patch, f + 12)
    block_hash = patch[f + 16:f + 36]

    # Headers: grow or shrink to the target size, move the kept part, then apply the header records.
    header = bytearray(base[:_u32(base, 8)])
    orig_len, orig_size = len(header), len(image)
    target = sot or htgt + hsrc_n
    if hsrc > orig_len or hsrc_n > orig_len - hsrc or htgt > target:
        raise FormatError("title-update header patch is outside the executable's headers")
    header += bytes(max(0, target - orig_len))
    if hsrc:
        header[htgt:htgt + hsrc_n] = header[hsrc:hsrc + hsrc_n]
    if target < orig_len:
        header[target:] = bytes(len(header) - target)
    apply_delta(header, patch[d + 0x4C:d + dsize], window)
    del header[target:]

    # Keys: the patched headers carry the new base key; the patch's own key is encrypted with it.
    sec, psec = _u32(header, 16), _u32(patch, 16)
    orig_session = aes128_decrypt(retail, base[_u32(base, 16) + 0x150:_u32(base, 16) + 0x160], cbc=False)
    session = aes128_decrypt(retail, bytes(header[sec + 0x150:sec + 0x160]), cbc=False)
    if aes128_decrypt(session, patch[d + 0x20:d + 0x30], cbc=False) != orig_session:
        raise FormatError("title-update patch was made for a different executable (key check failed)")
    payload = patch[_u32(patch, 8):]
    if penc == ENC_NORMAL:
        payload = aes128_decrypt(aes128_decrypt(session, patch[psec + 0x150:psec + 0x160], cbc=False),
                                 payload[:len(payload) - len(payload) % 16], cbc=True)

    # Image: resize, move the kept part, clear the dropped tail, then apply each block's records.
    new_size = _u32(header, sec + 4)
    image += bytes(max(0, new_size - orig_size))
    if isrc:
        image[itgt:itgt + isrc_n] = image[isrc:isrc + isrc_n]
    if itgt + isrc_n < orig_size:
        image[itgt + isrc_n:orig_size] = bytes(orig_size - itgt - isrc_n)
    pos = 0
    while block:
        data = payload[pos:pos + block]
        if len(data) != block or hashlib.sha1(data).digest() != block_hash:
            raise FormatError("title-update patch block is truncated or its hash does not match")
        apply_delta(image, data[24:], window)
        pos += block
        block, block_hash = _u32(data, 0), data[4:24]
    return bytes(image[:new_size])
