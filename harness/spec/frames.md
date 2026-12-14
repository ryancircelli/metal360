<!-- SPDX-License-Identifier: 0BSD -->
# Frames tool: behaviour specification

This is the complete behaviour contract for `harness/frames.py` (video encoding from PNG captures and frame comparison),
written as a clean-room specification from what a Metal360 user needs.

metal360 games write frame captures as PNG files (the boot gate copies them to `<out>/captures/`). There is no raw
video format: the tool reads PNG folders and ordinary video files only.

## Command line

```
frames.py video FRAMES OUT.mp4 [--fps N]
frames.py compare TEST REF [--size N] [--max-mad M] [--fps N] [--json FILE]
```

`FRAMES`, `TEST` and `REF` are each a frame source: a folder of PNG files, or a video file (anything ffmpeg reads).
A folder's frames are its `*.png` files directly inside it (not in subfolders), in natural name order
(`shot2.png` before `shot10.png`). A video's frames are taken at `--fps` per second (default 2 for `compare`).

The only outside program is ffmpeg: `$FFMPEG` if set, else `ffmpeg` on `PATH`. Pure Python otherwise (3.9+).

## video

Encode the frames of `FRAMES` into `OUT.mp4`, one picture per frame at `--fps` (default 2), H.264, yuv420p, sizes
rounded down to even numbers (H.264 needs them even). The output folder is created if missing; an existing `OUT.mp4`
is replaced. Prints the frame count and the output path.

## compare

Find, for every frame of `TEST`, the frame of `REF` that looks most like it, and say whether each is close enough.

- Both sides are scaled to `--size` x `--size` pixels (default 32; aspect ratio ignored), RGB.
- Distance between two frames: mean absolute difference of their thumbnails over all pixels and channels, 0-255.
- A test frame's score is its distance to its best reference frame (smallest distance; the earliest reference frame
  wins a tie). The test frame passes when the score is at most `--max-mad` (default 12).
- Order is not required to match: a test frame may match any reference frame, and two test frames may match the same one.
- Prints one line per test frame: `<test name>  ->  <ref name>  mad <score with 2 decimals>  ok|FAIL`, then
  `compare: <passed>/<total> frames within mad <M>`. Frame names are file names for a folder and `frame<NNNNNN>`
  (1-based) for a video.
- `--json FILE` writes `{"size": N, "max_mad": M, "pass": bool, "frames": [{"test", "ref", "mad", "ok"}, ...]}`.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | done (`video`), or every test frame passed (`compare`) |
| 1 | `compare`: at least one test frame failed |
| 2 | setup error: bad arguments, a source that does not exist, a folder with no PNG, a video with no frames, no ffmpeg, ffmpeg failed |

## Self-test

`tests/harness/test_frames.py`: natural order, the matching and verdict rules on hand-made thumbnails (no ffmpeg), and,
when ffmpeg is on `PATH`, a real round trip: PNGs made with ffmpeg, a video from them, `compare` of the video against
the folder (pass), against a folder of other colours (fail, exit 1), and the setup errors.
