# SPDX-License-Identifier: 0BSD
import hashlib
import os
import struct
import sys
import unittest
from pathlib import Path

from metal360.formats import xex_image
from metal360.formats.errors import FormatError


def build_xex(payload: bytes, image_size: int, comp: int, comp_info: bytes, enc: int = 0) -> bytes:
    """A minimal XEX2: header, one file-format-info optional header, security info, payload."""
    sec_off, fmt_off, pe_off = 0x40, 0x20, 0x1000
    hdr = bytearray(pe_off)
    hdr[0:4] = b"XEX2"
    struct.pack_into(">5I", hdr, 4, 1, pe_off, 0, sec_off, 1)
    struct.pack_into(">2I", hdr, 24, xex_image.KEY_FILE_FORMAT_INFO, fmt_off)
    struct.pack_into(">IHH", hdr, fmt_off, 8 + len(comp_info), enc, comp)
    hdr[fmt_off + 8: fmt_off + 8 + len(comp_info)] = comp_info
    struct.pack_into(">2I", hdr, sec_off, 0x400, image_size)
    struct.pack_into(">I", hdr, sec_off + 0x110, 0x82000000)
    return bytes(hdr) + payload


class BasicTest(unittest.TestCase):
    def test_data_and_zero_runs(self):
        info = struct.pack(">4I", 4, 8, 2, 4)
        x = build_xex(b"ABCD" + b"EF", 18, xex_image.COMP_BASIC, info)
        self.assertEqual(xex_image.extract_image(x), b"ABCD" + bytes(8) + b"EF" + bytes(4))

    def test_truncated_payload_is_refused(self):
        info = struct.pack(">2I", 100, 0)
        with self.assertRaises(FormatError):
            xex_image.extract_image(build_xex(b"short", 100, xex_image.COMP_BASIC, info))

    def test_uncompressed(self):
        x = build_xex(b"0123456789", 8, xex_image.COMP_NONE, b"")
        self.assertEqual(xex_image.extract_image(x), b"01234567")

    def test_bad_magic(self):
        with self.assertRaises(FormatError):
            xex_image.read_format(b"NOPE" + bytes(60))


