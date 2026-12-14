# SPDX-License-Identifier: MIT
"""Unit tests for bundle.py icon validation and center-cropping."""
from __future__ import annotations

import errno
import shutil
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest import mock

from metal360 import bundle
from metal360.errors import Exit, Metal360Error


def make_png(width: int, height: int, color=None) -> bytes:
    """Build a minimal valid RGB PNG without external imaging libraries."""
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    if color is None:
        rows = b"".join(b"\0" + b"\x80" * (width * 3) for _ in range(height))
    else:
        rows = b"".join(
            b"\0" + b"".join(bytes(color(x, y)) for x in range(width))
            for y in range(height)
        )
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def sample_bmp_rgb(png_path: Path, points: tuple[tuple[int, int], ...]) -> list[tuple[int, int, int]]:
    """Convert PNG to BMP with sips and sample (R, G, B) pixels."""
    bmp = png_path.with_suffix(".bmp")
    subprocess.run(["sips", "-s", "format", "bmp", str(png_path), "--out", str(bmp)], check=True, capture_output=True)
    data = bmp.read_bytes()
    off = struct.unpack_from("<I", data, 10)[0]
    w, h = struct.unpack_from("<ii", data, 18)
    bpp = struct.unpack_from("<H", data, 28)[0]
    ch = bpp // 8
    stride = ((w * ch + 3) // 4) * 4
    out = []
    for x, y in points:
        row = (h - 1 - y) if h > 0 else y
        i = off + row * stride + x * ch
        out.append((data[i + 2], data[i + 1], data[i]))
    return out


@unittest.skipUnless(shutil.which("sips") and shutil.which("iconutil"), "needs macOS sips and iconutil")
class BundleIconTests(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.tmp = Path(self._td.name)
        self.out = self.tmp / "AppIcon.icns"

    def test_empty_icon_fails_fast(self):
        empty = self.tmp / "empty.png"
        empty.write_bytes(b"")
        with self.assertRaises(Metal360Error) as ctx:
            bundle.make_icns(empty, self.out)
        self.assertEqual(ctx.exception.code, Exit.INSTALL)
        self.assertIn(str(empty), str(ctx.exception))
        self.assertIn("sips: cannot convert the icon", str(ctx.exception))
        self.assertFalse(self.out.exists())
        self.assertEqual([p.name for p in self.tmp.iterdir()], [empty.name])

    def test_corrupt_icon_fails_fast(self):
        bad = self.tmp / "corrupt.png"
        bad.write_text("not an image")
        with self.assertRaises(Metal360Error) as ctx:
            bundle.make_icns(bad, self.out)
        self.assertEqual(ctx.exception.code, Exit.INSTALL)
        self.assertIn(str(bad), str(ctx.exception))
        self.assertFalse(self.out.exists())
        self.assertEqual([p.name for p in self.tmp.iterdir()], [bad.name])

    def test_missing_sips_tool_reports_error(self):
        bad = self.tmp / "icon.png"
        bad.write_bytes(make_png(64, 64))
        with mock.patch.object(
            bundle.subprocess,
            "run",
            side_effect=FileNotFoundError(errno.ENOENT, "No such file or directory", "sips"),
        ):
            with self.assertRaises(Metal360Error) as ctx:
                bundle.make_icns(bad, self.out)
        self.assertEqual(ctx.exception.code, Exit.INSTALL)
        self.assertIn("sips", str(ctx.exception))
        self.assertFalse(self.out.exists())

    def test_empty_sips_output_rejected(self):
        src = self.tmp / "icon.png"
        src.write_bytes(make_png(64, 64))

        def write_empty(cmd, **_kw):
            Path(cmd[cmd.index("--out") + 1]).write_bytes(b"")
            return subprocess.CompletedProcess(cmd, 0, stdout="Warning: empty output\n", stderr="  \n")

        with mock.patch.object(bundle.subprocess, "run", side_effect=write_empty):
            with self.assertRaises(Metal360Error) as ctx:
                bundle.make_icns(src, self.out)
        self.assertIn("Warning: empty output", str(ctx.exception))
        self.assertFalse(self.out.exists())

    def test_square_icon_produces_icns(self):
        src = self.tmp / "square.png"
        src.write_bytes(make_png(128, 128))
        bundle.make_icns(src, self.out)
        self.assertTrue(self.out.is_file())
        self.assertEqual(self.out.read_bytes()[:4], b"icns")

    def test_non_square_icon_is_center_cropped(self):
        # Portrait 80x120 and landscape 120x80: center 80x80 is pure green, outer bars are red.
        # After center-cropping and scaling, all sampled points in the extracted icon must be green.
        cases = (
            ("portrait", 80, 120, lambda x, y: (0, 255, 0) if 20 <= y < 100 else (255, 0, 0)),
            ("landscape", 120, 80, lambda x, y: (0, 255, 0) if 20 <= x < 100 else (255, 0, 0)),
        )
        points = ((8, 8), (64, 64), (119, 119), (8, 119), (119, 8))
        for label, w, h, color in cases:
            with self.subTest(label=label):
                src = self.tmp / f"{label}.png"
                icns = self.tmp / f"{label}.icns"
                src.write_bytes(make_png(w, h, color))
                bundle.make_icns(src, icns)
                self.assertEqual(icns.read_bytes()[:4], b"icns")
                extracted = self.tmp / f"{label}.iconset"
                subprocess.run(["iconutil", "-c", "iconset", str(icns), "-o", str(extracted)], check=True, capture_output=True)
                img128 = extracted / "icon_128x128.png"
                self.assertTrue(img128.is_file())
                pixels = sample_bmp_rgb(img128, points)
                self.assertEqual(pixels, [(0, 255, 0)] * len(points))


if __name__ == "__main__":
    unittest.main()
