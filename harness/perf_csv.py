# SPDX-License-Identifier: 0BSD
"""Convert the SDK's per-frame event CSV into metal360's perf log."""
import csv
import glob
import os


def convert(csv_path, tsv_path, route="", players=1, window=None):
    """window (start_ms, end_ms) on the csv clock keeps only those frames (BO2: match line to route end)."""
    submit, wait, cpu, compile_ms, gpu_intervals = {}, {}, {}, {}, {}
    with open(csv_path, newline="") as f:
        for row in csv.DictReader(f):
            try:
                fid, t = int(row["frame_id"]), int(row["time_us"])
                dur = int(row["duration_us"])
            except (KeyError, ValueError, TypeError):
                continue
            if row["event"] == "guest_swap":
                submit[fid] = t
            elif row["event"] in ("drawable_wait", "frame_slot_wait"):
                wait[fid] = wait.get(fid, 0) + dur
            elif row["event"] == "cpu_frame_us":
                cpu[fid] = dur
            elif row["event"] == "shader_compile_us":
                compile_ms[fid] = dur
            elif row["event"] == "gpu_cb" and dur:
                gpu_intervals.setdefault(fid, []).append((t, t + dur))
    frames = sorted(submit)
    if window:
        frames = [f for f in frames if window[0] <= submit[f] / 1000.0 <= window[1]]
    if not frames:
        return 0
    with open(tsv_path, "w") as o:
        o.write("# metal360perf 2\n# source\tsdk perf_log_csv\n")
        o.write(f"# window\t{'match line to route end' if window else 'whole session'}\n")
        o.write(f"# players\t{players}\n# route\t{route}\n")
        o.write("frame\tt_ms\tframe_ms\tcpu_ms\tgpu_ms\tpresent_wait_ms\tcompile_ms\tdraws\n")
        prev = None
        for fid in frames:
            t = submit[fid] / 1000.0
            fm = "-" if prev is None else f"{t - prev:.3f}"
            stage_fid = fid - 1
            spans = sorted(gpu_intervals.get(stage_fid, []))
            gpu_us = 0
            if spans:
                left, right = spans[0]
                for start, end in spans[1:]:
                    if start <= right:
                        right = max(right, end)
                    else:
                        gpu_us += right - left
                        left, right = start, end
                gpu_us += right - left
            o.write(f"{fid}\t{t:.3f}\t{fm}\t{cpu.get(stage_fid, 0) / 1000.0:.3f}\t{gpu_us / 1000.0:.3f}\t{wait.get(stage_fid, 0) / 1000.0:.3f}\t{compile_ms.get(stage_fid, 0) / 1000.0:.3f}\t1\n")
            prev = t
        o.write(f"# end\tframes={len(frames)}\tduration_ms={submit[frames[-1]] / 1000.0:.1f}\n")
    return len(frames)


def newest_csv(dirs, since):
    """Newest frames-*.csv under any of dirs modified at or after `since` (epoch seconds)."""
    c = [p for d in dirs for p in glob.glob(os.path.join(d, "frames-*.csv")) if os.path.getmtime(p) >= since]
    return max(c, key=os.path.getmtime) if c else None
