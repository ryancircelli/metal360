#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Generate the Metal360 1024x1024 anodized-chrome AppIcon PNG.

Uses a true 3D perspective silver orbit torus and concentric sphere-wrapped
green emblem shaded with a Poisson-inflated height field reflecting the
CC0 Poly Haven ``photo_studio_loft_hall`` HDR environment map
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

    cam_d = 2.05
    focal = 1.34
    torus_r_maj = 1.00
    torus_r_min = 0.072
    torus_r_crescent = 0.018
    roll_deg = +12.0
    pitch_deg = 72.0
    x_pitch_deg = 0.0
    gap_2d = 0.024
    sphere_r = 0.90
    x_y_off = 0.0675

    base_hw = 0.144
    belly = 0.06
    arch = 0.22
    angle_deg = 46.5
    taper_p = 1.24
    k_smin = 0.036
    l_x = 1.08

    ca_x, sa_x = math.cos(math.radians(angle_deg)), math.sin(math.radians(angle_deg))

    def x_fn(sx: float, sy: float) -> float:
        def arm(u: float, v: float) -> float:
            au = abs(u)
            t = min(1.0, au / l_x)
            sv = arch * (t * t - 0.25)
            hw = (
                0.0
                if t >= 1.0
                else base_hw
                * (1.0 + belly * math.sin(math.pi * t))
                * ((1.0 - t) ** taper_p)
            )
            du = au - l_x
            return math.hypot(du, abs(v - sv)) if du > 0 else abs(v - sv) - hw

        a1 = arm(sx * ca_x + sy * sa_x, -sx * sa_x + sy * ca_x)
        a2 = arm(-sx * ca_x + sy * sa_x, sx * sa_x + sy * ca_x)
        return smin(a1, a2, k_smin)

    cp, sp = math.cos(math.radians(pitch_deg)), math.sin(math.radians(pitch_deg))
    cr, sr = math.cos(math.radians(roll_deg)), math.sin(math.radians(roll_deg))
    cxp, sxp = math.cos(math.radians(x_pitch_deg)), math.sin(math.radians(x_pitch_deg))

    ex_x, ex_y = cr, sr
    ez_x, ez_y, ez_z = -sr * cp, cr * cp, sp
    ey_x, ey_y, ey_z = sr * sp, -cr * sp, cp

    o_lx = 0.0
    o_ly = cam_d * cp
    o_lz = cam_d * sp
    r2_s = sphere_r * sphere_r
    os_y = -x_y_off
    os_z = cam_d
    os_len2 = os_y * os_y + os_z * os_z

    def eval_pixel(ux: float, uy: float, aa_px: float) -> tuple[float, float, float, float]:
        inv_dl = 1.0 / math.sqrt(ux * ux + uy * uy + focal * focal)
        dx = ux * inv_dl
        dy = uy * inv_dl
        dz = -focal * inv_dl

        dlx = dx * ex_x + dy * ex_y
        dly = dx * ey_x + dy * ey_y + dz * ey_z
        dlz = dx * ez_x + dy * ez_y + dz * ez_z

        if abs(dly) > 1e-5:
            t_pl = -o_ly / dly
            th = math.atan2(o_lz + t_pl * dlz, o_lx + t_pl * dlx)
        else:
            th = 0.0

        for _ in range(2):
            ct = math.cos(th)
            st = math.sin(th)
            cx_l = torus_r_maj * ct
            cz_l = torus_r_maj * st
            vx = cx_l - o_lx
            vy = -o_ly
            vz = cz_l - o_lz
            t_c = vx * dlx + vy * dly + vz * dlz
            rx_ = t_c * dlx - vx
            ry_ = t_c * dly - vy
            rz_ = t_c * dlz - vz
            tx_ = -torus_r_maj * st
            tz_ = torus_r_maj * ct
            cp_d = tx_ * dlx + tz_ * dlz
            px_ = tx_ - cp_d * dlx
            py_ = -cp_d * dly
            pz_ = tz_ - cp_d * dlz
            dth = (rx_ * px_ + ry_ * py_ + rz_ * pz_) / (
                px_ * px_ + py_ * py_ + pz_ * pz_ + 1e-6
            )
            if dth > 0.35:
                dth = 0.35
            elif dth < -0.35:
                dth = -0.35
            th += dth

        ct = math.cos(th)
        st = math.sin(th)
        cx_l = torus_r_maj * ct
        cz_l = torus_r_maj * st
        vx = cx_l - o_lx
        vy = -o_ly
        vz = cz_l - o_lz
        t_c = vx * dlx + vy * dly + vz * dlz
        rx_ = t_c * dlx - vx
        ry_ = t_c * dly - vy
        rz_ = t_c * dlz - vz
        dist_3d = math.sqrt(rx_ * rx_ + ry_ * ry_ + rz_ * rz_)
        r_loc = torus_r_min + torus_r_crescent * st
        sc_ring = focal / max(0.15, t_c)
        dr_2d = (dist_3d - r_loc) * sc_ring
        z_ring = cz_l * sp

        b_s = os_y * dy + os_z * dz
        disc = b_s * b_s - (os_len2 - r2_s)
        if disc > 0.0:
            t_s = -b_s - math.sqrt(disc)
            hx = t_s * dx
            hy = os_y + t_s * dy
            hz = os_z + t_s * dz
            ly_s = hy * cxp + hz * sxp
            lz_s = -hy * sxp + hz * cxp
            lx_s = hx
            rho_xy = math.hypot(lx_s, ly_s)
            if rho_xy > 1e-6:
                ang_s = math.acos(max(-1.0, min(1.0, lz_s / sphere_r)))
                g_scale = ang_s / rho_xy
                sx_ = lx_s * g_scale
                sy_ = ly_s * g_scale
            else:
                sx_ = 0.0
                sy_ = 0.0
            dx_sph = x_fn(sx_, sy_)
            sc_x = (sphere_r * focal) / max(0.15, t_s)
            foreshort = max(0.28, hz / sphere_r)
            dx_2d = dx_sph * sc_x * foreshort
        else:
            dx_2d = 10.0

        ax = max(0.0, min(1.0, 0.5 - dx_2d / aa_px))
        ar = max(0.0, min(1.0, 0.5 - dr_2d / aa_px))
        if z_ring > 0.12:
            cut_x = max(0.0, min(1.0, 0.5 - (dr_2d - gap_2d) / aa_px))
            return ax * (1.0 - cut_x), ar, ar, 0.0
        cut_r = max(0.0, min(1.0, 0.5 - (dx_2d - gap_2d) / aa_px))
        return ax, ar * (1.0 - cut_r), 0.0, ar * (1.0 - cut_r)

    c_inv = 1.0 / 48.0
    bxmin = bymin = 1e9
    bxmax = bymax = -1e9
    for y in range(96):
        uy = (y - 48.0) * c_inv
        for x in range(96):
            ux = (x - 48.0) * c_inv
            vx_, vr_, _, _ = eval_pixel(ux, uy, 0.03)
            if vx_ > 0.5 or vr_ > 0.5:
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
    half_y = 0.5 * (bymax - bymin)
    zoom = min(0.992, 0.78 / max(0.01, max(half_x, half_y)))

    inv = 1.0 / (size / 2.0)
    aa_px = 1.6 * inv / zoom
    mx = [0.0] * (size * size)
    mr = [0.0] * (size * size)
    mr_front = [0.0] * (size * size)
    mr_back = [0.0] * (size * size)

    for y in range(size):
        py = (y - size / 2.0) * inv
        uy = py / zoom + pan_y
        yn = y * size
        for x in range(size):
            px = (x - size / 2.0) * inv
            ux = px / zoom + pan_x
            vx_, vr_, vrf_, vrb_ = eval_pixel(ux, uy, aa_px)
            mx[yn + x] = vx_
            mr[yn + x] = vr_
            mr_front[yn + x] = vrf_
            mr_back[yn + x] = vrb_

    bg = make_bg(size)
    img_x = colorize(chrome_lum(mx, size, inflate_px, ew, eh, env), *GREEN)
    img_r = colorize(chrome_lum(mr, size, inflate_px * 0.90, ew, eh, env), *SILVER)
    out = composite_with_glow(
        bg, img_r, mr_back, (16, 66, 24), size, glow_r=round(48 * size / 1024)
    )
    out = Image.composite(img_x, out, to_l(mx, size))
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
