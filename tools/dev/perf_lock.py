#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Exclusive flock-based runner for measured performance jobs.

Replaces daemon-managed solo scheduling once hidden-window mode and temp
support folders isolate correctness runs. Acquires an exclusive flock, checks
macOS power mode read-only if requested, runs one command in its own process
group with timeout/signal cleanup, and writes a compact result.json.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time

DEFAULT_LOCK = os.path.expanduser(os.environ.get('METAL360_PERF_LOCK', '~/.cache/metal360/perf.lock'))
POWER_MODES = {'0': 'auto', '1': 'low', '2': 'high'}
EXIT_TIMEOUT = 124
EXIT_LOCK_OR_PREFLIGHT = 125


class _Interrupted(BaseException):
    def __init__(self, signum: int):
        self.signum = signum


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def read_lock_meta(path: Path) -> dict | None:
    try:
        raw = path.read_text().strip()
        return json.loads(raw) if raw else None
    except (OSError, ValueError):
        return None


def read_power_mode() -> str:
    """Read-only macOS power mode query; never changes system power settings."""
    if sys.platform != 'darwin':
        return 'unsupported'
    try:
        out = subprocess.run(['pmset', '-g'], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return 'unknown'
    m = re.search(r'^\s*powermode\s+(\d+)\b', out, re.MULTILINE)
    if m:
        return POWER_MODES.get(m.group(1), m.group(1))
    m = re.search(r'^\s*lowpowermode\s+(\d+)\b', out, re.MULTILINE)
    return ('low' if m.group(1) == '1' else 'auto') if m else 'unknown'


def _loadavg() -> list[float] | None:
    try:
        return [round(x, 3) for x in os.getloadavg()]
    except OSError:
        return None


def acquire_lock(lock_path: Path, timeout: float | None, cmd: list[str]) -> tuple[int, dict | None]:
    """Acquire exclusive flock on lock_path; returns (fd, stale_holder_diag)."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o644)
    deadline = None if timeout is None else time.monotonic() + max(0.0, timeout)
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if deadline is not None and time.monotonic() >= deadline:
                holder = read_lock_meta(lock_path)
                os.close(fd)
                info = f' (held by pid={holder.get("pid")} cmd={holder.get("cmd")})' if holder else ''
                raise TimeoutError(f'perf_lock: timed out waiting for {lock_path}{info}')
            time.sleep(0.05)
    prev = read_lock_meta(lock_path)
    stale = ({**prev, 'pid_alive': _pid_alive(prev['pid'])}
             if isinstance(prev, dict) and isinstance(prev.get('pid'), int) and prev['pid'] != os.getpid() else None)
    meta = {'pid': os.getpid(), 'host': socket.gethostname(), 'started': time.time(), 'cmd': cmd}
    os.ftruncate(fd, 0)
    os.lseek(fd, 0, os.SEEK_SET)
    os.write(fd, (json.dumps(meta) + '\n').encode())
    os.fsync(fd)
    return fd, stale


def _terminate_pg(proc: subprocess.Popen, grace_s: float = 3.0) -> None:
    if proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=grace_s)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


def run_locked(cmd: list[str], *, lock_path: Path, lock_timeout: float | None = None,
               timeout: float | None = None, result_path: Path | None = None,
               require_power_mode: str | None = None, env: dict[str, str] | None = None,
               grace_s: float = 3.0) -> tuple[int, dict]:
    """Run cmd exclusively under lock_path and return (exit_code, result_dict)."""
    run_env = os.environ.copy() if env is None else dict(env)
    power_mode = read_power_mode()
    if require_power_mode:
        want = POWER_MODES.get(require_power_mode, require_power_mode).lower()
        if power_mode.lower() != want:
            raise RuntimeError(f'perf_lock: power mode is {power_mode!r}, required {want!r}')

    wait_t0 = time.monotonic()
    fd, stale_holder = acquire_lock(lock_path, lock_timeout, cmd)
    lock_wait_s = round(time.monotonic() - wait_t0, 4)

    timed_out, interrupted_sig, proc = False, None, None
    start_wall, start_mono, load_start = time.time(), time.monotonic(), _loadavg()

    def _on_signal(signum, _frame):
        raise _Interrupted(signum)

    prev_int, prev_term = signal.signal(signal.SIGINT, _on_signal), signal.signal(signal.SIGTERM, _on_signal)
    try:
        proc = subprocess.Popen(cmd, env=run_env, start_new_session=True)
        try:
            rc = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            _terminate_pg(proc, grace_s=grace_s)
            rc = EXIT_TIMEOUT
        except _Interrupted as exc:
            interrupted_sig = exc.signum
            _terminate_pg(proc, grace_s=grace_s)
            rc = 128 + interrupted_sig
    finally:
        signal.signal(signal.SIGINT, prev_int)
        signal.signal(signal.SIGTERM, prev_term)
        try:
            os.ftruncate(fd, 0)
        except OSError:
            pass
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)

    result = {
        'cmd': cmd, 'exit_code': rc, 'timed_out': timed_out, 'signal': interrupted_sig,
        'start_wall': round(start_wall, 6), 'end_wall': round(time.time(), 6),
        'elapsed_s': round(time.monotonic() - start_mono, 4), 'lock_wait_s': lock_wait_s,
        'load_start': load_start, 'load_end': _loadavg(), 'power_mode': power_mode,
        'rex_cvars': {k: v for k, v in sorted(run_env.items()) if k.startswith('REX_CVAR_')},
        'lock_path': str(lock_path), 'stale_holder': stale_holder,
    }
    if result_path is not None:
        result_path.parent.mkdir(parents=True, exist_ok=True)
        tmp = result_path.with_suffix(result_path.suffix + f'.{os.getpid()}.tmp')
        tmp.write_text(json.dumps(result, indent=2) + '\n')
        os.replace(tmp, result_path)
    return rc, result


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog='perf_lock.py', description='Exclusive flock runner for perf jobs.')
    ap.add_argument('--lock', default=DEFAULT_LOCK, help='lockfile path (default: %(default)s)')
    ap.add_argument('--lock-timeout', type=float, default=None, help='seconds to wait for lock (0 = fail fast)')
    ap.add_argument('--timeout', type=float, default=None, help='command timeout in seconds')
    ap.add_argument('--result', type=Path, default=None, help='write compact result.json to this path')
    ap.add_argument('--require-power-mode', default=None, help='read-only check: auto|low|high (or 0|1|2)')
    ap.add_argument('cmd', nargs=argparse.REMAINDER, help='command to run (prefix with --)')
    a = ap.parse_args(argv)
    cmd = a.cmd[1:] if a.cmd and a.cmd[0] == '--' else a.cmd
    if not cmd:
        ap.error('missing command (use: perf_lock.py [options] -- CMD ...)')
    try:
        rc, _ = run_locked(cmd, lock_path=Path(a.lock).expanduser(), lock_timeout=a.lock_timeout,
                           timeout=a.timeout, result_path=a.result, require_power_mode=a.require_power_mode)
    except (TimeoutError, RuntimeError) as e:
        print(str(e), file=sys.stderr)
        return EXIT_LOCK_OR_PREFLIGHT
    return rc


if __name__ == '__main__':
    sys.exit(main())
