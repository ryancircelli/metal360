#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Frame captures: make a video of them, or compare them with reference frames. Contract: harness/spec/frames.md.

  frames.py video FRAMES OUT.mp4 [--fps N]
  frames.py compare TEST REF [--size N] [--max-mad M] [--fps N] [--json FILE]

A frame source is a folder of PNG files or a video file. Needs ffmpeg ($FFMPEG or PATH); no Python packages.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile


class SetupError(Exception):
    pass


def ffmpeg():
    exe = os.environ.get('FFMPEG') or shutil.which('ffmpeg')
    if not exe or not os.access(exe, os.X_OK):
        raise SetupError('ffmpeg not found (install it or set FFMPEG=/path/to/ffmpeg)')
    return exe


def natural(name):
    return [int(t) if t.isdigit() else t.lower() for t in re.split(r'(\d+)', name)]


def pngs(folder):
    names = sorted((n for n in os.listdir(folder) if n.lower().endswith('.png')
                    and os.path.isfile(os.path.join(folder, n))), key=natural)
    if not names:
        raise SetupError(f'no PNG files in {folder}')
    return names


def run_ffmpeg(args):
    p = subprocess.run([ffmpeg(), '-hide_banner', '-loglevel', 'error', '-nostdin'] + args, capture_output=True)
    if p.returncode:
        raise SetupError('ffmpeg failed: ' + p.stderr.decode(errors='replace').strip()[-500:])
    return p.stdout


def decode(source, vf, fps, tmp):
    """Run ffmpeg over a frame source with filter vf; returns (frame names, ffmpeg input args, filter)."""
    if not os.path.exists(source):
        raise SetupError(f'{source} does not exist')
    if os.path.isdir(source):
        names = pngs(source)
        seq = tempfile.mkdtemp(dir=tmp)
        for i, n in enumerate(names, 1):   # numbered links: ffmpeg's image sequence input wants a numeric pattern
            os.symlink(os.path.abspath(os.path.join(source, n)), os.path.join(seq, f'{i:06d}.png'))
        return names, ['-framerate', str(fps), '-i', os.path.join(seq, '%06d.png')], vf
    return None, ['-i', source], f'fps={fps},{vf}'


def thumbnails(source, size, fps, tmp):
    """[(name, bytes of size*size RGB)] for every frame of source."""
    names, inp, vf = decode(source, f'scale={size}:{size}:flags=area', fps, tmp)
    raw = run_ffmpeg(inp + ['-vf', vf, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'])
    step = size * size * 3
    frames = [raw[i:i + step] for i in range(0, len(raw) - step + 1, step)]
    if not frames:
        raise SetupError(f'no frames in {source}')
    if names is None:
        names = [f'frame{i:06d}' for i in range(1, len(frames) + 1)]
    return list(zip(names, frames))


def mad(a, b):
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def match(test, ref, max_mad):
    """Best reference frame for every test frame: [{"test", "ref", "mad", "ok"}]."""
    rows = []
    for tname, t in test:
        best = min(((mad(t, r), i) for i, (_, r) in enumerate(ref)))   # ties: the earliest reference frame
        score = round(best[0], 2)
        rows.append({'test': tname, 'ref': ref[best[1]][0], 'mad': score, 'ok': score <= max_mad})
    return rows


def cmd_video(a, tmp):
    names, inp, vf = decode(a.frames, 'scale=trunc(iw/2)*2:trunc(ih/2)*2', a.fps, tmp)
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    run_ffmpeg(['-y'] + inp + ['-vf', vf, '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-r', str(a.fps), a.out])
    count = len(names) if names else 'all'
    print(f'video: {count} frames -> {a.out}')
    return 0


def cmd_compare(a, tmp):
    rows = match(thumbnails(a.test, a.size, a.fps, tmp), thumbnails(a.ref, a.size, a.fps, tmp), a.max_mad)
    for r in rows:
        print(f"{r['test']}  ->  {r['ref']}  mad {r['mad']:.2f}  {'ok' if r['ok'] else 'FAIL'}")
    passed = sum(r['ok'] for r in rows)
    print(f'compare: {passed}/{len(rows)} frames within mad {a.max_mad:g}')
    if a.json:
        with open(a.json, 'w') as f:
            json.dump({'size': a.size, 'max_mad': a.max_mad, 'pass': passed == len(rows), 'frames': rows}, f, indent=1)
    return 0 if passed == len(rows) else 1


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    sub = ap.add_subparsers(dest='cmd', required=True)
    v = sub.add_parser('video', help='encode frames into an H.264 mp4')
    v.add_argument('frames')
    v.add_argument('out')
    v.add_argument('--fps', type=float, default=2)
    c = sub.add_parser('compare', help='match every test frame to its closest reference frame')
    c.add_argument('test')
    c.add_argument('ref')
    c.add_argument('--size', type=int, default=32)
    c.add_argument('--max-mad', type=float, default=12)
    c.add_argument('--fps', type=float, default=2)
    c.add_argument('--json')
    try:
        a = ap.parse_args(argv)
    except SystemExit as e:
        return 2 if e.code else 0
    if a.fps <= 0 or (a.cmd == 'compare' and a.size < 1):
        print('frames: --fps and --size must be positive', file=sys.stderr)
        return 2
    tmp = tempfile.mkdtemp(prefix='metal360-frames-')
    try:
        return (cmd_video if a.cmd == 'video' else cmd_compare)(a, tmp)
    except SetupError as e:
        print(f'frames: {e}', file=sys.stderr)
        return 2
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == '__main__':
    sys.exit(main())
