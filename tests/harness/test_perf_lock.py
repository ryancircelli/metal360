# SPDX-License-Identifier: 0BSD
"""Offline unit tests for tools/dev/perf_lock.py."""
from __future__ import annotations

import fcntl
import importlib.util
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'tools' / 'dev' / 'perf_lock.py'


def _load_perf_lock():
    spec = importlib.util.spec_from_file_location('perf_lock_under_test', str(SCRIPT))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


perf_lock = _load_perf_lock()


class PerfLockTests(unittest.TestCase):
    def test_mutual_exclusion_serializes_concurrent_invocations(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            res1 = Path(td) / 'r1.json'
            res2 = Path(td) / 'r2.json'
            cmd = [sys.executable, '-c', 'import time; time.sleep(0.35)']
            p1 = subprocess.Popen(
                [sys.executable, str(SCRIPT), '--lock', str(lock), '--result', str(res1), '--', *cmd]
            )
            time.sleep(0.08)
            p2 = subprocess.Popen(
                [sys.executable, str(SCRIPT), '--lock', str(lock), '--result', str(res2), '--', *cmd]
            )
            self.assertEqual(p1.wait(timeout=10), 0)
            self.assertEqual(p2.wait(timeout=10), 0)

            d1 = json.loads(res1.read_text())
            d2 = json.loads(res2.read_text())
            first, second = sorted((d1, d2), key=lambda d: d['start_wall'])
            self.assertGreaterEqual(second['start_wall'], first['end_wall'] - 0.05)
            self.assertGreater(second['lock_wait_s'], 0.1)

    def test_lock_timeout_reports_holder_diagnostics(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            fd = os.open(str(lock), os.O_CREAT | os.O_RDWR, 0o644)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                os.write(fd, json.dumps({'pid': 424242, 'cmd': ['fake-bench']}).encode())
                r = subprocess.run(
                    [sys.executable, str(SCRIPT), '--lock', str(lock), '--lock-timeout', '0.1',
                     '--', sys.executable, '-c', 'pass'],
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(r.returncode, perf_lock.EXIT_LOCK_OR_PREFLIGHT)
                self.assertIn('424242', r.stderr)
                self.assertIn('fake-bench', r.stderr)
            finally:
                fcntl.flock(fd, fcntl.LOCK_UN)
                os.close(fd)

    def test_stale_pid_diagnostics_recorded_when_unlocked(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            res = Path(td) / 'result.json'
            lock.write_text(json.dumps({'pid': 999999, 'cmd': ['crashed-run']}) + '\n')
            rc, data = perf_lock.run_locked(
                [sys.executable, '-c', 'pass'],
                lock_path=lock, result_path=res,
            )
            self.assertEqual(rc, 0)
            self.assertIsNotNone(data['stale_holder'])
            self.assertEqual(data['stale_holder']['pid'], 999999)
            self.assertFalse(data['stale_holder']['pid_alive'])

    def test_timeout_terminates_entire_process_group(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            res = Path(td) / 'result.json'
            pidfile = Path(td) / 'grandchild.pid'
            helper = (
                f'import subprocess, sys, time; '
                f'p = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"]); '
                f'open({str(pidfile)!r}, "w").write(str(p.pid)); '
                f'time.sleep(30)'
            )
            rc, data = perf_lock.run_locked(
                [sys.executable, '-c', helper],
                lock_path=lock, timeout=0.4, result_path=res, grace_s=0.5,
            )
            self.assertEqual(rc, perf_lock.EXIT_TIMEOUT)
            self.assertTrue(data['timed_out'])
            self.assertTrue(pidfile.exists())
            gc_pid = int(pidfile.read_text().strip())
            time.sleep(0.1)
            self.assertFalse(perf_lock._pid_alive(gc_pid))

    def test_sigterm_cleans_up_child_process_group(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            pidfile = Path(td) / 'child.pid'
            helper = (
                f'import os, time; '
                f'open({str(pidfile)!r}, "w").write(str(os.getpid())); '
                f'time.sleep(30)'
            )
            p = subprocess.Popen(
                [sys.executable, str(SCRIPT), '--lock', str(lock), '--', sys.executable, '-c', helper]
            )
            deadline = time.monotonic() + 5.0
            while not pidfile.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(pidfile.exists())
            child_pid = int(pidfile.read_text().strip())
            p.send_signal(signal.SIGTERM)
            rc = p.wait(timeout=10)
            self.assertEqual(rc, 128 + signal.SIGTERM)
            time.sleep(0.1)
            self.assertFalse(perf_lock._pid_alive(child_pid))

    def test_result_json_records_timing_load_power_and_rex_cvars(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            res = Path(td) / 'result.json'
            env = {
                'PATH': os.environ.get('PATH', ''),
                'REX_CVAR_VSYNC': 'false',
                'REX_CVAR_FPS_LIMIT': '120',
                'UNRELATED_SECRET': 'do-not-record',
            }
            with patch.object(perf_lock, 'read_power_mode', return_value='high'):
                rc, data = perf_lock.run_locked(
                    [sys.executable, '-c', 'print("ok")'],
                    lock_path=lock, result_path=res, env=env, require_power_mode='2',
                )
            self.assertEqual(rc, 0)
            saved = json.loads(res.read_text())
            self.assertEqual(saved, data)
            self.assertGreaterEqual(saved['end_wall'], saved['start_wall'])
            self.assertGreaterEqual(saved['elapsed_s'], 0.0)
            self.assertEqual(saved['power_mode'], 'high')
            self.assertEqual(saved['rex_cvars'], {'REX_CVAR_FPS_LIMIT': '120', 'REX_CVAR_VSYNC': 'false'})
            self.assertNotIn('UNRELATED_SECRET', saved['rex_cvars'])
            self.assertIsInstance(saved['load_start'], list)
            self.assertEqual(len(saved['load_start']), 3)

    def test_require_power_mode_mismatch_fails_without_running_cmd(self):
        with tempfile.TemporaryDirectory() as td:
            lock = Path(td) / 'perf.lock'
            marker = Path(td) / 'should_not_exist'
            with patch.object(perf_lock, 'read_power_mode', return_value='low'):
                with self.assertRaises(RuntimeError):
                    perf_lock.run_locked(
                        [sys.executable, '-c', f'open({str(marker)!r}, "w").write("x")'],
                        lock_path=lock, require_power_mode='high',
                    )
            self.assertFalse(marker.exists())


if __name__ == '__main__':
    unittest.main()
