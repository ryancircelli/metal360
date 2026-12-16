#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Generate the Metal360 1024x1024 Frutiger Aero AppIcon PNG (Variant 20E).

Uses a sunlit 2008 Frutiger Aero emerald-lime sky with Y2K bokeh bubbles,
concentric sky arcs, curved top glass sheen, and a curved reflective silver
AeroFloor studio stage (matching Metal360's BladesTheme / AeroBackdrop design
system) behind a true 3D ray-traced sphere-wrapped Aero-emerald chrome X and
wide 93% tilted mirror-silver 3D orbit torus with grounded floor shadow,
perspective mirror reflection, and sunlit emerald floor caustic.

Shaded with continuous Poisson-inflated height fields reflecting the CC0
Poly Haven ``photo_studio_loft_hall`` HDR environment map (``icon-studio.hdr``).

Requires Pillow (e.g. ``/usr/bin/python3`` on macOS).
"""

from __future__ import annotations

import argparse
import colorsys
import math
from pathlib import Path
from PIL import Image, ImageFilter

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_HDR = SCRIPT_DIR / "icon-studio.hdr"
DEFAULT_OUTPUT = (
    SCRIPT_DIR.parent
    / "ios"
    / "Assets.xcassets"
    / "AppIcon.appiconset"
    / "AppIcon.png"
)

YAW = 0.25
EXPOSURE = 24.0

SQUIRCLE_N = 5.0
SQUIRCLE_CORNER = 0.5 ** (1.0 / SQUIRCLE_N)

SKY_STOPS = [
    (0.00, "#274913"),
    (0.38, "#4E8221"),
    (0.78, "#ACD66E"),
    (1.00, "#C8DFA3"),
]
BLOOM_HEX = "#E4FC9A"
BLOOM_STRENGTH = 0.43
FLOOR_HORIZON = 0.67
GLOSS_STRENGTH = 0.24

X_COLOR = (117.0, 95.0, 41.0, 0.07)       # Vibrant sunlit Aero emerald
RING_COLOR = (210.0, 6.0, 85.0, 0.10)     # Mirror pearl-silver chrome
SHADOW_RGB = (12, 30, 9)
CAUSTIC_RGB = (120, 240, 62)


def _dot(a: tuple[float, float, float], b: tuple[float, float, float]) -> float:
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]


def _sub(
    a: tuple[float, float, float], b: tuple[float, float, float]
) -> tuple[float, float, float]:
    return (a[0] - b[0], a[1] - b[1], a[2] - b[2])


def _scale(a: tuple[float, float, float], s: float) -> tuple[float, float, float]:
    return (a[0] * s, a[1] * s, a[2] * s)


def _cross(
    a: tuple[float, float, float], b: tuple[float, float, float]
) -> tuple[float, float, float]:
    return (
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    )


def _norm(a: tuple[float, float, float]) -> tuple[float, float, float]:
    l = math.sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]) or 1.0
    return (a[0] / l, a[1] / l, a[2] / l)


def hex_rgb(h: str) -> tuple[int, int, int]:
    h = h.lstrip("#")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def lerp_rgb(
    c0: tuple[float, float, float], c1: tuple[float, float, float], t: float
) -> tuple[float, float, float]:
    t = max(0.0, min(1.0, t))
    return (
        c0[0] + (c1[0] - c0[0]) * t,
        c0[1] + (c1[1] - c0[1]) * t,
        c0[2] + (c1[2] - c0[2]) * t,
    )


def sample_stops(
    stops: list[tuple[float, tuple[int, int, int]]], t: float
) -> tuple[float, float, float]:
    if t <= stops[0][0]:
        return stops[0][1]
    for i in range(len(stops) - 1):
        t0, c0 = stops[i]
        t1, c1 = stops[i + 1]
        if t <= t1:
            return lerp_rgb(c0, c1, (t - t0) / max(1e-6, t1 - t0))
    return stops[-1][1]


def build_bowed_segment(
    p_c: tuple[float, float, float],
    p_end: tuple[float, float, float],
    bow_up: float,
):
    """Build exact 3D spherical small-circle segment from p_c -> p_end bowing upward (-y)."""
    mid = _norm((p_c[0] + p_end[0], p_c[1] + p_end[1], p_c[2] + p_end[2]))
    p_mid = _norm((mid[0], mid[1] - bow_up, mid[2]))
    n = _norm(_cross(_sub(p_c, p_mid), _sub(p_end, p_mid)))
    d = _dot(n, p_c)
    o = _scale(n, d)
    r_c = math.sqrt(max(1e-9, 1.0 - d * d))
    e = _norm(_sub(p_c, o))
    f = _cross(n, e)

    def angle_of(p: tuple[float, float, float]) -> float:
        q = _sub(p, o)
        return math.atan2(_dot(q, f), _dot(q, e))

    th_mid = angle_of(p_mid)
    th_end = angle_of(p_end)
    if th_mid < 0.0:
        f = _scale(f, -1.0)
        th_mid = -th_mid
        th_end = -th_end
    if th_end < 0.0:
        th_end += 2.0 * math.pi
    asin_d = math.asin(max(-1.0, min(1.0, d)))
    return n, o, r_c, e, f, th_end, asin_d


def read_hdr(path: Path) -> tuple[int, int, list[float]]:
    data = path.read_bytes()
    i = 0
    while True:
        j = data.index(b"\n", i)
        line = data[i:j]
        i = j + 1
        if not line.strip():
            break
    j = data.index(b"\n", i)
    res = data[i:j].split()
    i = j + 1
    h, w = int(res[1]), int(res[3])
    lum = [0.0] * (w * h)
    for y in range(h):
        i += 4
        ch = [bytearray(w) for _ in range(4)]
        for c in range(4):
            x = 0
            while x < w:
                n = data[i]
                i += 1
                if n > 128:
                    n -= 128
                    ch[c][x : x + n] = bytes([data[i]]) * n
                    i += 1
                else:
                    ch[c][x : x + n] = data[i : i + n]
                    i += n
                x += n
        r, g, b, e = ch
        for x in range(w):
            if e[x]:
                lum[y * w + x] = (
                    0.2126 * r[x] + 0.7152 * g[x] + 0.0722 * b[x]
                ) * math.ldexp(1.0, e[x] - 136)
    return w, h, lum


def blur_env(env: list[float], w: int, h: int, r: int) -> list[float]:
    for _ in range(2):
        b = [
            sum(env[y * w + (x + d) % w] for d in range(-r, r + 1)) / (2 * r + 1)
            for y in range(h)
            for x in range(w)
        ]
        env = [0.0] * (w * h)
        for y in range(h):
            for x in range(w):
                ys = [yy for yy in range(y - r, y + r + 1) if 0 <= yy < h]
                env[y * w + x] = sum(b[yy * w + x] for yy in ys) / len(ys)
    return env


def blur(a: list[float], n: int, r: int, passes: int = 2) -> list[float]:
    for _ in range(passes):
        b = [0.0] * (n * n)
        for y in range(n):
            c = [0.0]
            for v in a[y * n : (y + 1) * n]:
                c.append(c[-1] + v)
            for x in range(n):
                lo, hi = max(0, x - r), min(n, x + r + 1)
                b[y * n + x] = (c[hi] - c[lo]) / (hi - lo)
        a = [0.0] * (n * n)
        for x in range(n):
            c = [0.0]
            for y in range(n):
                c.append(c[-1] + b[y * n + x])
            for y in range(n):
                lo, hi = max(0, y - r), min(n, y + r + 1)
                a[y * n + x] = (c[hi] - c[lo]) / (hi - lo)
    return a


def inflate(region: list[float], n: int) -> list[float]:
    def down(a: list[float], m: int, f: int) -> list[float]:
        k = m // f
        out = [0.0] * (k * k)
        for y in range(k):
            for x in range(k):
                out[y * k + x] = sum(
                    a[yy * m + xx]
                    for yy in range(y * f, (y + 1) * f)
                    for xx in range(x * f, (x + 1) * f)
                ) / (f * f)
        return out

    def up(a: list[float], m: int) -> list[float]:
        k = 2 * m
        out = [0.0] * (k * k)
        for y in range(k):
            fy = (y + 0.5) / 2 - 0.5
            y0 = max(0, min(m - 1, math.floor(fy)))
            y1 = min(m - 1, y0 + 1)
            ty = max(0.0, min(1.0, fy - y0))
            for x in range(k):
                fx = (x + 0.5) / 2 - 0.5
                x0 = max(0, min(m - 1, math.floor(fx)))
                x1 = min(m - 1, x0 + 1)
                tx = max(0.0, min(1.0, fx - x0))
                out[y * k + x] = (
                    a[y0 * m + x0] * (1 - tx) + a[y0 * m + x1] * tx
                ) * (1 - ty) + (
                    a[y1 * m + x0] * (1 - tx) + a[y1 * m + x1] * tx
                ) * ty
        return out

    h: list[float] | None = None
    for m, f, sweeps in ((n // 8, 8, 400), (n // 4, 4, 160), (n // 2, 2, 70), (n, 1, 20)):
        inside = [v > 0.5 for v in (down(region, n, f) if f > 1 else region)]
        h = [0.0] * (m * m) if h is None else up(h, m // 2)
        idx = [
            i
            for i in range(m * m)
            if inside[i] and m <= i < m * m - m and 0 < i % m < m - 1
        ]
        for i in range(m * m):
            if not inside[i]:
                h[i] = 0.0
        for _ in range(sweeps):
            for i in idx:
                h[i] += 1.85 * (
                    (h[i - 1] + h[i + 1] + h[i - m] + h[i + m] + f * f) * 0.25 - h[i]
                )
    assert h is not None
    return h


def chrome_lum(
    mask_aa: list[float],
    n: int,
    inflate_px: float,
    ew: int,
    eh: int,
    env: list[float],
) -> Image.Image:
    region = [1.0 if v > 0.5 else 0.0 for v in mask_aa]
    h = inflate(region, n)
    top = max(h) or 1.0
    h = blur(
        [inflate_px * (max(0.0, v) / top) ** 0.5 for v in h],
        n,
        max(1, round(2 * n / 1024)),
    )
    out = [0] * (n * n)
    for y in range(1, n - 1):
        yn = y * n
        for x in range(1, n - 1):
            i = yn + x
            gx = (h[i + 1] - h[i - 1]) * 0.5
            gy = (h[i + n] - h[i - n]) * 0.5
            k = math.sqrt(gx * gx + gy * gy + 1.0)
            nx, ny, nz = -gx / k, -gy / k, 1.0 / k
            X, Y, Z = 2 * nz * nx, -2 * nz * ny, 2 * nz * nz - 1
            u = (math.atan2(X, -Z) / (2 * math.pi) + 0.5 + YAW) % 1.0
            v = 0.5 - math.asin(max(-1.0, min(1.0, Y))) / math.pi
            q = env[min(eh - 1, int(v * eh)) * ew + min(ew - 1, int(u * ew))] * EXPOSURE
            out[i] = round(255 * (q / (1 + q)) ** (1 / 1.2))
    g_img = Image.new("L", (n, n))
    g_img.putdata(out)
    return g_img


def aero_colorize(
    g_img: Image.Image,
    h_deg: float,
    s_pct: float,
    l_pct: float,
    rim_boost: float = 0.0,
) -> Image.Image:
    r, gr, b = colorsys.hls_to_rgb(h_deg / 360.0, l_pct / 100.0, s_pct / 100.0)
    hh, ss, vv = colorsys.rgb_to_hsv(r, gr, b)
    sat = g_img.point(
        lambda q: round(255 * ss * (1.0 - 0.55 * max(0.0, (q / 255 - 0.78) / 0.22)))
    )
    val = g_img.point(
        lambda q: round(
            255
            * min(
                1.0,
                0.06
                + q / 255 * (0.12 + 1.12 * vv)
                + (0.30 + rim_boost) * max(0.0, (q / 255 - 0.82) / 0.18),
            )
        )
    )
    return Image.merge(
        "HSV", (Image.new("L", g_img.size, round(255 * hh)), sat, val)
    ).convert("RGB")


def smin(a: float, b: float, k: float) -> float:
    h = max(0.0, min(1.0, 0.5 + 0.5 * (b - a) / k))
    return b * (1.0 - h) + a * h - k * h * (1.0 - h)


def to_l(arr: list[float], n: int) -> Image.Image:
    im = Image.new("L", (n, n))
    im.putdata([max(0, min(255, round(255 * v))) for v in arr])
    return im


def make_aero_bg(n: int) -> tuple[Image.Image, Image.Image]:
    """Render sunlit Frutiger Aero sky + Y2K bubbles/arcs + curved silver AeroFloor + floor mask."""
    stops_rgb = [(p, hex_rgb(hx)) for p, hx in SKY_STOPS]
    bloom_rgb = hex_rgb(BLOOM_HEX)
    crest_dark = hex_rgb("#63666B")
    floor_hi = hex_rgb("#D2DAE1")
    floor_mid = hex_rgb("#B3BCC3")
    floor_lo = hex_rgb("#96A0AC")

    orbs = [
        (0.18, 0.20, 0.14, 0.14, 0.28),
        (0.84, 0.17, 0.16, 0.12, 0.26),
        (0.74, 0.34, 0.085, 0.16, 0.34),
        (0.28, 0.40, 0.065, 0.15, 0.32),
        (0.56, 0.12, 0.11, 0.13, 0.22),
        (0.11, 0.48, 0.050, 0.16, 0.30),
        (0.90, 0.46, 0.060, 0.14, 0.28),
        (0.41, 0.23, 0.042, 0.18, 0.35),
        (0.64, 0.22, 0.032, 0.20, 0.38),
    ]
    sky_rings = [
        (0.86, 0.16, 0.34, 0.0045, 0.22),
        (0.86, 0.16, 0.46, 0.0035, 0.14),
        (0.14, 0.22, 0.28, 0.0040, 0.18),
        (0.14, 0.22, 0.40, 0.0030, 0.11),
    ]

    inv_n = 1.0 / n
    aa = 1.5 * inv_n
    pixels: list[tuple[int, int, int]] = []
    floor_vals = [0] * (n * n)

    for y in range(n):
        ny = (y + 0.5) * inv_n
        yn = y * n
        for x in range(n):
            nx = (x + 0.5) * inv_n
            dx_c = nx - 0.5
            h_y = FLOOR_HORIZON + 0.065 * (dx_c * dx_c * 4.0)

            fa_floor = max(0.0, min(1.0, (ny - h_y) / aa + 0.5))
            floor_vals[yn + x] = round(255 * fa_floor)

            if ny < h_y:
                sky_t = ny / max(0.01, h_y)
                r, gr, b = sample_stops(stops_rgb, sky_t)

                d_sun = math.hypot((nx - 0.50) * 1.05, (ny - 0.24) * 1.35)
                sun_w = BLOOM_STRENGTH * math.exp(-(d_sun * d_sun) / (2.0 * 0.36 * 0.36))
                r += (bloom_rgb[0] - r) * sun_w
                gr += (bloom_rgb[1] - gr) * sun_w
                b += (bloom_rgb[2] - b) * sun_w

                for ocx, ocy, orad, fa, ra in orbs:
                    d = math.hypot(nx - ocx, ny - ocy)
                    if d < orad + 0.012:
                        inside = max(0.0, min(1.0, (orad - d) / 0.008))
                        if inside > 0.0:
                            u = d / max(1e-5, orad)
                            w_fill = fa * (0.45 + 0.55 * (u * u)) * inside
                            d_hi = math.hypot(
                                nx - (ocx - 0.32 * orad), ny - (ocy - 0.32 * orad)
                            )
                            w_hi = (
                                0.26
                                * max(0.0, 1.0 - d_hi / (0.42 * orad)) ** 2
                                * inside
                            )
                            w = min(0.75, w_fill + w_hi)
                            r += (255.0 - r) * w
                            gr += (255.0 - gr) * w
                            b += (255.0 - b) * w
                        rim_d = abs(d - orad)
                        if rim_d < 0.006:
                            rw = ra * (1.0 - rim_d / 0.006)
                            r += (255.0 - r) * rw
                            gr += (255.0 - gr) * rw
                            b += (255.0 - b) * rw

                for rcx, rcy, rrad, rth, ralp in sky_rings:
                    rd = abs(math.hypot(nx - rcx, ny - rcy) - rrad)
                    if rd < rth:
                        w = ralp * (1.0 - rd / rth)
                        r += (255.0 - r) * w
                        gr += (255.0 - gr) * w
                        b += (255.0 - b) * w

                mist = math.exp(-((h_y - ny) / 0.075) ** 2) * 0.28
                r += (255.0 - r) * mist
                gr += (255.0 - gr) * mist
                b += (255.0 - b) * mist
            else:
                ft = min(1.0, (ny - h_y) / max(0.01, 1.0 - h_y))
                if ft < 0.06:
                    r, gr, b = lerp_rgb(crest_dark, floor_hi, ft / 0.06)
                elif ft < 0.45:
                    r, gr, b = lerp_rgb(floor_hi, floor_mid, (ft - 0.06) / 0.39)
                else:
                    r, gr, b = lerp_rgb(floor_mid, floor_lo, (ft - 0.45) / 0.55)

                spot = (
                    0.24
                    * math.exp(-(dx_c * dx_c) / (2.0 * 0.28 * 0.28))
                    * (1.0 - 0.5 * ft)
                )
                r += (255.0 - r) * spot
                gr += (255.0 - gr) * spot
                b += (255.0 - b) * spot

                ry_e = (ny - (FLOOR_HORIZON + 0.15)) * 3.8
                re = math.hypot(dx_c, ry_e)
                for ring_r in (0.18, 0.32, 0.47, 0.64):
                    dr = abs(re - ring_r)
                    if dr < 0.008:
                        w = 0.22 * (1.0 - dr / 0.008) * min(1.0, ft * 6.0)
                        r += (255.0 - r) * w
                        gr += (255.0 - gr) * w
                        b += (255.0 - b) * w
                    elif abs(re - (ring_r + 0.007)) < 0.006:
                        w = (
                            0.10
                            * (1.0 - abs(re - (ring_r + 0.007)) / 0.006)
                            * min(1.0, ft * 6.0)
                        )
                        r *= 1.0 - w
                        gr *= 1.0 - w
                        b *= 1.0 - w

            dome_y = 0.44 - 0.13 * (dx_c * dx_c * 4.0)
            if ny < dome_y + 0.015:
                g_mask = max(0.0, min(1.0, (dome_y - ny) / 0.015))
                g_grad = (1.0 - ny / max(0.01, dome_y)) * 0.65 + 0.35
                gw = GLOSS_STRENGTH * g_grad * g_mask
                r += (255.0 - r) * gw
                gr += (255.0 - gr) * gw
                b += (255.0 - b) * gw

            pixels.append(
                (
                    max(0, min(255, round(r))),
                    max(0, min(255, round(gr))),
                    max(0, min(255, round(b))),
                )
            )

    bg = Image.new("RGB", (n, n))
    bg.putdata(pixels)
    floor_mask = Image.new("L", (n, n))
    floor_mask.putdata(floor_vals)
    return bg, floor_mask


def render_icon(size: int = 1024, hdr_path: Path = DEFAULT_HDR) -> Image.Image:
    ew, eh, env = read_hdr(hdr_path)
    env = blur_env(env, ew, eh, 2)
    inflate_px = 120.0 * size / 1024.0
    s = size / 1024.0

    # Wide flat Saturn silver orbit torus (Variant 11D geometry, sunlit tight occlusion)
    cam_d = 2.05
    focal = 1.34
    torus_r_maj = 1.00
    torus_r_min = 0.072
    torus_r_crescent = 0.020
    torus_target_width = 0.93
    pitch_deg = 74.0
    roll_deg = +10.0
    gap_px = 0.006

    # True 3D ray-traced sphere-wrapped X locking all 4 tips to squircle corners
    c_y_target = -0.07
    bow = 0.034
    d_over_r = 2.5
    sph_cy = 0.04
    sq_target = 0.996
    w_center = 0.130
    taper_p = 1.38
    k_smin = 0.032

    c = SQUIRCLE_CORNER * sq_target
    max_r = max(math.hypot(c, -c - sph_cy), math.hypot(c, c - sph_cy))
    r_h = max_r * 1.015
    focal_s = r_h * math.sqrt(d_over_r * d_over_r - 1.0)
    d2_m1 = d_over_r * d_over_r - 1.0

    def ray_unit_sphere(px: float, py: float):
        sx_in = px
        sy_in = py - sph_cy
        inv_l = 1.0 / math.sqrt(sx_in * sx_in + sy_in * sy_in + focal_s * focal_s)
        dx, dy, dz = sx_in * inv_l, sy_in * inv_l, -focal_s * inv_l
        b = d_over_r * dz
        disc = b * b - d2_m1
        if disc <= 0.0:
            return None, 0.0
        t_s = -b - math.sqrt(disc)
        return (t_s * dx, t_s * dy, d_over_r + t_s * dz), t_s

    p_tl, _ = ray_unit_sphere(-c, -c)
    p_tr, _ = ray_unit_sphere(+c, -c)
    p_bl, _ = ray_unit_sphere(-c, +c)
    p_br, _ = ray_unit_sphere(+c, +c)
    p_c, _ = ray_unit_sphere(0.0, c_y_target)
    assert p_tl and p_tr and p_bl and p_br and p_c

    seg_tl = build_bowed_segment(p_c, p_tl, bow)
    seg_tr = build_bowed_segment(p_c, p_tr, bow)
    seg_bl = build_bowed_segment(p_c, p_bl, bow)
    seg_br = build_bowed_segment(p_c, p_br, bow)

    def eval_seg(p: tuple[float, float, float], seg) -> float:
        n, o, r_c, e, f, th_end, asin_d = seg
        v_geo = math.asin(max(-1.0, min(1.0, _dot(n, p)))) - asin_d
        qx, qy, qz = p[0] - o[0], p[1] - o[1], p[2] - o[2]
        th = math.atan2(
            qx * f[0] + qy * f[1] + qz * f[2],
            qx * e[0] + qy * e[1] + qz * e[2],
        )
        if th < 0.0:
            return math.hypot(-th * r_c, v_geo) - w_center
        if th >= th_end:
            return math.hypot((th - th_end) * r_c, v_geo)
        return abs(v_geo) - w_center * ((1.0 - th / th_end) ** taper_p)

    cp, sp = math.cos(math.radians(pitch_deg)), math.sin(math.radians(pitch_deg))
    cr, sr = math.cos(math.radians(roll_deg)), math.sin(math.radians(roll_deg))
    ex_x, ex_y = cr, sr
    ez_x, ez_y, ez_z = -sr * cp, cr * cp, sp
    ey_x, ey_y, ey_z = sr * sp, -cr * sp, cp
    o_lx, o_ly, o_lz = 0.0, cam_d * cp, cam_d * sp

    def eval_torus(ux: float, uy: float) -> tuple[float, float]:
        inv_dl = 1.0 / math.sqrt(ux * ux + uy * uy + focal * focal)
        dx, dy, dz = ux * inv_dl, uy * inv_dl, -focal * inv_dl
        dlx = dx * ex_x + dy * ex_y
        dly = dx * ey_x + dy * ey_y + dz * ey_z
        dlz = dx * ez_x + dy * ez_y + dz * ez_z
        if abs(dly) > 1e-5:
            t_pl = -o_ly / dly
            th = math.atan2(o_lz + t_pl * dlz, o_lx + t_pl * dlx)
        else:
            th = 0.0
        for _ in range(2):
            ct, st = math.cos(th), math.sin(th)
            cx_l, cz_l = torus_r_maj * ct, torus_r_maj * st
            vx, vy, vz = cx_l - o_lx, -o_ly, cz_l - o_lz
            t_c = vx * dlx + vy * dly + vz * dlz
            rx_, ry_, rz_ = t_c * dlx - vx, t_c * dly - vy, t_c * dlz - vz
            tx_, tz_ = -torus_r_maj * st, torus_r_maj * ct
            cp_d = tx_ * dlx + tz_ * dlz
            px_, py_, pz_ = tx_ - cp_d * dlx, -cp_d * dly, tz_ - cp_d * dlz
            dth = (rx_ * px_ + ry_ * py_ + rz_ * pz_) / (
                px_ * px_ + py_ * py_ + pz_ * pz_ + 1e-6
            )
            if dth > 0.35:
                dth = 0.35
            elif dth < -0.35:
                dth = -0.35
            th += dth
        ct, st = math.cos(th), math.sin(th)
        cx_l, cz_l = torus_r_maj * ct, torus_r_maj * st
        vx, vy, vz = cx_l - o_lx, -o_ly, cz_l - o_lz
        t_c = vx * dlx + vy * dly + vz * dlz
        rx_, ry_, rz_ = t_c * dlx - vx, t_c * dly - vy, t_c * dlz - vz
        dist_3d = math.sqrt(rx_ * rx_ + ry_ * ry_ + rz_ * rz_)
        r_loc = torus_r_min + torus_r_crescent * st
        return (dist_3d - r_loc) * (focal / max(0.15, t_c)), cz_l * sp

    bxmin = bymin = 1e9
    bxmax = bymax = -1e9
    for y in range(96):
        uy = (y - 48.0) / 48.0
        for x in range(96):
            ux = (x - 48.0) / 48.0
            dr, _ = eval_torus(ux, uy)
            if dr < 0.0:
                if ux < bxmin:
                    bxmin = ux
                if ux > bxmax:
                    bxmax = ux
                if uy < bymin:
                    bymin = uy
                if uy > bymax:
                    bymax = uy

    pan_x = 0.5 * (bxmin + bxmax)
    pan_y = 0.5 * (bymin + bymax)
    half_x = 0.5 * (bxmax - bxmin)
    zoom = torus_target_width / max(0.01, half_x)

    inv = 1.0 / (size / 2.0)
    aa_px = 1.6 * inv
    aa_u = aa_px / zoom

    mx_uncut = [0.0] * (size * size)
    mr_uncut = [0.0] * (size * size)
    mr_front = [0.0] * (size * size)
    mr_back = [0.0] * (size * size)

    for y in range(size):
        py = (y - size / 2.0) * inv
        uy = py / zoom + pan_y
        yn = y * size
        for x in range(size):
            px = (x - size / 2.0) * inv
            ux = px / zoom + pan_x

            p_sph, t_s = ray_unit_sphere(px, py)
            if p_sph is not None:
                d_sph = smin(
                    min(eval_seg(p_sph, seg_tl), eval_seg(p_sph, seg_br)),
                    min(eval_seg(p_sph, seg_tr), eval_seg(p_sph, seg_bl)),
                    k_smin,
                )
                dx_p = d_sph * (focal_s / max(0.15, t_s)) * max(0.28, p_sph[2])
            else:
                dx_p = 10.0

            ax = max(0.0, min(1.0, 0.5 - dx_p / aa_px))
            mx_uncut[yn + x] = ax

            dr_2d, z_ring = eval_torus(ux, uy)
            ar = max(0.0, min(1.0, 0.5 - dr_2d / aa_u))
            mr_uncut[yn + x] = ar

            if z_ring > 0.02:
                mr_front[yn + x] = ar
            else:
                cut_r = max(0.0, min(1.0, 0.5 - (dx_p - gap_px) / aa_px))
                mr_back[yn + x] = ar * (1.0 - cut_r)

    bg, floor_mask = make_aero_bg(size)
    img_x = aero_colorize(
        chrome_lum(mx_uncut, size, inflate_px * 1.12, ew, eh, env), *X_COLOR
    )
    img_r = aero_colorize(
        chrome_lum(mr_uncut, size, inflate_px * 0.90, ew, eh, env), *RING_COLOR
    )

    m_x_l = to_l(mx_uncut, size)
    m_rb_l = to_l(mr_back, size)
    m_rf_l = to_l(mr_front, size)

    # Layered 3D emblem with internal contact shadows
    emblem = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    rb_rgba = img_r.convert("RGBA")
    rb_rgba.putalpha(m_rb_l)
    emblem = Image.alpha_composite(emblem, rb_rgba)

    sh_x_on_rb = Image.new("RGBA", (size, size), (*SHADOW_RGB, 0))
    sh_x_a = m_x_l.filter(ImageFilter.GaussianBlur(radius=max(2, round(10 * s))))
    sh_x_on_rb.putalpha(sh_x_a.point(lambda v: round(v * 0.50)))
    emblem = Image.alpha_composite(
        emblem,
        Image.composite(sh_x_on_rb, Image.new("RGBA", (size, size), (0, 0, 0, 0)), m_rb_l),
    )

    x_rgba = img_x.convert("RGBA")
    x_rgba.putalpha(m_x_l)
    emblem = Image.alpha_composite(emblem, x_rgba)

    sh_rf_on_x = Image.new("RGBA", (size, size), (*SHADOW_RGB, 0))
    sh_rf_a = m_rf_l.filter(ImageFilter.GaussianBlur(radius=max(2, round(12 * s))))
    sh_rf_shifted = Image.new("L", (size, size), 0)
    sh_rf_shifted.paste(sh_rf_a, (0, max(1, round(6 * s))))
    sh_rf_on_x.putalpha(sh_rf_shifted.point(lambda v: round(v * 0.60)))
    emblem = Image.alpha_composite(
        emblem,
        Image.composite(sh_rf_on_x, Image.new("RGBA", (size, size), (0, 0, 0, 0)), m_x_l),
    )

    rf_rgba = img_r.convert("RGBA")
    rf_rgba.putalpha(m_rf_l)
    emblem = Image.alpha_composite(emblem, rf_rgba)

    canvas = bg.convert("RGBA")
    fm_data = list(floor_mask.getdata())

    # 1) Glossy perspective mirror reflection strictly ON the curved silver AeroFloor
    flipped = emblem.transpose(Image.FLIP_TOP_BOTTOM)
    squashed = flipped.resize((size, max(16, round(size * 0.52))), Image.LANCZOS).filter(
        ImageFilter.GaussianBlur(radius=max(1.0, 3.6 * s))
    )
    refl_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    refl_layer.paste(squashed, (0, round(size * (FLOOR_HORIZON - 0.06))), squashed)
    ra = list(refl_layer.getchannel("A").getdata())
    hy_px = size * FLOOR_HORIZON
    new_a = [0] * (size * size)
    for y in range(size):
        ft = max(0.0, (y - hy_px) / max(1.0, size - hy_px))
        fade = 0.51 * max(0.0, 1.0 - 0.82 * ft) * min(1.0, ft * 7.0 + 0.35)
        yn = y * size
        for x in range(size):
            i = yn + x
            if fm_data[i] > 0 and ra[i] > 0:
                new_a[i] = min(255, round(ra[i] * (fm_data[i] / 255.0) * fade))
    a_img = Image.new("L", (size, size))
    a_img.putdata(new_a)
    refl_layer.putalpha(a_img)
    canvas = Image.alpha_composite(canvas, refl_layer)

    # 2) Subtle sunlit emerald glass caustic on the reflective silver floor
    caustic_vals = [0] * (size * size)
    cy_c = FLOOR_HORIZON + 0.14
    for y in range(size):
        ny = (y + 0.5) / size
        dy = (ny - cy_c) / 0.11
        yn = y * size
        for x in range(size):
            i = yn + x
            if fm_data[i] > 0:
                nx = (x + 0.5) / size
                dx = (nx - 0.5) / 0.36
                g_val = math.exp(-0.5 * (dx * dx + dy * dy))
                caustic_vals[i] = min(
                    255, round(255 * 0.23 * g_val * (fm_data[i] / 255.0))
                )
    ca_img = Image.new("L", (size, size))
    ca_img.putdata(caustic_vals)
    ca_layer = Image.new("RGBA", (size, size), (*CAUSTIC_RGB, 255))
    ca_layer.putalpha(ca_img)
    canvas = Image.alpha_composite(canvas, ca_layer)

    # 3) Grounded elliptical studio cast shadow strictly ON the silver AeroFloor
    sh_vals = [0] * (size * size)
    cy_s = FLOOR_HORIZON + 0.145
    for y in range(size):
        ny = (y + 0.5) / size
        dy_u = (ny - cy_s) / 0.055
        dy_p = (ny - cy_s) / 0.115
        yn = y * size
        for x in range(size):
            i = yn + x
            if fm_data[i] > 0:
                nx = (x + 0.5) / size
                dx_u = (nx - 0.5) / 0.27
                dx_p = (nx - 0.5) / 0.42
                umbra = math.exp(-0.5 * (dx_u * dx_u + dy_u * dy_u))
                penumbra = math.exp(-0.5 * (dx_p * dx_p + dy_p * dy_p))
                w = 0.40 * (0.62 * umbra + 0.38 * penumbra)
                sh_vals[i] = min(255, round(255 * w * (fm_data[i] / 255.0)))
    sh_img = Image.new("L", (size, size))
    sh_img.putdata(sh_vals)
    sh_layer = Image.new("RGBA", (size, size), (14, 20, 26, 255))
    sh_layer.putalpha(sh_img)
    canvas = Image.alpha_composite(canvas, sh_layer)

    # 4) Soft floating ambient drop shadow behind the entire emblem
    emb_a = emblem.getchannel("A")
    drop_a = emb_a.filter(ImageFilter.GaussianBlur(radius=max(2.0, 21.0 * s)))
    drop = Image.new("RGBA", (size, size), (*SHADOW_RGB, 255))
    drop.putalpha(drop_a.point(lambda v: round(v * 0.54)))
    drop_layer = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    drop_layer.paste(drop, (0, max(1, round(16.0 * s))), drop)
    canvas = Image.alpha_composite(canvas, drop_layer)

    # 5) Floating 3D emblem on top
    canvas = Image.alpha_composite(canvas, emblem)
    return canvas.convert("RGB")


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate the Metal360 app icon.")
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="Destination PNG path (default: AppIcon.appiconset/AppIcon.png)",
    )
    parser.add_argument(
        "--hdr",
        type=Path,
        default=DEFAULT_HDR,
        help="Studio HDR environment map path",
    )
    parser.add_argument(
        "--size",
        type=int,
        default=1024,
        help="Output square dimension in pixels (default: 1024)",
    )
    args = parser.parse_args()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    im = render_icon(size=args.size, hdr_path=args.hdr)
    im.save(args.output)
    print(f"Wrote {args.output} ({im.size[0]}x{im.size[1]}, {im.mode})")


if __name__ == "__main__":
    main()
