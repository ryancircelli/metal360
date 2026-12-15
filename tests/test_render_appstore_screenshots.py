#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Unit tests for the clean-room App Store screenshot generator & PNG RGB verifier."""

from __future__ import annotations

import importlib.util
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT_PATH = REPO_ROOT / "tools" / "ios" / "render_appstore_screenshots.py"

spec = importlib.util.spec_from_file_location("render_appstore_screenshots", SCRIPT_PATH)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = mod  # @dataclass looks the module up here on Python < 3.15
spec.loader.exec_module(mod)


def _make_rgba_png(width: int, height: int) -> bytes:
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            raw.extend(((x * 17) & 0xFF, (y * 23) & 0xFF, ((x + y) * 11) & 0xFF, 255))
    idat = zlib.compress(bytes(raw), level=6)
    return mod.PNG_SIG + mod._png_chunk(b"IHDR", ihdr) + mod._png_chunk(b"IDAT", idat) + mod._png_chunk(b"IEND", b"")


class RenderAppStoreScreenshotsTests(unittest.TestCase):
    def test_apple_connect_dimensions(self) -> None:
        self.assertEqual(mod.DEVICE_SPECS["iphone-6.9"], (1320, 2868))
        self.assertEqual(mod.DEVICE_SPECS["ipad-13"], (2064, 2752))
        self.assertEqual(len(mod.SLIDE_FILES), 5)

    def test_rgba_png_is_normalized_to_opaque_rgb_color_type_2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "sample.png"
            p.write_bytes(_make_rgba_png(16, 12))
            before = mod.read_png_info(p)
            self.assertEqual((before.width, before.height, before.color_type), (16, 12, 6))

            after = mod.ensure_opaque_rgb_png(p)
            self.assertEqual((after.width, after.height, after.bit_depth, after.color_type), (16, 12, 8, 2))
            reread = mod.read_png_info(p)
            self.assertEqual(reread.color_type, 2)
            self.assertGreater(mod.verify_png_non_uniform(p), 32)


if __name__ == "__main__":
    unittest.main()
