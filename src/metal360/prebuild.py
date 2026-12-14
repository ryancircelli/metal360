# SPDX-License-Identifier: 0BSD
"""Stage 8b: shader prebuild. Runs the packed app once, headless, over the game's stored shader set and packs what
that run compiled, so the first match of a new install compiles no shaders.

The run starts on an empty support folder whose shader storage is the shader set (<TITLE>.xsh + <TITLE>.metal.xpso:
the shader and pipeline lists a played profile keeps in cache/shaders/shareable). The engine's headless shader
preparation (metal_shader_prep) warms every stored pipeline without starting the game, and metal_shader_prebuild_out
writes the translated shader libraries and this Mac's binary archives. Both go into Contents/Resources:
  shader_prebuild/  read by the engine on first launch (staged into the cache, keyed by the engine's ABI tag and
                    the prebuild's content id, so a stale prebuild is never used)
  shader_seed/      the shader set itself: its pipelines are created in the background at startup.
Everything here is derived from the player's own game; it stays in the app on this Mac.
"""
from __future__ import annotations

import json
import os
import signal
import shutil
import subprocess
import time
from pathlib import Path

from . import bundle

PREP_TIMEOUT_S = 1500
RUNQ_PREP_TIMEOUT_S = 600   # alone on the machine it takes 2-5 min


def default_shader_set(support_name: str) -> Path | None:
    """The shader set a played profile keeps; None when there is none."""
    d = Path.home() / "Library" / "Application Support" / support_name / "cache" / "shaders" / "shareable"
    return d if _set_files(d) else None


# Where an app ships its set: metal360 apps (stage 8b), and the older fork-built apps (plug-in, then the
# MacOS/runtime folders the fork launcher also read).
APP_SET_DIRS = ("Contents/Resources/shader_seed",
                "Contents/PlugIns/ShaderLibrary.bundle/Contents/Resources/runtime/shader_seed",
                "Contents/MacOS/shader_seed", "Contents/Resources/runtime/shader_seed")


def app_set_dirs(app: Path) -> list[Path]:
    """Every distinct folder of app that holds a set (a fork app can ship one in more than one place)."""
    seen, out = set(), []
    for d in APP_SET_DIRS:
        if _set_files(app / d) and (real := (app / d).resolve()) not in seen:
            seen.add(real)
            out.append(app / d)
    return out


def same_format(a: tuple[Path, Path], b: tuple[Path, Path]) -> bool:
    """Same title (file name) and the same header words, so merge_sets keeps both."""
    return a[0].name == b[0].name and all(
        x.read_bytes()[:HEADER[e]] == y.read_bytes()[:HEADER[e]] for x, y, e in zip(a, b, HEADER))
HEADER = {".xsh": 8, ".metal.xpso": 12}  # magic + version words; the records follow
# The engine's headers (shader_storage.h, metal_pipeline_cache.h): magic, then the format version big endian. Record
# sizes are per format version: a set in a version not listed here cannot be split, so it is not valid (review 12-08d).
MAGIC = {".xsh": b"XESH", ".metal.xpso": b"XEPSXMTL"}
XSH_VERSIONS = {0x20201219}
XPSO_RECORD = {0x20260530: 120}  # MetalPipelineStoredDescription: 8-byte hash + 112-byte description


def set_dir(source: Path) -> Path:
    """A shader set folder, or an app whose shipped set is used."""
    if source.suffix == ".app":
        return next((source / d for d in APP_SET_DIRS if _set_files(source / d)), source / APP_SET_DIRS[0])
    return source


def merge_sets(sources: list[Path], to: Path) -> tuple[Path, Path] | None:
    """Writes the union of the sources' sets (one title) into to. Records are appended after the first source's
    header; the engine drops repeated records when it loads the lists. A source whose headers differ from the
    first one's (another format version), whose title differs or whose header is unknown is left out with a message;
    a record cut short at a file's end is dropped with a message, never joined to the next source's. Repeated records are
    written once, so a list merged again and again (every build + install) does not grow (review 12-08)."""
    found = []
    for src in sources:
        files = _set_files(set_dir(src))
        if not files:
            continue
        datas = [f.read_bytes() for f in files]
        try:
            whole = [records(d, e, partial_ok=True) for d, e in zip(datas, HEADER)]
        except ValueError as x:
            print(f"stage 8b: shader set in {src} left out ({x})")
            continue
        for f, d, w, e in zip(files, datas, whole, HEADER):
            if HEADER[e] + sum(map(len, w)) != len(d):
                print(f"stage 8b: {f}: dropped a record cut short at its end ({len(d) - HEADER[e] - sum(map(len, w))} bytes)")
        found.append((src, files, datas, whole))
    if not found:
        return None
    to.mkdir(parents=True, exist_ok=True)
    first = found[0][1]
    out = (to / first[0].name, to / first[1].name)
    heads = [d[:HEADER[e]] for d, e in zip(found[0][2], HEADER)]
    bodies: list[dict[bytes, None]] = [{}, {}]   # ordered set: first appearance wins
    for src, files, datas, whole in found:
        if files[0].name != first[0].name or any(d[:HEADER[e]] != h for d, e, h in zip(datas, HEADER, heads)):
            print(f"stage 8b: shader set in {src} left out (other title or format version)")
            continue
        for b, w in zip(bodies, whole):
            b.update(dict.fromkeys(w))
    for f, h, b in zip(out, heads, bodies):
        f.write_bytes(h + b"".join(b))
    return out


