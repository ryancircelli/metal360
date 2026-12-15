# SPDX-License-Identifier: 0BSD
"""XEX, XDVDFS and STFS readers against synthetic images."""

import os
import tempfile
import unittest
from pathlib import Path

from metal360.formats.errors import FormatError
from metal360.formats.stfs import StfsPackage, read_stfs_header
from metal360.formats.xdvdfs import Xdvdfs
from metal360.formats.xex import HEADER_READ, MAX_HEADER, parse_xex_header, read_header
from tests.fixtures.formats import synth


class XexTests(unittest.TestCase):
    def test_title_id_media_id_versions(self):
        i = parse_xex_header(synth.make_xex(0x4D5309C9, 0x2DC7007B, 7, 3))
        self.assertEqual((i.title_id, i.media_id, i.version, i.base_version), ("4D5309C9", "2DC7007B", 7, 3))

    def test_xex1_accepted_and_no_extra_headers(self):
        self.assertEqual(parse_xex_header(synth.make_xex(0x454107D9, magic=b"XEX1", extra_keys=False)).title_id, "454107D9")

    def test_bad_magic_truncated_and_missing_exec_info(self):
        with self.assertRaises(FormatError):
            parse_xex_header(b"MZ" + b"\0" * 100)
        with self.assertRaises(FormatError):
            parse_xex_header(synth.make_xex()[:30])
        raw = bytearray(synth.make_xex(extra_keys=False))
        raw[24:28] = b"\x00\x00\x00\x01"  # the only key is no longer execution info
        with self.assertRaises(FormatError):
            parse_xex_header(bytes(raw))

    def test_large_header_read_whole(self):
        # execution info at 0x4530, past the old fixed 0x4000 read
        raw = synth.make_xex(0x584111F7, exec_at=0x4530)
        with self.assertRaises(FormatError):
            parse_xex_header(raw[:HEADER_READ])
        calls = []
        def read(n):
            calls.append(n)
            return raw[:n]
        self.assertEqual(parse_xex_header(read_header(read)).title_id, "584111F7")
        self.assertEqual(calls, [24, 0x4630])
        huge = bytearray(raw)
        huge[8:12] = b"\xff\xff\xff\xff"  # implausible size is capped
        raw = bytes(huge)
        read_header(read)
        self.assertEqual(calls[-1], MAX_HEADER)

    def test_implausible_count_refused(self):
        raw = bytearray(synth.make_xex())
        raw[20:24] = b"\xff\xff\xff\xff"
        with self.assertRaises(FormatError):
            parse_xex_header(bytes(raw))


