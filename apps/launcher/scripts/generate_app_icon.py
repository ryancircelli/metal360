#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Generate the Metal360 1024x1024 anodized-chrome AppIcon PNG.

Uses a true 3D perspective silver orbit torus (wide 93% span, 74 deg pitch,
+10 deg roll) woven around a true 3D ray-traced sphere-wrapped green chrome X
whose 4 bowed spherical-circle arms lock cleanly to all 4 iOS squircle corner
apexes. Both elements are shaded with continuous Poisson-inflated height fields
reflecting the CC0 Poly Haven ``photo_studio_loft_hall`` HDR environment map
(``icon-studio.hdr``).

Requires Pillow (e.g. ``/usr/bin/python3`` on macOS).
"""

from __future__ import annotations

import argparse
import colorsys
import math
from pathlib import Path
from PIL import Image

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
GROUND = 0.35
GREEN = (128, 94, 46)
SILVER = (210, 6, 78)

SQUIRCLE_N = 5.0
SQUIRCLE_CORNER = 0.5 ** (1.0 / SQUIRCLE_N)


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


def colorize(g_img: Image.Image, h_deg: float, s_pct: float, l_pct: float) -> Image.Image:
    r, gr, b = colorsys.hls_to_rgb(h_deg / 360.0, l_pct / 100.0, s_pct / 100.0)
    hh, ss, vv = colorsys.rgb_to_hsv(r, gr, b)
    sat = g_img.point(
        lambda q: round(255 * ss * (1 - 0.45 * max(0.0, (q / 255 - 0.82) / 0.18)))
    )
    val = g_img.point(
        lambda q: round(
            255
            * min(
                1.0,
                0.02
                + q / 255 * (0.10 + 1.15 * vv)
                + 0.25 * max(0.0, (q / 255 - 0.86) / 0.14),
            )
        )
    )
    return Image.merge(
        "HSV", (Image.new("L", g_img.size, round(255 * hh)), sat, val)
    ).convert("RGB")


def make_bg(n: int) -> Image.Image:
    cx = cy = n / 2.0
    inset = 81.0 * n / 1024.0
    pill_h = 345.0 * n / 1024.0
    rad = 175.0 * n / 1024.0
    bx = (n / 2.0 - inset) - rad
    by = (pill_h / 2.0) - rad
    data: list[tuple[int, int, int]] = []
    for y in range(n):
        py = y - (inset + pill_h / 2.0)
        ty = max(0.0, min(1.0, (y - inset) / pill_h))
        glare = 185.0 * ((1.0 - ty) ** 1.35) + 18.0
        for x in range(n):
            dist = math.hypot((x - cx) / (n * 0.65), (y - cy) / (n * 0.65))
            bg = max(26.0, min(48.0, 46.0 - 14.0 * min(1.3, dist)))
            qx = abs(x - cx) - bx
            qy = abs(py) - by
            sdf = math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - rad
            pa = max(0.0, min(1.0, 0.5 - sdf))
            v = round((bg * (1.0 - pa * 0.85) + glare * (pa * 0.85)) * GROUND)
            data.append((v, v, v))
    im = Image.new("RGB", (n, n))
    im.putdata(data)
    return im


def smin(a: float, b: float, k: float) -> float:
    h = max(0.0, min(1.0, 0.5 + 0.5 * (b - a) / k))
    return b * (1.0 - h) + a * h - k * h * (1.0 - h)


def to_l(arr: list[float], n: int) -> Image.Image:
    im = Image.new("L", (n, n))
    im.putdata([max(0, min(255, round(255 * v))) for v in arr])
    return im


def composite_with_glow(
    bg_im: Image.Image,
    fg_im: Image.Image,
    mask_arr: list[float],
    glow_rgb: tuple[int, int, int],
    n: int,
    glow_r: int,
) -> Image.Image:
    gl = blur(mask_arr, n, glow_r, 2)
    bd = list(bg_im.getdata())
    gr, gg, gb = glow_rgb
    out = [
        (
            min(255, round(p[0] + gr * w)),
            min(255, round(p[1] + gg * w)),
            min(255, round(p[2] + gb * w)),
        )
        for p, w in zip(bd, gl)
    ]
    base = Image.new("RGB", (n, n))
    base.putdata(out)
    return Image.composite(fg_im, base, to_l(mask_arr, n))


def render_icon(size: int = 1024, hdr_path: Path = DEFAULT_HDR) -> Image.Image:
    ew, eh, env = read_hdr(hdr_path)
    env = blur_env(env, ew, eh, 2)
    inflate_px = 120.0 * size / 1024.0

    # Wide flat Saturn silver orbit torus (Variant 11D)
    cam_d = 2.05
    focal = 1.34
    torus_r_maj = 1.00
    torus_r_min = 0.072
    torus_r_crescent = 0.020
    torus_target_width = 0.93
    pitch_deg = 74.0
    roll_deg = +10.0
    gap_px = 0.025

    # True 3D ray-traced sphere-wrapped green X locking all 4 tips to squircle corners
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
            du = -th * r_c
            return math.hypot(du, v_geo) - w_center
        if th >= th_end:
            du = (th - th_end) * r_c
            return math.hypot(du, v_geo)
        t = th / th_end
        hw = w_center * ((1.0 - t) ** taper_p)
        return abs(v_geo) - hw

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
        sc_ring = focal / max(0.15, t_c)
        return (dist_3d - r_loc) * sc_ring, cz_l * sp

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

    mx = [0.0] * (size * size)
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
                d_tl = eval_seg(p_sph, seg_tl)
                d_tr = eval_seg(p_sph, seg_tr)
                d_bl = eval_seg(p_sph, seg_bl)
                d_br = eval_seg(p_sph, seg_br)
                d_sph = smin(min(d_tl, d_br), min(d_tr, d_bl), k_smin)
                sc_x = focal_s / max(0.15, t_s)
                foreshort = max(0.28, p_sph[2])
                dx_p = d_sph * sc_x * foreshort
            else:
                dx_p = 10.0

            ax = max(0.0, min(1.0, 0.5 - dx_p / aa_px))
            mx_uncut[yn + x] = ax

            dr_2d, z_ring = eval_torus(ux, uy)
            ar = max(0.0, min(1.0, 0.5 - dr_2d / aa_u))
            mr_uncut[yn + x] = ar

            if z_ring > 0.02:
                cut_x = max(0.0, min(1.0, 0.5 - (dr_2d - gap_px / zoom) / aa_u))
                mx[yn + x] = ax * (1.0 - cut_x)
                mr_front[yn + x] = ar
            else:
                cut_r = max(0.0, min(1.0, 0.5 - (dx_p - gap_px) / aa_px))
                mx[yn + x] = ax
                mr_back[yn + x] = ar * (1.0 - cut_r)

    bg = make_bg(size)
    # Continuous chrome inflation on both X and ring so reflections flow cleanly behind overlaps
    img_x = colorize(
        chrome_lum(mx_uncut, size, inflate_px * 1.12, ew, eh, env), *GREEN
    )
    img_r = colorize(
        chrome_lum(mr_uncut, size, inflate_px * 0.90, ew, eh, env), *SILVER
    )
    out = composite_with_glow(
        bg, img_r, mr_back, (16, 66, 24), size, glow_r=round(48 * size / 1024)
    )
    out = composite_with_glow(
        out, img_x, mx, (14, 58, 22), size, glow_r=round(52 * size / 1024)
    )
    out = Image.composite(img_r, out, to_l(mr_front, size))
    return out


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