def records(data: bytes, ext: str, partial_ok: bool = False) -> list[bytes]:
    """The records after a set file's header: .xsh records are a 12-byte head (hash, dword count in the low 31 bits)
    plus the ucode, .metal.xpso records have their format version's size. ValueError for an unknown header, and for a
    last record cut short unless partial_ok, which drops it (the engine stops reading there and truncates the file)."""
    head, body = data[:HEADER[ext]], data[HEADER[ext]:]
    version = int.from_bytes(head[-4:], "big")
    if len(head) < HEADER[ext] or not head.startswith(MAGIC[ext]) or \
            version not in (XPSO_RECORD if ext == ".metal.xpso" else XSH_VERSIONS):
        raise ValueError(f"unknown {ext} header {head.hex()}")
    out, i = [], 0
    while i < len(body):
        if ext == ".metal.xpso":
            n = XPSO_RECORD[version]
        elif i + 12 <= len(body):
            n = 12 + 4 * (int.from_bytes(body[i + 8:i + 12], "little") & 0x7FFFFFFF)
        else:
            break
        if i + n > len(body):
            break
        out.append(body[i:i + n])
        i += n
    if i != len(body) and not partial_ok:
        raise ValueError(f"{ext} record cut short at byte {HEADER[ext] + i} of {len(data)}")
    return out


def contains(big: tuple[Path, Path], small: tuple[Path, Path]) -> bool:
    """Every record of the set small is in the set big (any order, repeats ignored); False when either is malformed."""
    try:
        return all(set(records(s.read_bytes(), e)) <= set(records(b.read_bytes(), e)) for b, s, e in zip(big, small, HEADER))
    except ValueError:
        return False


def check_set(files: tuple[Path, Path]) -> str:
    """'' when both files of a set have a known header and split into whole records, else why not."""
    try:
        for f, e in zip(files, HEADER):
            records(f.read_bytes(), e)
    except ValueError as x:
        return str(x)
    return ""


def _set_files(d: Path | None) -> tuple[Path, Path] | None:
    if not d or not d.is_dir():
        return None
    for xsh in sorted(d.glob("*.xsh")):
        xpso = d / f"{xsh.stem}.metal.xpso"
        if xpso.is_file():
            return xsh, xpso
    return None


def _env(key: str, value: str) -> dict:
    # v0.11 reads REX_<canonical name>; the Metal plugin's own lookup reads REX_METAL_*.
    return {f"REX_GPU_{key}": value, f"REX_{key}": value}


def _runq() -> str | None:
    env = os.environ.get("RUNQ")
    if env:
        return env if Path(env).is_file() else None
    return shutil.which("runq")


