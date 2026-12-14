#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Generate a clean-room procedural 1024x1024 Metal360 Blades AppIcon.png.

Zero external dependencies: pure Python + zlib PNG encoder with smooth analytic
anti-aliasing. Dark-slate radial backdrop with four layered emerald/teal/amber/indigo
geometric blade panels and a crisp emerald core accent.
"""

from __future__ import annotations

import math
import pathlib
import struct
import sys
import zlib


def clamp(v: float, lo: float = 0.0, hi: float = 1.0) -> float:
    return lo if v < lo else (hi if v > hi else v)


def smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = clamp((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def sd_rounded_box(px: float, py: float, bx: float, by: float, r: float) -> float:
    qx = abs(px) - bx + r
    qy = abs(py) - by + r
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - r


def mix_rgb(
    bg: tuple[float, float, float],
    fg: tuple[float, float, float],
    alpha: float,
) -> tuple[float, float, float]:
    a = clamp(alpha)
    inv = 1.0 - a
    return (bg[0] * inv + fg[0] * a, bg[1] * inv + fg[1] * a, bg[2] * inv + fg[2] * a)


def render_icon(size: int = 1024) -> bytes:
    # Blade specifications: (cx, cy, half_w, half_h, radius, tilt_deg, top_rgb, bot_rgb, border_rgb)
    blades = [
        # Outer left (indigo/slate)
        (-0.34, 0.03, 0.11, 0.44, 0.055, -8.0, (0.20, 0.25, 0.46), (0.10, 0.13, 0.24), (0.48, 0.56, 0.92)),
        # Mid left (cobalt/sky)
        (-0.14, -0.01, 0.12, 0.50, 0.060, -3.5, (0.14, 0.34, 0.52), (0.08, 0.18, 0.30), (0.34, 0.72, 0.98)),
        # Hero emerald blade (right-center)
        (0.08, -0.03, 0.15, 0.55, 0.068, 2.5, (0.16, 0.78, 0.46), (0.06, 0.36, 0.22), (0.48, 0.98, 0.70)),
        # Outer right (amber/gold accent)
        (0.32, 0.04, 0.105, 0.42, 0.052, 8.5, (0.64, 0.42, 0.14), (0.30, 0.18, 0.07), (0.98, 0.76, 0.34)),
    ]

    # Precompute trig for blade tilts
    blade_data = []
    for cx, cy, hw, hh, rad, deg, c_top, c_bot, c_edge in blades:
        th = math.radians(deg)
        blade_data.append((cx, cy, hw, hh, rad, math.cos(th), math.sin(th), c_top, c_bot, c_edge))

    inv_size = 2.0 / size
    aa = 2.2 / size
    rows = bytearray()

    for y in range(size):
        ny = (y + 0.5) * inv_size - 1.0  # -1..1
        rows.append(0)  # PNG filter type 0 (None)
        row = bytearray(size * 3)
        idx = 0

        for x in range(size):
            nx = (x + 0.5) * inv_size - 1.0  # -1..1

            # Sleek dark-slate radial gradient background
            dist = math.hypot(nx * 0.95, (ny + 0.15) * 0.95)
            bg_t = clamp(1.0 - dist * 0.72)
            r = 0.045 + 0.065 * bg_t
            g = 0.062 + 0.095 * bg_t
            b = 0.092 + 0.125 * bg_t

            # Subtle emerald ambient glow behind hero blade
            glow = math.exp(-((nx - 0.08) ** 2 + (ny + 0.02) ** 2) * 3.8)
            r += 0.04 * glow
            g += 0.20 * glow
            b += 0.12 * glow

            # Subtle concentric precision ring
            ring_d = abs(math.hypot(nx, ny) - 0.74)
            ring_a = (1.0 - smoothstep(0.002, 0.012, ring_d)) * 0.14
            if ring_a > 0.001:
                r, g, b = mix_rgb((r, g, b), (0.35, 0.88, 0.62), ring_a)

            # Layered geometric blades
            for cx, cy, hw, hh, rad, ct, st, c_top, c_bot, c_edge in blade_data:
                dx = nx - cx
                dy = ny - cy
                lx = dx * ct + dy * st
                ly = -dx * st + dy * ct
                d = sd_rounded_box(lx, ly, hw, hh, rad)

                if d < 0.06:
                    # Soft drop shadow
                    if d > 0.0:
                        sh = (1.0 - smoothstep(0.0, 0.055, d)) * 0.32
                        r *= 1.0 - sh
                        g *= 1.0 - sh
                        b *= 1.0 - sh

                    fill_a = 1.0 - smoothstep(-aa, aa, d)
                    if fill_a > 0.001:
                        vt = clamp((ly + hh) / (2.0 * hh))
                        fr = c_top[0] * (1.0 - vt) + c_bot[0] * vt
                        fg = c_top[1] * (1.0 - vt) + c_bot[1] * vt
                        fb = c_top[2] * (1.0 - vt) + c_bot[2] * vt

                        # Top specular sheen
                        sheen = clamp(1.0 - vt * 2.2) * 0.14
                        fr += sheen
                        fg += sheen
                        fb += sheen

                        # Crisp inner bevel highlight
                        edge_a = (1.0 - smoothstep(0.0, 0.018, abs(d + 0.008))) * 0.68
                        fr, fg, fb = mix_rgb((fr, fg, fb), c_edge, edge_a)
                        r, g, b = mix_rgb((r, g, b), (fr, fg, fb), fill_a)

            row[idx] = int(clamp(r) * 255.0 + 0.5)
            row[idx + 1] = int(clamp(g) * 255.0 + 0.5)
            row[idx + 2] = int(clamp(b) * 255.0 + 0.5)
            idx += 3

        rows.extend(row)

    def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    idat = zlib.compress(bytes(rows), level=6)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", idat)
        + png_chunk(b"IEND", b"")
    )


def main() -> int:
    default_out = (
        pathlib.Path(__file__).resolve().parent.parent
        / "ios"
        / "Assets.xcassets"
        / "AppIcon.appiconset"
        / "AppIcon.png"
    )
    out_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else default_out
    out_path.parent.mkdir(parents=True, exist_ok=True)
    png_bytes = render_icon(1024)
    out_path.write_bytes(png_bytes)
    print(f"Wrote {out_path} ({len(png_bytes)} bytes, 1024x1024 RGB PNG)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
