#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Generate clean-room App Store Connect screenshots for Metal360 (iPhone 6.9" and iPad 13").

Renders real Metal360 SwiftUI views from `Metal360BladesUI` inside an iOS Simulator XCTest host
using 100% clean-room homebrew fixtures (zero commercial game names, artwork, trademarks, or
real title IDs), frames them into Apple App Store Connect marketing slides, strips any alpha
channel to strict 24-bit RGB PNG (color type 2), and verifies exact pixel dimensions.

Usage:
    python3 tools/ios/render_appstore_screenshots.py --output /path/to/output
    python3 tools/ios/render_appstore_screenshots.py --output /path/to/output --devices iphone-6.9,ipad-13
    python3 tools/ios/render_appstore_screenshots.py --output /path/to/output --verify-only
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from dataclasses import asdict, dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
LAUNCHER_DIR = REPO_ROOT / "apps" / "launcher"
PNG_SIG = b"\x89PNG\r\n\x1a\n"

DEVICE_SPECS: dict[str, tuple[int, int]] = {
    "iphone-6.9": (1320, 2868),
    "ipad-13": (2064, 2752),
}

SLIDE_FILES: tuple[str, ...] = (
    "01-library-import.png",
    "02-game-settings.png",
    "03-touch-controls.png",
    "04-quick-resume-saves.png",
    "05-tv-controllers.png",
)


@dataclass(frozen=True)
class PNGInfo:
    width: int
    height: int
    bit_depth: int
    color_type: int
    file_bytes: int


def parse_png_chunks(data: bytes) -> list[tuple[bytes, bytes]]:
    """Parse raw PNG bytes into a list of (chunk_type, chunk_data) tuples."""
    if not data.startswith(PNG_SIG):
        raise ValueError("Not a valid PNG signature")
    chunks: list[tuple[bytes, bytes]] = []
    offset = len(PNG_SIG)
    while offset < len(data):
        if offset + 8 > len(data):
            raise ValueError("Truncated PNG chunk header")
        length, ctype = struct.unpack(">I4s", data[offset : offset + 8])
        offset += 8
        cdata = data[offset : offset + length]
        if len(cdata) != length or offset + length + 4 > len(data):
            raise ValueError(f"Truncated PNG chunk {ctype!r}")
        offset += length + 4  # skip CRC
        chunks.append((ctype, cdata))
        if ctype == b"IEND":
            break
    return chunks


def read_png_info(path: Path) -> PNGInfo:
    """Inspect PNG IHDR metadata without external image libraries."""
    data = path.read_bytes()
    chunks = parse_png_chunks(data)
    for ctype, cdata in chunks:
        if ctype == b"IHDR":
            width, height, bit_depth, color_type, _comp, _filt, _interlace = struct.unpack(">IIBBBBB", cdata)
            return PNGInfo(
                width=width,
                height=height,
                bit_depth=bit_depth,
                color_type=color_type,
                file_bytes=len(data),
            )
    raise ValueError(f"{path}: missing IHDR chunk")


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _unfilter_scanlines(raw: bytes, width: int, height: int, bpp: int) -> list[bytearray]:
    stride = width * bpp
    expected = height * (stride + 1)
    if len(raw) < expected:
        raise ValueError(f"Decompressed PNG stream too short: {len(raw)} < {expected}")
    rows: list[bytearray] = []
    prev = bytearray(stride)
    pos = 0
    for _ in range(height):
        ftype = raw[pos]
        pos += 1
        cur = bytearray(raw[pos : pos + stride])
        pos += stride
        if ftype == 0:
            pass
        elif ftype == 1:  # Sub
            for i in range(bpp, stride):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif ftype == 2:  # Up
            for i in range(stride):
                cur[i] = (cur[i] + prev[i]) & 0xFF
        elif ftype == 3:  # Average
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:  # Paeth
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + _paeth(left, up, up_left)) & 0xFF
        else:
            raise ValueError(f"Unsupported PNG filter type {ftype}")
        rows.append(cur)
        prev = cur
    return rows


def _png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)