class LzxTest(unittest.TestCase):
    @staticmethod
    def uncompressed_block(data: bytes) -> bytes:
        """One LZX frame holding a single uncompressed block: header bits, repeat offsets, raw bytes."""
        bits = [(0, 1), (3, 3), (len(data) >> 8, 16), (len(data) & 0xFF, 8)]  # no E8, type 3, 24-bit length
        acc, n = 0, 0
        for v, w in bits:
            acc = (acc << w) | v
            n += w
        pad = (-n) % 16
        acc <<= pad
        n += pad
        out = bytearray()
        for i in range(n // 16):
            word = (acc >> (n - 16 * (i + 1))) & 0xFFFF
            out += struct.pack("<H", word)
        out += struct.pack("<3I", 1, 1, 1) + data + (b"\0" if len(data) & 1 else b"")
        return bytes(out)

    def test_uncompressed_block_chain(self):
        data = bytes(range(200))
        frame = self.uncompressed_block(data)
        block = bytes(4) + bytes(20) + struct.pack(">H", len(frame)) + frame
        payload = block
        info = struct.pack(">2I", 0x20000, len(block)) + bytes(20)
        x = build_xex(payload, len(data), xex_image.COMP_NORMAL, info)
        self.assertEqual(xex_image.extract_image(x), data)

    def test_bad_window(self):
        with self.assertRaises(FormatError):
            xex_image.expand_lzx(b"", 12345, 0, 10)


@unittest.skipUnless(sys.platform == "darwin", "AES comes from macOS CommonCrypto")
class AesTest(unittest.TestCase):
    def test_fips197_vector(self):
        k = bytes.fromhex("000102030405060708090a0b0c0d0e0f")
        c = bytes.fromhex("69c4e0d86a7b0430d8cdb78070b4c55a")
        p = bytes.fromhex("00112233445566778899aabbccddeeff")
        self.assertEqual(xex_image.aes128_decrypt(k, c, cbc=False), p)

    def test_cbc_chains(self):
        k = bytes(16)
        c1 = xex_image.aes128_decrypt(k, bytes(16), cbc=False)  # D(0)
        self.assertEqual(xex_image.aes128_decrypt(k, bytes(32), cbc=True), c1 + c1)  # second block xors previous (0)


class SdkKeysTest(unittest.TestCase):
    def test_reads_the_loader_table(self):
        import tempfile
        with tempfile.TemporaryDirectory() as t:
            d = Path(t) / "src" / "system"
            d.mkdir(parents=True)
            vals = ", ".join(f"0x{i:02X}" for i in range(16))
            (d / "xex_module.cpp").write_text("static const uint8_t xe_xex2_retail_key[16] = {" + vals + "};\n")
            keys = xex_image.sdk_keys(t)
            self.assertEqual(keys[0], bytes(range(16)))
            self.assertEqual(keys[1], bytes(16))

    def test_reads_the_kernel_layout(self):
        import tempfile
        with tempfile.TemporaryDirectory() as t:
            d = Path(t) / "src" / "filesystem"
            d.mkdir(parents=True)
            vals = ", ".join(f"0x{i:02X}" for i in range(16))
            (d / "xex.cpp").write_text("constexpr std::array<Key, 4> kMasterKeys = {{\n    {" + vals + "},\n    {},\n}};\n")
            self.assertEqual(xex_image.sdk_keys(t)[0], bytes(range(16)))

    def test_missing_table_is_refused(self):
        import tempfile
        with tempfile.TemporaryDirectory() as t:
            with self.assertRaises(FormatError):
                xex_image.sdk_keys(t)


def aes_encrypt(key: bytes, block: bytes) -> bytes:
    import ctypes
    out, moved = ctypes.create_string_buffer(16), ctypes.c_size_t(0)
    xex_image._commoncrypto().CCCrypt(0, 0, 2, key, 16, None, block, 16, out, 16, ctypes.byref(moved))
    return out.raw


def build_patch(base: bytes, header_records: bytes, image_records: bytes, image_key_source: bytes | None = None,
                window: int = 0x10000) -> bytes:
    """A minimal unencrypted .xexp for `base`: file-format info, delta descriptor, one image block."""
    session = xex_image.aes128_decrypt(bytes(16), base[0x190:0x1A0], cbc=False)  # build_xex key is all zero
    iks = aes_encrypt(session, session) if image_key_source is None else image_key_source
    block = bytes(24) + image_records
    hdr = bytearray(0x1000)
    hdr[0:4] = b"XEX2"
    struct.pack_into(">5I", hdr, 4, 0x50, 0x1000, 0, 0x60, 2)
    struct.pack_into(">4I", hdr, 24, xex_image.KEY_FILE_FORMAT_INFO, 0x220, xex_image.KEY_DELTA_PATCH_DESCRIPTOR, 0x300)
    struct.pack_into(">IHH2I", hdr, 0x220, 36, 0, 3, window, len(block))
    hdr[0x230:0x244] = hashlib.sha1(block).digest()
    image_size = struct.unpack(">I", base[0x44:0x48])[0]
    struct.pack_into(">I", hdr, 0x300, 0x4C + len(header_records))
    hdr[0x320:0x330] = iks
    struct.pack_into(">7I", hdr, 0x330, 0x1000, 0, 0, 0, 0, image_size, 0)
    hdr[0x34C:0x34C + len(header_records)] = header_records
    return bytes(hdr) + block


@unittest.skipUnless(sys.platform == "darwin", "AES comes from macOS CommonCrypto")
class PatchTest(unittest.TestCase):
    def setUp(self):
        self.image = bytes(i * 7 & 0xFF for i in range(0x9000))
        base = bytearray(build_xex(self.image, len(self.image), xex_image.COMP_NONE, b""))
        struct.pack_into(">I", base, 0x800, 0x9100)  # the new image size, which the header record copies in
        self.base = bytes(base)
        self.lzx = bytes(i * 13 & 0xFF for i in range(0x8100))  # two LZX frames
        frame = LzxTest.uncompressed_block(self.lzx)
        self.records = (struct.pack(">2I2H", 0, 0x10, 8, 0) + struct.pack(">2I2H", 0x20, 0x30, 8, 1)
                        + struct.pack(">2I2H", 0, 0x1000, len(self.lzx), len(frame)) + frame)
        self.header_records = struct.pack(">2I2H", 0x800, 0x44, 4, 1)

    def expected(self) -> bytes:
        img = bytearray(self.image + bytes(0x100))
        img[0x10:0x18] = bytes(8)
        img[0x30:0x38] = img[0x20:0x28]
        img[0x1000:0x1000 + len(self.lzx)] = self.lzx
        return bytes(img)

    def test_patch_resizes_and_applies_each_record_kind(self):
        patch = build_patch(self.base, self.header_records, self.records)
        self.assertEqual(xex_image.apply_patch(self.base, patch), self.expected())

    def test_patch_for_another_executable_is_refused(self):
        patch = build_patch(self.base, self.header_records, self.records, image_key_source=bytes(16))
        with self.assertRaises(FormatError):
            xex_image.apply_patch(self.base, patch)

    def test_full_replacement_update_is_refused(self):
        with self.assertRaises(FormatError):
            xex_image.apply_patch(self.base, build_xex(b"", 0, xex_image.COMP_NONE, b""))

    def test_build_image_follows_the_update(self):
        import tempfile
        from metal360.pipeline import codegen
        with tempfile.TemporaryDirectory() as t:
            xex, out = Path(t) / "default.xex", Path(t) / "out"
            out.mkdir()
            xex.write_bytes(self.base)
            self.assertEqual(codegen.ensure_image(out, xex).read_bytes(), self.image)
            Path(t, "default.xexp").write_bytes(build_patch(self.base, self.header_records, self.records))
            self.assertEqual(codegen.ensure_image(out, xex).read_bytes(), self.expected())


@unittest.skipUnless(sys.platform == "darwin", "AES comes from macOS CommonCrypto")
class RealXexTest(unittest.TestCase):
    def test_bo1_image_has_pe_header_and_size(self):
        path = Path(os.environ.get("METAL360_TEST_BO1_XEX", Path.home() / "Games/Xbox360/bo1/disc/default.xex"))
        sdk = os.environ.get("METAL360_SDK_DIR")
        if not path.is_file() or not sdk:
            self.skipTest("needs a BO1 default.xex and METAL360_SDK_DIR")
        image = xex_image.extract_image(path.read_bytes(), xex_image.sdk_keys(sdk))
        self.assertEqual(len(image), 0x2070000)
        self.assertEqual(image[:2], b"MZ")


if __name__ == "__main__":
    unittest.main()


class TitleIconTest(unittest.TestCase):
    def test_finds_title_image_in_xdbf_resource(self):
        import struct
        from metal360.formats.xex import title_icon
        png = b"\x89PNG\r\n\x1a\n" + b"icon"
        # XDBF: header, 2 entries (a string, then the title image), no free table, then data.
        db = struct.pack(">6I", 0x58444246, 0x10000, 2, 2, 0, 0)
        db += struct.pack(">HQII", 3, 1, 0, 3) + struct.pack(">HQII", 2, 0x8000, 3, len(png)) + b"abc" + png
        load, res_at = 0x82000000, 0x100
        image = bytes(res_at) + db
        sec, res = 0x40, 0x200
        xex = bytearray(0x300)
        xex[:24] = b"XEX2" + struct.pack(">5I", 0, 0, 0, sec, 1)
        xex[24:32] = struct.pack(">2I", 0x2FF, res)
        xex[sec + 0x110: sec + 0x114] = struct.pack(">I", load)
        xex[res: res + 20] = struct.pack(">I", 20) + b"4D5307E6" + struct.pack(">2I", load + res_at, len(db))
        self.assertEqual(title_icon(bytes(xex), image), png)
        self.assertIsNone(title_icon(bytes(xex), bytes(len(image))))