def _prep_via_runq(runq: str, exe: Path, env: dict[str, str], out: Path,
                   forward: dict[str, str] | None = None) -> int | None:
    """Queue the prep as a runq SOLO job: on a shared Mac other solo jobs freeze plain processes (1206: 39 min).
    The daemon starts the job from its own environment, so forward (the prep's own settings) goes along in full;
    without it, only what differs from this process's environment does. 0 only when runq's verdict is a pass too."""
    cmd = [runq, "submit", "--class", "perf", "--solo", "--timing", "--name", "stage8b-prep",
           "--out", str(out), "--timeout", str(RUNQ_PREP_TIMEOUT_S), "--wait"]
    for k, v in (forward if forward is not None else {k: v for k, v in env.items() if os.environ.get(k) != v}).items():
        cmd += ["--env", f"{k}={v}"]
    verdict = subprocess.run(cmd + ["--", str(exe)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL).returncode
    code = out / ".runq_exit"
    rc = int(code.read_text().strip() or -1) if code.is_file() else None
    return verdict if rc == 0 and verdict else rc   # an invalid job's wrapper can still exit 0


def _run_prep(exe: Path, env: dict[str, str], runq_out: Path | None = None,
              forward: dict[str, str] | None = None) -> int | None:
    """Run the launcher in its own process group so a timeout also stops its game child."""
    runq = _runq()
    if runq and runq_out and not os.environ.get("RUNQ_JOB"):
        return _prep_via_runq(runq, exe, env, runq_out, forward)
    proc = subprocess.Popen([str(exe)], env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            start_new_session=True)
    try:
        return proc.wait(timeout=PREP_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
        return None


def _pack_staged(app: Path, staged: Path) -> None:
    """Sign a private app copy before swapping it into the requested path."""
    backup = app.with_name(f".{app.name}.prebuild-backup-{os.getpid()}")
    if backup.exists():
        shutil.rmtree(backup)
    os.replace(app, backup)
    try:
        os.replace(staged, app)
    except BaseException:
        os.replace(backup, app)
        raise
    shutil.rmtree(backup)


def run(app: Path, work: Path, sources: list[Path], sign: str, name: str) -> bool:
    """Prepares and packs the prebuild from the union of the sources' sets (folders or apps) into app. False (and
    the app unchanged) when the run fails."""
    prep = work / "shader-prep"
    shutil.rmtree(prep, ignore_errors=True)
    files = merge_sets(sources, prep / "set")
    if not files:
        print(f"stage 8b: no shader set in {', '.join(map(str, sources))}; shader prebuild skipped")
        return False
    xsh, xpso = files
    shader_set = ", ".join(map(str, sources))
    support, logs, out = prep / "support", prep / "logs", prep / "shader_prebuild"
    storage = support / "cache" / "shaders" / "shareable"
    for d in (storage, logs):
        d.mkdir(parents=True)
    for f in (xsh, xpso):
        shutil.copy2(f, storage / f.name)
    info = bundle.plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
    status = prep / "status.json"
    prep_env = dict(REX_HEADLESS="true", REX_APU_MUTE="true", REX_UI_SDL_START_MINIMIZED="true",
                    REX_APP_USER_ROOT=str(support), REX_LOG_FILE_NAME=str(logs / "game.log"),
                    METAL360_SUPPORT_DIR=str(support), METAL360_LOG_DIR=str(logs), METAL360_NO_DIALOG="1")
    prep_env.update(_env("METAL_SHADER_PREP", str(status)))
    prep_env.update(_env("METAL_SHADER_PREBUILD", "off"))   # never read an older prebuild into the new one
    prep_env.update(_env("METAL_SHADER_SEED", "off"))        # the set is the storage already
    prep_env.update(_env("METAL_SHADER_PREBUILD_OUT", str(out)))
    data_var = info.get("Metal360DataEnv")   # the prep support folder has no data_path.txt: the caller's override counts
    if data_var and os.environ.get(data_var):
        prep_env[data_var] = os.environ[data_var]
    env = dict(os.environ, **prep_env)
    exe = app / "Contents" / "MacOS" / info["CFBundleExecutable"]
    print(f"stage 8b: preparing shaders from {shader_set} (headless, up to {PREP_TIMEOUT_S // 60} min)")
    start = time.monotonic()
    rc = _run_prep(exe, env, prep / "runq", prep_env)
    result = json.loads(status.read_text()) if status.is_file() else {}
    # a run that compiled no pipeline ended early (stored_pipelines is always 0 here) (engine d53115c5 did); never ship that as a prebuild
    ok = (rc == 0 and result.get("done") and result.get("ok") and (out / "index.tsv").is_file()
          and result.get("pipelines_compiled", 1) > 0)
    if not ok:
        print(f"stage 8b: shader prebuild failed (exit {rc}, status {result.get('phase', 'none')}); "
              f"the app ships without it (logs: {logs})")
        return False
    staged = app.with_name(f".{app.stem}.prebuild-{os.getpid()}.app")
    try:
        bundle.run(["/bin/cp", "-cR", app, staged])
    except Exception:
        shutil.rmtree(staged, ignore_errors=True)
        raise
    res = staged / "Contents" / "Resources"
    for src, dst in ((out, res / "shader_prebuild"), (None, res / "shader_seed")):
        shutil.rmtree(dst, ignore_errors=True)
        if src:
            shutil.copytree(src, dst)
        else:
            dst.mkdir()
            for f in (xsh, xpso):
                shutil.copy2(f, dst / f.name)
    try:
        bundle.sign_all(staged, sign, name)
        bundle.run(["codesign", "--verify", "--deep", "--strict", staged])
        _pack_staged(app, staged)
    finally:
        shutil.rmtree(staged, ignore_errors=True)
    n = sum(1 for _ in (app / "Contents" / "Resources" / "shader_prebuild").glob("*.metallib"))
    print(f"stage 8b: shader prebuild packed: {n} shader libraries in {time.monotonic() - start:.0f} s "
          f"({result.get('pipelines_compiled', '?')} pipelines)")
    return True