def encode_rgb_png(width: int, height: int, rgb_rows: list[bytes | bytearray]) -> bytes:
    """Encode 8-bit Truecolor RGB rows (no alpha, color type 2) to PNG bytes."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = bytearray()
    for row in rgb_rows:
        raw.append(0)  # Filter None
        raw.extend(row)
    idat = zlib.compress(bytes(raw), level=6)
    return PNG_SIG + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", idat) + _png_chunk(b"IEND", b"")


def ensure_opaque_rgb_png(path: Path) -> PNGInfo:
    """Normalize a PNG in-place to strict 8-bit RGB (color type 2, no alpha) if needed."""
    data = path.read_bytes()
    chunks = parse_png_chunks(data)
    ihdr_data = next((cdata for ctype, cdata in chunks if ctype == b"IHDR"), None)
    if ihdr_data is None:
        raise ValueError(f"{path}: missing IHDR chunk")

    width, height, bit_depth, color_type, _comp, _filt, interlace = struct.unpack(">IIBBBBB", ihdr_data)
    if bit_depth != 8 or interlace != 0:
        raise ValueError(f"{path}: expected 8-bit non-interlaced PNG, got bit_depth={bit_depth} interlace={interlace}")

    if color_type == 2:
        return PNGInfo(width=width, height=height, bit_depth=bit_depth, color_type=color_type, file_bytes=len(data))

    if color_type != 6:
        raise ValueError(f"{path}: unsupported color_type={color_type} (expected 2 RGB or 6 RGBA)")

    idat_bytes = b"".join(cdata for ctype, cdata in chunks if ctype == b"IDAT")
    raw = zlib.decompress(idat_bytes)
    rgba_rows = _unfilter_scanlines(raw, width, height, bpp=4)
    rgb_rows: list[bytearray] = []
    for row in rgba_rows:
        rgb = bytearray(width * 3)
        rgb[0::3] = row[0::4]
        rgb[1::3] = row[1::4]
        rgb[2::3] = row[2::4]
        rgb_rows.append(rgb)

    out_bytes = encode_rgb_png(width, height, rgb_rows)
    path.write_bytes(out_bytes)
    return PNGInfo(width=width, height=height, bit_depth=8, color_type=2, file_bytes=len(out_bytes))


def verify_png_non_uniform(path: Path) -> int:
    """Return the count of distinct sampled RGB colors to ensure the image is not blank or flat."""
    data = path.read_bytes()
    chunks = parse_png_chunks(data)
    ihdr = next(cdata for ctype, cdata in chunks if ctype == b"IHDR")
    width, height, _bit_depth, color_type, _c, _f, _i = struct.unpack(">IIBBBBB", ihdr)
    bpp = 3 if color_type == 2 else 4
    idat = b"".join(cdata for ctype, cdata in chunks if ctype == b"IDAT")
    raw = zlib.decompress(idat)
    rows = _unfilter_scanlines(raw, width, height, bpp=bpp)

    samples: set[tuple[int, int, int]] = set()
    step_y = max(1, height // 40)
    step_x = max(1, width // 40)
    for y in range(0, height, step_y):
        row = rows[y]
        for x in range(0, width, step_x):
            off = x * bpp
            samples.add((row[off], row[off + 1], row[off + 2]))
    return len(samples)


def pick_ios_simulator_udid(explicit_udid: str | None = None) -> tuple[str, str]:
    """Select an available iOS Simulator UDID via `xcrun simctl list devices available -j`."""
    raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
    payload = json.loads(raw)
    devices: list[dict] = []
    for runtime, entries in payload.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        for entry in entries:
            if entry.get("isAvailable", True):
                devices.append(entry)

    if explicit_udid:
        for d in devices:
            if d.get("udid") == explicit_udid:
                return d["udid"], d.get("name", explicit_udid)
        raise RuntimeError(f"Requested simulator UDID not found or unavailable: {explicit_udid}")

    if not devices:
        raise RuntimeError("No available iOS Simulators found via `xcrun simctl list devices available`.")

    # Prefer a Pro Max iPhone, then any iPhone, then any iPad (the renderer overrides size/traits per target).
    def score(dev: dict) -> tuple[int, int, int]:
        name = dev.get("name", "")
        is_iphone = 1 if "iPhone" in name else 0
        is_pro_max = 1 if "Pro Max" in name else 0
        is_booted = 1 if dev.get("state") == "Booted" else 0
        return (is_iphone, is_pro_max, is_booted)

    chosen = sorted(devices, key=score, reverse=True)[0]
    return chosen["udid"], chosen.get("name", chosen["udid"])


def run_swiftui_renderer(
    output_dir: Path,
    devices: list[str],
    simulator_udid: str,
    keep_derived_data: bool = False,
) -> None:
    """Invoke the iOS Simulator XCTest snapshot renderer and clean up temporary DerivedData."""
    derived_data = Path(tempfile.mkdtemp(prefix="metal360-screenshots-dd-"))
    env = os.environ.copy()
    env["TEST_RUNNER_METAL360_SCREENSHOT_OUT"] = str(output_dir.resolve())
    env["TEST_RUNNER_METAL360_SCREENSHOT_DEVICES"] = ",".join(devices)

    cmd = [
        "xcodebuild",
        "test",
        "-scheme",
        "Metal360Launcher-Package",
        "-destination",
        f"platform=iOS Simulator,id={simulator_udid}",
        "-derivedDataPath",
        str(derived_data),
        "-only-testing:Metal360LauncherCoreTests/AppStoreScreenshotRendererTests",
    ]
    try:
        proc = subprocess.run(cmd, cwd=str(LAUNCHER_DIR), env=env, capture_output=True, text=True)
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout[-4000:] + "\n")
            sys.stderr.write(proc.stderr[-4000:] + "\n")
            raise RuntimeError(f"xcodebuild screenshot renderer failed (exit {proc.returncode})")
    finally:
        if not keep_derived_data:
            shutil.rmtree(derived_data, ignore_errors=True)


def verify_and_normalize_output(output_dir: Path, devices: list[str]) -> list[dict]:
    """Normalize every PNG to 24-bit RGB (no alpha) and validate exact Apple Connect specs."""
    records: list[dict] = []
    for device in devices:
        expected_w, expected_h = DEVICE_SPECS[device]
        device_dir = output_dir / device
        for filename in SLIDE_FILES:
            png_path = device_dir / filename
            if not png_path.is_file():
                raise FileNotFoundError(f"Missing expected screenshot: {png_path}")
            info = ensure_opaque_rgb_png(png_path)
            if (info.width, info.height) != (expected_w, expected_h):
                raise ValueError(
                    f"{png_path}: expected {expected_w}x{expected_h}, got {info.width}x{info.height}"
                )
            if info.color_type != 2 or info.bit_depth != 8:
                raise ValueError(
                    f"{png_path}: expected 8-bit RGB (color_type=2), got bit_depth={info.bit_depth} color_type={info.color_type}"
                )
            distinct_colors = verify_png_non_uniform(png_path)
            if distinct_colors < 32:
                raise ValueError(f"{png_path}: suspiciously flat image ({distinct_colors} sampled colors)")
            records.append(
                {
                    "device": device,
                    "file": filename,
                    "path": str(png_path.resolve()),
                    **asdict(info),
                    "sampled_distinct_colors": distinct_colors,
                }
            )
    return records


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Render clean-room App Store Connect screenshots for Metal360.")
    parser.add_argument(
        "--output",
        type=Path,
        required=True,
        help="Destination directory for rendered screenshots (subfolders iphone-6.9/ and ipad-13/).",
    )
    parser.add_argument(
        "--devices",
        default="iphone-6.9,ipad-13",
        help="Comma-separated device specs to render (default: iphone-6.9,ipad-13).",
    )
    parser.add_argument(
        "--simulator-udid",
        default=None,
        help="Optional explicit iOS Simulator UDID (defaults to an available iOS simulator).",
    )
    parser.add_argument(
        "--keep-derived-data",
        action="store_true",
        help="Keep temporary xcodebuild DerivedData directory for debugging.",
    )
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="Skip rendering and only normalize/verify existing PNGs in --output.",
    )
    args = parser.parse_args(argv)

    devices = [d.strip() for d in args.devices.split(",") if d.strip()]
    unknown = [d for d in devices if d not in DEVICE_SPECS]
    if unknown:
        parser.error(f"Unknown device spec(s): {', '.join(unknown)}. Valid: {', '.join(DEVICE_SPECS)}")

    args.output.mkdir(parents=True, exist_ok=True)

    if not args.verify_only:
        udid, sim_name = pick_ios_simulator_udid(args.simulator_udid)
        print(f"Rendering {len(SLIDE_FILES)} clean-room screenshots x {len(devices)} device set(s) on {sim_name} ({udid})...")
        run_swiftui_renderer(
            output_dir=args.output,
            devices=devices,
            simulator_udid=udid,
            keep_derived_data=args.keep_derived_data,
        )

    records = verify_and_normalize_output(args.output, devices)
    manifest_path = args.output / "manifest.json"
    manifest_path.write_text(json.dumps({"screenshots": records}, indent=2) + "\n", encoding="utf-8")

    for rec in records:
        print(
            f"OK  {rec['device']:10s}  {rec['file']:28s}  "
            f"{rec['width']}x{rec['height']}  RGB(type={rec['color_type']})  "
            f"{rec['file_bytes'] // 1024:4d} KB"
        )
    print(f"\nGenerated and verified {len(records)} clean-room RGB PNG screenshots -> {args.output.resolve()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
