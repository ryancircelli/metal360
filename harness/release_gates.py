#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Game-backed release gates (docs/DESIGN.md section 8). Local only, owner's Mac, owner's dumps.

  release_gates.py TITLE --app APP [--dlc-dir DIR] [--build-record FILE] [--gates boot,gameplay,...] [--results DIR]
                         [--route-boot FILE] [--route-gameplay FILE] [--replay FILE --golden FILE]
                         [--analysis-a DIR --analysis-b DIR] [--no-runq] [--bless]

Each gate prints `gate <name>: pass|fail|skip - detail` and appends one evidence line to
<results>/<date>/<title>/evidence.txt: `<title> <gate> <status> <digest> <run id>`. The digest is the SHA-256 of the
gate's summary text; recordings, captures and logs stay in the run directory and never enter the repository.

Exit: 0 every requested gate passed (a skip is not a pass but does not fail), 1 a gate failed, 2 setup error."""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
ALL_GATES = ("build", "boot", "gameplay", "replay", "derivation", "dlc")
DEFAULT_RUNQ = Path.home() / "Games/Xbox360/bo2-build/runq/bin/runq"
GAMEPLAY_SECONDS = 300
FRAME_P99_BUDGET_MS = 100.0   # a gameplay run whose p99 frame time is worse than this fails the budget


@dataclass
class GateResult:
    gate: str
    status: str          # pass | fail | skip
    detail: str
    summary: str = ""    # text hashed into the evidence digest
    run_dir: str = ""
    extra: dict = field(default_factory=dict)

    @property
    def digest(self) -> str:
        return hashlib.sha256((self.summary or self.detail).encode()).hexdigest()


# ---------------------------------------------------------------- pure checks (unit tested in CI, no game)

def check_build_record(rec: dict) -> list[str]:
    """Problems that stop a build record from backing a release gate (DESIGN.md sections 4 and 10)."""
    bad = []
    if rec.get("unpinned_sdk"):
        bad.append("built against an unpinned SDK (--sdk-dir)")
    if rec.get("unoptimised"):
        bad.append("built with --unoptimised")
    for key in ("sdk", "metal360"):
        if not rec.get(key):
            bad.append(f"record has no '{key}'")
    for p in rec.get("packages", []):
        if not p.get("name") or len(p.get("sha256", "")) != 64:
            bad.append(f"package entry without a name and a 64-hex sha256: {p}")
    return bad


def digest_captures(captures: Path) -> dict[str, str]:
    """name -> sha256 of every PNG under captures, in sorted order."""
    out = {}
    for f in sorted(captures.rglob("*.png")):
        out[str(f.relative_to(captures))] = hashlib.sha256(f.read_bytes()).hexdigest()
    return out


def combined_digest(per_file: dict[str, str]) -> str:
    h = hashlib.sha256()
    for name, d in per_file.items():
        h.update(f"{name} {d}\n".encode())
    return h.hexdigest()


def compare_digests(a: dict[str, str], b: dict[str, str]) -> list[str]:
    diffs = []
    for name in sorted(set(a) | set(b)):
        if name not in a or name not in b:
            diffs.append(f"{name}: only in {'second' if name in b else 'first'} run")
        elif a[name] != b[name]:
            diffs.append(f"{name}: frame differs")
    return diffs


def check_analysis(a: Path, b: Path) -> list[str]:
    """Derivation gate: byte-identical analysis/*.json in both dirs and every status 'derived'."""
    probs = []
    names_a = {p.name for p in a.glob("*.json")}
    names_b = {p.name for p in b.glob("*.json")}
    if not names_a:
        return [f"no analysis/*.json in {a}"]
    for n in sorted(names_a ^ names_b):
        probs.append(f"{n}: present in only one build")
    for n in sorted(names_a & names_b):
        ba, bb = (a / n).read_bytes(), (b / n).read_bytes()
        if ba != bb:
            probs.append(f"{n}: differs between the two builds")
        try:
            st = json.loads(ba).get("status")
        except json.JSONDecodeError:
            probs.append(f"{n}: not valid JSON")
            continue
        if st != "derived":
            probs.append(f"{n}: status is {st!r}, not 'derived'")
    return probs


def check_dlc(record: dict, log_text: str) -> list[str]:
    """Every DLC package the build record lists must appear in the game log (content manager enumeration)."""
    pk = [p for p in record.get("packages", []) if p.get("kind", "dlc") == "dlc"]
    if not pk:
        return ["build record lists no DLC package"]
    return [f"package {p['name']} not enumerated in the game log" for p in pk if p["name"] not in log_text]


def frame_budget(summary_json: Path, p99_ms: float = FRAME_P99_BUDGET_MS) -> list[str]:
    try:
        s = json.loads(summary_json.read_text())["summary"]
    except (OSError, KeyError, json.JSONDecodeError) as e:
        return [f"no usable perf summary ({e})"]
    return [f"p99 frame time {s['ft_p99']:.1f} ms is over the {p99_ms:.0f} ms budget"] if s["ft_p99"] > p99_ms else []


# ---------------------------------------------------------------- runners

def boot_gate_cmd(app: Path, route: Path, out: Path, extra_env: dict | None = None) -> list[str]:
    cmd = [sys.executable, "-I", str(HERE / "boot_gate.py"), "--app", str(app), "--route", str(route), "--out", str(out)]
    if extra_env and extra_env.get("exe"):
        cmd[cmd.index("--app"):cmd.index("--app") + 2] = ["--exe", extra_env["exe"]]
    for g in (extra_env or {}).get("game_args", []):
        cmd.append("--game-arg=" + g)
    return cmd


def run_boot(cmd: list[str], out: Path, name: str, use_runq: bool, env: dict) -> int:
    """Run the boot gate directly, or through runq (default class), waiting for its exit code."""
    if not use_runq:
        return subprocess.run(cmd, env={**os.environ, **env}).returncode
    runq = os.environ.get("RUNQ", str(DEFAULT_RUNQ))
    envs = [x for k, v in env.items() for x in ("--env", f"{k}={v}")]
    r = subprocess.run([runq, "submit", "--name", name, "--out", str(out / "runq"), "--wait", *envs, "--", *cmd])
    return r.returncode


def _write_route(path: Path, duration: int, extra: dict[str, str] | None = None, base: Path | None = None) -> Path:
    lines = ["# SPDX-License-Identifier: 0BSD", f"duration_s = {duration}"]
    if base and base.is_file():
        lines += [l for l in base.read_text().splitlines() if not l.strip().startswith("duration_s")]
    lines += [f"{k} = {v}" for k, v in (extra or {}).items()]
    path.write_text("\n".join(lines) + "\n")
    return path


def gate_build(a, work: Path) -> GateResult:
    if not a.build_record:
        return GateResult("build", "skip", "no --build-record: app was not built by metal360 build")
    rec = json.loads(Path(a.build_record).read_text())
    bad = check_build_record(rec)
    return GateResult("build", "fail" if bad else "pass", "; ".join(bad) or "build record ok",
                      summary=json.dumps(rec, sort_keys=True))


def _boot_like(a, work: Path, gate: str, route: Path, duration_env: dict) -> tuple[int, Path]:
    out = work / gate
    out.mkdir(parents=True, exist_ok=True)
    rc = run_boot(boot_gate_cmd(Path(a.app or a.exe), route, out / "run", {"exe": a.exe, "game_args": a.game_arg}), out, f"harness-{a.title}-{gate}", not a.no_runq, duration_env)
    return rc, out / "run"


def gate_boot(a, work: Path) -> GateResult:
    route = Path(a.route_boot) if a.route_boot else HERE / "routes" / "smoke.route"
    rc, run = _boot_like(a, work, "boot", route, {})
    s = (run / "summary.txt")
    ok = rc == 0 and s.is_file()
    return GateResult("boot", "pass" if ok else "fail", f"boot gate exit {rc}",
                      summary=s.read_text() if s.is_file() else f"exit {rc}", run_dir=str(run))


def gate_gameplay(a, work: Path) -> GateResult:
    if not a.route_gameplay:
        return GateResult("gameplay", "skip", "no --route-gameplay (the scripted route that reaches gameplay)")
    route = _write_route(work / "gameplay.route", GAMEPLAY_SECONDS, base=Path(a.route_gameplay))
    rc, run = _boot_like(a, work, "gameplay", route, {})
    probs = [] if rc == 0 else [f"boot gate exit {rc}"]
    probs += frame_budget(run / "summary.json") if rc == 0 else []
    s = run / "summary.txt"
    return GateResult("gameplay", "fail" if probs else "pass", "; ".join(probs) or f"{GAMEPLAY_SECONDS} s without a crash",
                      summary=s.read_text() if s.is_file() else "; ".join(probs), run_dir=str(run))


def gate_replay(a, work: Path) -> GateResult:
    if not a.replay:
        return GateResult("replay", "skip", "no --replay input file")
    route = _write_route(work / "replay.route", int(a.replay_seconds),
                         {"CAPTURE_EVERY_S": "5", "HID_VIRTUAL_PAD_SCRIPT": str(Path(a.replay).resolve())})
    digests = []
    for n in (1, 2):
        rc, run = _boot_like(a, work, f"replay{n}", route, {})
        if rc != 0:
            return GateResult("replay", "fail", f"run {n}: boot gate exit {rc}", run_dir=str(run))
        digests.append(digest_captures(run / "captures"))
    if not digests[0]:
        return GateResult("replay", "fail", "run produced no capture frames to hash")
    probs = compare_digests(*digests)
    whole = combined_digest(digests[0])
    golden = Path(a.golden) if a.golden else None
    if golden and golden.is_file():
        if golden.read_text().strip() != whole:
            probs.append("frame digest differs from the stored golden digest")
    elif golden and a.bless:
        golden.write_text(whole + "\n")
    else:
        probs.append("no golden digest (give --golden FILE, and --bless to create it)")
    return GateResult("replay", "fail" if probs else "pass", "; ".join(probs[:5]) or "two runs identical and match golden",
                      summary=f"frames {len(digests[0])} digest {whole}", run_dir=str(work))


def gate_derivation(a, work: Path) -> GateResult:
    if not (a.analysis_a and a.analysis_b):
        return GateResult("derivation", "skip", "needs --analysis-a and --analysis-b (analysis/ dirs of two clean builds)")
    probs = check_analysis(Path(a.analysis_a), Path(a.analysis_b))
    files = sorted(Path(a.analysis_a).glob("*.json"))
    summ = "\n".join(f"{f.name} {hashlib.sha256(f.read_bytes()).hexdigest()}" for f in files)
    return GateResult("derivation", "fail" if probs else "pass", "; ".join(probs[:5]) or f"{len(files)} analyses identical, all derived", summary=summ)


def gate_dlc(a, work: Path) -> GateResult:
    if not a.build_record:
        return GateResult("dlc", "skip", "no --build-record")
    rec = json.loads(Path(a.build_record).read_text())
    if not any(p.get("kind", "dlc") == "dlc" for p in rec.get("packages", [])):
        return GateResult("dlc", "skip", "build record has no DLC package")
    route = _write_route(work / "dlc.route", 60)
    rc, run = _boot_like(a, work, "dlc", route, {})
    if rc != 0:
        return GateResult("dlc", "fail", f"boot gate exit {rc}", run_dir=str(run))
    log = (run / "game.log").read_text(errors="replace") if (run / "game.log").is_file() else ""
    probs = check_dlc(rec, log)
    return GateResult("dlc", "fail" if probs else "pass", "; ".join(probs[:5]) or "every DLC package enumerated",
                      summary="\n".join(sorted(p["name"] + " " + p["sha256"] for p in rec["packages"])), run_dir=str(run))


GATES = {"build": gate_build, "boot": gate_boot, "gameplay": gate_gameplay, "replay": gate_replay,
         "derivation": gate_derivation, "dlc": gate_dlc}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="release_gates.py", description=__doc__.splitlines()[0])
    ap.add_argument("title")
    ap.add_argument("--app")
    ap.add_argument("--gates", default=",".join(ALL_GATES))
    ap.add_argument("--results", default=os.environ.get("METAL360_RESULTS", str(Path.home() / "metal360-results")))
    ap.add_argument("--build-record")
    ap.add_argument("--route-boot")
    ap.add_argument("--route-gameplay")
    ap.add_argument("--replay")
    ap.add_argument("--replay-seconds", default="60")
    ap.add_argument("--golden")
    ap.add_argument("--bless", action="store_true")
    ap.add_argument("--analysis-a")
    ap.add_argument("--analysis-b")
    ap.add_argument("--exe", help="run this bare executable instead of the app bundle")
    ap.add_argument("--game-arg", action="append", default=[])
    ap.add_argument("--no-runq", action="store_true")
    a = ap.parse_args(argv)
    gates = [g for g in a.gates.split(",") if g]
    unknown = [g for g in gates if g not in GATES]
    if unknown or (not (a.app or a.exe) and any(g in gates for g in ("boot", "gameplay", "replay", "dlc"))):
        print(f"release_gates: unknown gate {unknown} or --app missing", file=sys.stderr)
        return 2
    if sys.platform != "darwin" and not a.no_runq:
        print("release_gates: game-backed gates run on macOS only", file=sys.stderr)
        return 2
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    outdir = Path(a.results) / dt.date.today().isoformat() / a.title
    work = outdir / stamp
    work.mkdir(parents=True, exist_ok=True)
    failed = 0
    for g in gates:
        r = GATES[g](a, work)
        print(f"gate {r.gate}: {r.status} - {r.detail}")
        with (outdir / "evidence.txt").open("a") as f:
            f.write(f"{a.title} {r.gate} {r.status} {r.digest} {stamp}\n")
        failed += r.status == "fail"
    print(f"evidence: {outdir / 'evidence.txt'}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