class XdvdfsTests(unittest.TestCase):
    FILES = {"default.xex": synth.make_xex(), "Media/a.bin": b"A" * 5000, "Media/deep/b.txt": b"hello",
             "zeta.dat": b"z" * 10, "empty.txt": b"", "Alpha.txt": b"x" * 2048}

    def _open(self, offset=0):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = Path(d.name) / "g.iso"
        p.write_bytes(synth.make_xiso(self.FILES, offset))
        return Xdvdfs(p)

    def test_walk_lists_everything(self):
        with self._open() as disc:
            got = {e.path: e for e in disc.walk()}
        self.assertEqual({k for k, e in got.items() if not e.is_dir}, set(self.FILES))
        self.assertEqual({k for k, e in got.items() if e.is_dir}, {"Media", "Media/deep"})

    def test_find_is_case_insensitive_and_reads_content(self):
        with self._open() as disc:
            e = disc.find("MEDIA/deep/B.TXT")
            self.assertEqual(disc.read_file(e), b"hello")
            self.assertIsNone(disc.find("media/nope"))
            self.assertIsNone(disc.find("zeta.dat/x"))
            self.assertEqual(disc.read_file(disc.find("Media/a.bin"), 10), b"A" * 10)

    def test_known_partition_offsets(self):
        for off in (0xFD90000, 0x2080000):
            with self._open(off) as disc:
                self.assertEqual(disc.read_file(disc.find("zeta.dat")), b"z" * 10, hex(off))

    def test_copy_and_hash(self):
        import hashlib
        with self._open() as disc, tempfile.TemporaryDirectory() as out:
            e = disc.find("Media/a.bin")
            disc.copy_file(e, Path(out) / "a")
            self.assertEqual((Path(out) / "a").read_bytes(), b"A" * 5000)
            self.assertEqual(disc.hash_file(e), hashlib.sha256(b"A" * 5000).hexdigest())

    def test_not_an_image_and_truncated(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "x.iso"
            p.write_bytes(b"\x00" * 100000)
            with self.assertRaises(FormatError):
                Xdvdfs(p)
            img = synth.make_xiso(self.FILES)
            p.write_bytes(img[:len(img) - 3000])
            with Xdvdfs(p) as disc:
                with self.assertRaises(FormatError):
                    list(disc.walk()) and [disc.read_file(e) for e in disc.walk() if not e.is_dir]

    def test_directory_cycle_refused(self):
        img = bytearray(synth.make_xiso({"a": b"1", "b": b"2", "c": b"3"}))
        # point the root entry's right child at itself
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = Path(d.name) / "c.iso"
        p.write_bytes(bytes(img))
        with Xdvdfs(p) as disc:
            root = disc._root_sector * synth.SECTOR
        img[root + 2:root + 4] = (1).to_bytes(2, "little")
        img[root + 4 * 1:root + 4 * 1 + 14] = img[root:root + 14]
        p.write_bytes(bytes(img))
        with Xdvdfs(p) as disc:
            with self.assertRaises(FormatError):
                list(disc.walk())


class StfsTests(unittest.TestCase):
    FILES = {"a.ff": os.urandom(9000), "sub/b.bin": b"B" * 4096, "sub/deep/c.txt": b"hello", "d.dat": os.urandom(12000)}

    def _pkg(self, **kw):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = Path(d.name) / "pkg"
        p.write_bytes(synth.make_stfs(kw.pop("files", self.FILES), **kw))
        return p

    def test_header_fields(self):
        h = read_stfs_header(synth.make_stfs({"a": b"1"}, title_id=0x4D5309C9, content_type=0xB0000, version=9,
                                              base=4, magic=b"CON ", name="Map Pack")[:0x2000])
        self.assertEqual((h.magic, h.title_id, h.content_type, h.version, h.base_version),
                         ("CON ", "4D5309C9", 0xB0000, 9, 4))
        self.assertEqual((h.display_name, h.title_name, h.media_id), ("Map Pack", "Test Title", "CAFEF00D"))
        self.assertEqual(h.licences, ((0xFFFFFFFFFFFFFFFF, 1, 0),))

    def test_bad_magic(self):
        with self.assertRaises(FormatError):
            read_stfs_header(b"\x00" * 0x2000)

    def _roundtrip(self, **kw):
        p = self._pkg(**kw)
        with StfsPackage(p) as pkg, tempfile.TemporaryDirectory() as out:
            pkg.extract(Path(out))
            for name, data in kw.get("files", self.FILES).items():
                self.assertEqual((Path(out) / name).read_bytes(), data, name)

    def test_extract_consecutive_read_only(self):
        self._roundtrip(read_only=True)

    def test_extract_consecutive_read_write(self):
        self._roundtrip(read_only=False)

    def test_extract_chained_both_layouts(self):
        self._roundtrip(read_only=True, chained=True)
        self._roundtrip(read_only=False, chained=True)

    def test_crosses_hash_table_boundary(self):
        big = {"big.bin": os.urandom(0x1000 * 400 + 17), "small.txt": b"tail"}
        for ro in (True, False):
            for chained in (False, True):
                self._roundtrip(files=big, read_only=ro, chained=chained)

    def test_file_listing(self):
        with StfsPackage(self._pkg()) as pkg:
            self.assertEqual({f.path for f in pkg.files()}, set(self.FILES))
            self.assertEqual({e.path for e in pkg.entries() if e.is_dir}, {"sub", "sub/deep"})

    def test_truncated_package_refused(self):
        p = self._pkg()
        p.write_bytes(p.read_bytes()[:0xA000 + 0x1000 * 3 + 100])
        with StfsPackage(p) as pkg, tempfile.TemporaryDirectory() as out:
            with self.assertRaises(FormatError):
                pkg.extract(Path(out))

    def test_broken_chain_refused(self):
        raw = bytearray(synth.make_stfs({"x.bin": b"q" * 9000}, chained=True))
        # corrupt every "next block" so no chain ends properly
        table = 0xA000
        for i in range(0xAA):
            raw[table + i * 0x18 + 21: table + i * 0x18 + 24] = (i + 1).to_bytes(3, "big")
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        p = Path(d.name) / "p"
        p.write_bytes(bytes(raw))
        with StfsPackage(p) as pkg, tempfile.TemporaryDirectory() as out:
            with self.assertRaises(FormatError):
                pkg.extract(Path(out))


if __name__ == "__main__":
    unittest.main()
