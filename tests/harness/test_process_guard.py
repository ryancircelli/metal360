# SPDX-License-Identifier: 0BSD
"""Use native sleep fixtures, never a game/window, to prove detached-process cleanup."""
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('metal360_process_guard', ROOT / 'harness/process_guard.py')
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)


class ProcessGuard(unittest.TestCase):
    def fixture(self, root, name):
        app = root / name
        binary = app / 'Contents/MacOS/sleep'   # Ubuntu's sleep is multi-call coreutils (uutils): it picks the tool by file name
        binary.parent.mkdir(parents=True)
        # Built, not copied: an ad-hoc re-signed copy of macOS's arm64e /bin/sleep is killed at launch.
        source = app / 'sleep.c'
        source.write_text('#include <stdlib.h>\n#include <unistd.h>\nint main(int c, char **v) { sleep(c > 1 ? atoi(v[1]) : 60); return 0; }\n')
        subprocess.run(['cc', '-o', str(binary), str(source)], check=True, capture_output=True)
        return app, binary

    def test_stop_kills_detached_app_and_keeps_same_name_elsewhere(self):
        with tempfile.TemporaryDirectory(prefix='guard fixture ') as d:
            app, binary = self.fixture(Path(d), 'Own.app')
            _, other = self.fixture(Path(d), 'Other.app')
            watchdog = guard.LaunchGuard(str(app))
            own = subprocess.Popen([str(binary), '60'], start_new_session=True)
            unrelated = subprocess.Popen([str(other), '60'], start_new_session=True)
            try:
                self.assertIsNone(own.poll(), 'fixture exited before cleanup test')
                self.assertEqual(guard.app_processes(str(app)), {own.pid})
                self.assertTrue(watchdog.stop())
                self.assertIsNotNone(own.wait(timeout=2))
                self.assertIsNone(unrelated.poll())
                self.assertFalse(guard.app_processes(str(app)))
            finally:
                for proc in (own, unrelated):
                    if proc.poll() is None:
                        proc.kill()
                    proc.wait()
                watchdog.stop()

    def test_deadline_kills_app_without_parent_cleanup(self):
        with tempfile.TemporaryDirectory() as d:
            app, binary = self.fixture(Path(d), 'Bounded.app')
            watchdog = guard.LaunchGuard(str(app), seconds=0.3)
            own = subprocess.Popen([str(binary), '60'], start_new_session=True)
            try:
                self.assertIsNone(own.poll(), 'fixture exited before deadline test')
                self.assertEqual(guard.app_processes(str(app)), {own.pid})
                self.assertEqual(watchdog.proc.wait(timeout=3), 0)
                self.assertIsNotNone(own.wait(timeout=2))
            finally:
                if own.poll() is None:
                    own.kill()
                own.wait()
                watchdog.stop()

    def test_visible_query_uses_explicit_pids(self):
        with tempfile.NamedTemporaryFile() as helper:
            with patch.dict('os.environ', {'METAL360_WINGUARD': helper.name}):
                reply = subprocess.CompletedProcess([], 1, '123 800 600 Fake', '')
                with patch.object(guard.subprocess, 'run', return_value=reply) as run:
                    self.assertEqual(guard.visible_windows({456, 123}), '123 800 600 Fake')
                    self.assertEqual(run.call_args.args[0], [helper.name, '123,456'])
                with patch.object(guard.subprocess, 'run', side_effect=OSError):
                    self.assertEqual(guard.visible_windows({123}), '')

    def test_refuses_preexisting_process(self):
        with tempfile.TemporaryDirectory() as d:
            app, binary = self.fixture(Path(d), 'Existing.app')
            own = subprocess.Popen([str(binary), '60'])
            try:
                self.assertIsNone(own.poll(), 'fixture exited before ownership test')
                self.assertEqual(guard.app_processes(str(app)), {own.pid})
                with self.assertRaises(RuntimeError):
                    guard.LaunchGuard(str(app))
                self.assertIsNone(own.poll())
            finally:
                own.kill()
                own.wait()


if __name__ == '__main__':
    unittest.main()
