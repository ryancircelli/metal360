# SPDX-License-Identifier: 0BSD
"""Bound the lifetime of a Launch Services app, which escapes its caller's process group.
Only the unique scratch bundle's executable paths are eligible for signalling.
"""
import argparse
import ctypes
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time


if sys.platform == 'darwin':
    _libproc = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
    _libproc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    _libproc.proc_pidpath.restype = ctypes.c_int


def executable_path(pid):
    if sys.platform == 'darwin':
        buf = ctypes.create_string_buffer(4096)
        if _libproc.proc_pidpath(pid, buf, len(buf)) > 0:
            return os.fsdecode(buf.value)
        return None
    try:
        return os.readlink(f'/proc/{pid}/exe')
    except OSError:
        return None


def app_processes(app):
    prefix = str(Path(app).resolve() / 'Contents/MacOS') + '/'
    # macOS ps comm truncates executable paths to 15 characters. Only use ps for
    # numeric PIDs; proc_pidpath (or Linux /proc) supplies authoritative full paths.
    result = subprocess.run(['ps', '-axo', 'pid='], capture_output=True, text=True, timeout=20)  # 2 s timed out under load 22 (1206 b24 open)
    if result.returncode:
        raise RuntimeError('cannot enumerate app processes')
    found = set()
    for text in result.stdout.split():
        if not text.isdigit():
            continue
        pid = int(text)
        path = executable_path(pid)
        if path and os.path.normpath(path).startswith(prefix):
            found.add(pid)
    return found


def terminate_app(app):
    # Revalidate executable ownership for every signal; a control PID file alone is not authority.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in app_processes(app):
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        if sig == signal.SIGTERM:
            time.sleep(0.15)
    return not app_processes(app)


def visible_windows(pids):
    spool = Path(os.environ.get('RUNQ_SPOOL', '~/Games/Xbox360/bo2-build/runq')).expanduser()
    helper = os.environ.get('METAL360_WINGUARD', str(spool / 'bin/winguard'))
    if not pids or not os.path.isfile(helper):
        return ''
    try:
        result = subprocess.run([helper, ','.join(map(str, sorted(pids)))],
                                capture_output=True, text=True, timeout=1)
    except (OSError, subprocess.SubprocessError):
        return ''
    return result.stdout.strip() if result.returncode == 1 else ''


class LaunchGuard:
    def __init__(self, app, seconds=50, out=None):
        self.app = app
        self.proc = subprocess.Popen([sys.executable, '-I', str(Path(__file__).resolve()),
                                      '--app', app, '--seconds', str(seconds), '--out', str(out or Path(app).parent)],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, start_new_session=True)
        ready, _, _ = select.select([self.proc.stdout], [], [], 3)
        message = self.proc.stdout.readline().strip() if ready else b''
        self.proc.stdout.close()
        if message != b'ready':
            self.proc.stdin.close()
            self.proc.wait(timeout=5)
            raise RuntimeError('open launch guard failed or bundle was already running')

    def stop(self):
        if self.proc.stdin and not self.proc.stdin.closed:
            self.proc.stdin.close()  # EOF also happens if the parent is killed by the scheduler.
        try:
            return self.proc.wait(timeout=5) == 0
        except subprocess.TimeoutExpired:
            return False


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--app', required=True)
    p.add_argument('--seconds', type=float, required=True)
    p.add_argument('--out', required=True)
    a = p.parse_args()
    if app_processes(a.app):
        return 2
    print('ready', flush=True)
    # Independent wall deadline: neither a stuck control request nor a dead gate can extend it.
    deadline = time.monotonic() + max(0, min(a.seconds, 180))   # open gate job timeout; 50 killed b25 after a slow Launch Services start
    visible = ''
    while time.monotonic() < deadline:
        readable, _, _ = select.select([sys.stdin.buffer], [], [], min(1, max(0, deadline - time.monotonic())))
        if readable:
            break
        visible = visible_windows(app_processes(a.app))
        if visible:
            with open(Path(a.out) / 'VISIBLE-WINDOW.txt', 'w') as f:
                f.write(visible + '\n')
            break
    clean = terminate_app(a.app)
    return 3 if visible else (0 if clean else 1)


if __name__ == '__main__':
    sys.exit(main())
