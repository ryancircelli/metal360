# SPDX-License-Identifier: 0BSD
"""Unit tests for the clean-room homebrew demo generator ``Metal360-Demo.m360``."""

from __future__ import annotations

import importlib.util
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

from metal360.formats.xex import parse_xex_header
from metal360.m360 import inspect_m360, verify_m360

REPO_ROOT = Path(__file__).resolve().parents[1]
GENERATOR_PATH = REPO_ROOT / "tools" / "ios" / "build_cleanroom_demo_m360.py"


def _load_generator():
    spec = importlib.util.spec_from_file_location("build_cleanroom_demo_m360", GENERATOR_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


class CleanRoomDemoM360Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.demo_module = _load_generator()

    def test_cleanroom_demo_deterministic_and_under_budget(self) -> None:
        raw_a = self.demo_module.build_cleanroom_demo_m360_bytes()
        raw_b = self.demo_module.build_cleanroom_demo_m360_bytes()
        self.assertEqual(raw_a, raw_b)
        self.assertLess(len(raw_a), 200 * 1024, f"demo archive too large: {len(raw_a)} bytes")

        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "Metal360-Demo.m360"
            rc = self.demo_module.main(["-o", str(out_path)])
            self.assertEqual(rc, 0)
            self.assertEqual(out_path.read_bytes(), raw_a)

    def test_cleanroom_demo_m360_structure_and_uncompressed_xex(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = self.demo_module.write_cleanroom_demo_m360(Path(tmp) / "Metal360-Demo.m360")
            info = verify_m360(out_path)
            inspected = inspect_m360(out_path)
            self.assertEqual(info.header.version, 2)
            self.assertEqual(info.header.payload_align, 4096)
            self.assertEqual(info.toc.title_id, "4D333630")
            self.assertEqual(info.toc.display_name, "Metal360 Demo")
            self.assertEqual(info.toc.game_id, "metal360-demo")
            self.assertEqual(info.toc.disc_count, 1)
            self.assertEqual(info.toc.dlc_count, 0)
            self.assertEqual(inspected.toc.mounts, ["game", "meta"])

            by_key = {(e.mount, e.path): e for e in info.toc.entries}
            self.assertEqual(
                set(by_key.keys()),
                {
                    ("game", "default.xex"),
                    ("meta", "cover.png"),
                    ("meta", "title.json"),
                },
            )

            self.assertTrue(all(e.crc32 is not None for e in info.toc.entries))

            # default.xex MUST be stored uncompressed ("none")
            xex_entry = by_key[("game", "default.xex")]
            self.assertEqual(xex_entry.compression, "none")
            self.assertEqual(xex_entry.stored, xex_entry.size)
            self.assertEqual(xex_entry.offset % 4096, 0)

            raw = out_path.read_bytes()

            # Validate XEX2 header and unencrypted PowerPC big-endian PE payload
            xex_bytes = raw[xex_entry.offset : xex_entry.offset + xex_entry.size]
            self.assertEqual(xex_bytes[:4], b"XE" + b"X2")
            xex_info = parse_xex_header(xex_bytes)
            self.assertEqual(xex_info.title_id, "4D333630")
            self.assertEqual(xex_info.disc_number, 1)
            self.assertEqual(xex_info.disc_count, 1)

            pe_data_offset = struct.unpack_from(">I", xex_bytes, 0x08)[0]
            self.assertLess(pe_data_offset, len(xex_bytes))
            pe_bytes = xex_bytes[pe_data_offset:]
            self.assertEqual(pe_bytes[:2], b"MZ")
            lfanew = struct.unpack_from("<I", pe_bytes, 0x3C)[0]
            self.assertEqual(pe_bytes[lfanew : lfanew + 4], b"PE\x00\x00")
            machine = struct.unpack_from("<H", pe_bytes, lfanew + 4)[0]
            self.assertEqual(machine, 0x01F2)  # IMAGE_FILE_MACHINE_POWERPCBE
            subsystem = struct.unpack_from("<H", pe_bytes, lfanew + 24 + 0x44)[0]
            self.assertEqual(subsystem, 14)

            # Validate meta/title.json
            title_entry = by_key[("meta", "title.json")]
            title_meta = json.loads(
                raw[title_entry.offset : title_entry.offset + title_entry.size].decode("utf-8")
            )
            self.assertEqual(title_meta["title_id"], "4D333630")
            self.assertEqual(title_meta["display_name"], "Metal360 Demo")
            self.assertEqual(title_meta["license"], "0BSD")

            # Validate meta/cover.png
            cover_entry = by_key[("meta", "cover.png")]
            cover_bytes = raw[cover_entry.offset : cover_entry.offset + cover_entry.size]
            self.assertTrue(cover_bytes.startswith(b"\x89PNG\r\n\x1a\n"))
            self.assertEqual(cover_bytes[12:16], b"IHDR")
            self.assertIn(b"IEND", cover_bytes[-16:])

    def test_cleanroom_demo_zero_commercial_trademarks(self) -> None:
        archive_bytes = self.demo_module.build_cleanroom_demo_m360_bytes()
        lower_bytes = archive_bytes.lower()
        forbidden = (
            b"microsoft",
            b"activision",
            b"treyarch",
            b"bungie",
            b"rockstar",
            b"bethesda",
            b"electronic arts",
            b"ubisoft",
            b"capcom",
            b"call of duty",
            b"halo",
            b"forza",
            b"grand theft",
            b"gears of war",
            b"fable",
            b"skyrim",
            b"need for speed",
            b"red dead",
        )
        for term in forbidden:
            self.assertNotIn(term, lower_bytes, f"forbidden commercial trademark found: {term!r}")


if __name__ == "__main__":
    unittest.main()
