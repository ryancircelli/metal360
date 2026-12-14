# SPDX-License-Identifier: 0BSD
"""Boot gate self-test: runs harness/boot_gate.py against fake game shell scripts."""
import contextlib
import io
import os
import plistlib
import shutil
import socket
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, 'harness'))
import boot_gate  # noqa: E402

FIXTURE = os.path.join(ROOT, 'harness', 'fixtures', 'perf_ok.tsv')
LOOP = 'while :; do sleep 1; done'


class GateCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='bootgate-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.out = os.path.join(self.tmp, 'out')
        for p in (mock.patch.object(boot_gate, 'host_is_macos', return_value=True),
                  mock.patch.object(boot_gate, 'REPORT_DIR', os.path.join(self.tmp, 'no-reports'))):
            p.start()
            self.addCleanup(p.stop)

    def fake(self, body, perf=True, name='fakegame'):
        path = os.path.join(self.tmp, name)
        lines = ['#!/bin/sh']
        if perf:
            lines.append(f'cp "{FIXTURE}" "$REX_PERF_LOG"')
        lines.append(body)
        with open(path, 'w') as f:
            f.write('\n'.join(lines) + '\n')
        os.chmod(path, 0o755)
        return path

    def route(self, text='duration_s = 2\n', name='t.route'):
        path = os.path.join(self.tmp, name)
        with open(path, 'w') as f:
            f.write(text)
        return path

    def run_gate(self, exe, route=None, *extra):
        route = route or self.route()
        argv = ['--exe', exe, '--route', route, '--out', self.out, '--port-offset', '50000', *extra]
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            code = boot_gate.main(argv)
        self.output = buf.getvalue()
        return code

    def read(self, rel):
        with open(os.path.join(self.out, rel)) as f:
            return f.read()

    @staticmethod
    def log(*lines):
        return 'printf "%s\\n" ' + ' '.join(f"'{l}'" for l in lines) + ' > "$METAL360_LOG_DIR/game.log"'


class TestRunPaths(GateCase):
    def test_pass(self):
        self.assertEqual(self.run_gate(self.fake(self.log('hello') + '\n' + LOOP)), 0)
        for f in ('game.log', 'perf.tsv', 'summary.txt', 'summary.json', 'stdout.txt', 'launch_time.txt'):
            self.assertTrue(os.path.exists(os.path.join(self.out, f)), f)
        self.assertEqual(self.output.strip().splitlines()[-1], f'result: exit 0  ({self.out})')
        self.assertRegex(self.read('launch_time.txt').strip(), r'^\d+\.\d{3}$')

    def test_segv_crash(self):
        self.assertEqual(self.run_gate(self.fake('kill -SEGV $$')), 3)

    def test_nonzero_exit(self):
        self.assertEqual(self.run_gate(self.fake('exit 7')), 3)

    def test_ended_early(self):
        self.assertEqual(self.run_gate(self.fake('exit 0'), self.route('duration_s = 7\n')), 3)

    def test_no_perf_log(self):
        self.assertEqual(self.run_gate(self.fake(LOOP, perf=False)), 3)
        self.assertIn('no perf log', self.output)

    def test_relaunch_line(self):
        exe = self.fake(self.log('[relaunch] restarting') + '\n' + LOOP)
        self.assertEqual(self.run_gate(exe), 1)
        self.assertEqual(self.run_gate(exe, self.route('duration_s = 2\nallow_relaunch = true\n')), 0)

    def test_signal_delivery_before_and_after_shutdown(self):
        before = self.fake(self.log('signal delivery failed', 'Window closing') + '\n' + LOOP)
        self.assertEqual(self.run_gate(before), 1)
        after = self.fake(self.log('Window closing', 'signal delivery failed') + '\n' + LOOP, name='fake2')
        self.assertEqual(self.run_gate(after), 0)

    def test_primitive_restart(self):
        msg = 'does not support disabling primitive restart'
        self.assertEqual(self.run_gate(self.fake(self.log(msg) + '\n' + LOOP)), 0)
        two = self.fake(self.log(msg, msg) + '\n' + LOOP, name='fake2')
        self.assertEqual(self.run_gate(two), 1)

    def test_known_defects_strict_only(self):
        exe = self.fake(self.log('x not in the library') + '\n' + LOOP)
        self.assertEqual(self.run_gate(exe), 0)
        self.assertEqual(self.run_gate(exe, None, '--strict'), 1)

    def test_mismatch_ignores_zero(self):
        self.assertEqual(self.run_gate(self.fake(self.log('mismatches 0 MISMATCH') + '\n' + LOOP)), 0)
        bad = self.fake(self.log('MISMATCH here') + '\n' + LOOP, name='fake2')
        self.assertEqual(self.run_gate(bad), 1)

    def test_crash_report_makes_crash(self):
        reports = os.path.join(self.tmp, 'reports')
        os.makedirs(reports)
        exe = self.fake(LOOP, name='crashy')
        orig = boot_gate.run_game

        def run_and_report(*a, **k):
            res = orig(*a, **k)
            with open(os.path.join(reports, 'crashy-2026.ips'), 'w') as f:
                f.write('x')
            return res
        with mock.patch.object(boot_gate, 'REPORT_DIR', reports), \
                mock.patch.object(boot_gate, 'run_game', run_and_report):
            self.assertEqual(self.run_gate(exe), 3)
        self.assertTrue(os.path.exists(os.path.join(self.out, 'crashy-2026.ips')))

    def test_end_on_log(self):
        exe = self.fake(self.log('READY') + '\n' + LOOP)
        with mock.patch.dict(os.environ, {'END_ON_LOG': 'READY', 'END_GRACE_S': '0'}):
            self.assertEqual(self.run_gate(exe, self.route('duration_s = 30\n')), 0)
        with mock.patch.dict(os.environ, {'END_ON_LOG': 'NEVER'}):
            self.assertEqual(self.run_gate(exe), 1)

    def test_captures_copied(self):
        exe = self.fake('mkdir -p "$(dirname "$0")/captures"; : > "$(dirname "$0")/captures/a.png"\n' + LOOP)
        self.assertEqual(self.run_gate(exe), 0)
        self.assertTrue(os.path.exists(os.path.join(self.out, 'captures', 'a.png')))
        self.assertIn('1 PNG', self.output)

    def test_skip_marker(self):
        self.assertEqual(self.run_gate(self.fake('# harness-fake: skip\nexit 0')), 77)

    def test_not_macos(self):
        with mock.patch.object(boot_gate, 'host_is_macos', return_value=False):
            self.assertEqual(self.run_gate(self.fake('exit 0')), 77)

    def test_exe_args_and_env(self):
        exe = self.fake('env > "$METAL360_LOG_DIR/env.txt"; echo "$@" > "$METAL360_LOG_DIR/args.txt"\n' + LOOP)
        self.assertEqual(self.run_gate(exe, None, '--data', '/d'), 0)
        env = self.read('logs/env.txt')
        for k in ('REX_LOG_LEVEL=info', 'REX_AUDIO_MUTE=true', 'REX_WINDOW_START_MINIMIZED=true',
                  'REX_EXIT_ON_ERROR=true', 'REX_NET_SYSTEM_PORT_OFFSET=50000', 'SDL_HINT_MAC_BACKGROUND_APP=1'):
            self.assertIn(k, env)
        args = self.read('logs/args.txt')
        for k in ('--game_data_root=/d/game', '--update_data_root=/d/update', '--user_data_root=', '--log_file='):
            self.assertIn(k, args)


class TestPads(GateCase):
    ROUTE = 'duration_s = 2\nBUTTONS = A\nSPEED = 3\nREX_FOO = bar\nHID_VIRTUAL_PAD_SCRIPT = x\n'

    def env_for(self, *extra):
        exe = self.fake('env > "$METAL360_LOG_DIR/env.txt"\n' + LOOP)
        self.assertEqual(self.run_gate(exe, self.route(self.ROUTE), *extra), 0)
        return self.read('logs/env.txt')

    def test_sdk_mode(self):
        env = self.env_for()
        self.assertIn('REX_HID_VIRTUAL_PAD_SCRIPT=' + os.path.join(self.tmp, 't.route'), env)
        self.assertNotIn('REX_BUTTONS', env)
        self.assertIn('REX_SPEED=3', env)
        self.assertIn('REX_FOO=bar', env)

    def test_game_mode(self):
        env = self.env_for('--pads', 'game')
        self.assertIn('REX_BUTTONS=A', env)
        self.assertNotIn('REX_HID_VIRTUAL_PAD_SCRIPT', env)


class TestSetup(GateCase):
    def test_missing_route(self):
        self.assertEqual(self.run_gate(self.fake('exit 0'), os.path.join(self.tmp, 'nope.route')), 2)

    def test_bad_args(self):
        with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(boot_gate.main(['--route', 'smoke']), 2)
            self.assertEqual(boot_gate.main(['--exe', 'a', '--app', 'b', '--route', 'smoke']), 2)

    def test_missing_exe(self):
        self.assertEqual(self.run_gate(os.path.join(self.tmp, 'absent')), 2)

    def test_no_free_port(self):
        argv = ['--exe', self.fake('exit 0'), '--route', self.route(), '--out', self.out]
        with mock.patch.object(boot_gate, 'udp_port_free', return_value=False), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(boot_gate.main(argv), 2)

    def test_app_bundle(self):
        app = os.path.join(self.tmp, 'G.app')
        os.makedirs(os.path.join(app, 'Contents', 'MacOS'))
        with open(os.path.join(app, 'Contents', 'Info.plist'), 'wb') as f:
            plistlib.dump({'CFBundleExecutable': 'gx'}, f)
        with self.assertRaises(boot_gate.SetupError):
            boot_gate.resolve_exe(app, None)  # executable missing
        open(os.path.join(app, 'Contents', 'MacOS', 'gx'), 'w').close()
        self.assertEqual(boot_gate.resolve_exe(app, None), os.path.join(app, 'Contents', 'MacOS', 'gx'))


class TestUnits(unittest.TestCase):
    def test_parse_route(self):
        r = boot_gate.parse_route('# c\nduration_s = 9 # x\nallow_relaunch=true\nPLACEHOLDER = true\n'
                                  'FOO = 1\nREX_BAR = 2\nBUTTONS_P2 = B\nlower = no\n\n')
        self.assertEqual(r.duration_s, 9)
        self.assertTrue(r.allow_relaunch and r.placeholder and r.has_script)
        self.assertEqual(r.env, {'REX_FOO': '1', 'REX_BAR': '2'})
        self.assertEqual(r.pad_env, {'REX_BUTTONS_P2': 'B'})
        self.assertEqual(boot_gate.parse_route('').duration_s, 60)

    def test_check_log(self):
        self.assertEqual(boot_gate.check_log(['fine'])[0], [])
        self.assertTrue(boot_gate.check_log(['lost wake'])[0])
        self.assertTrue(boot_gate.check_log(['unregistered function f'])[0])

    def test_exit_precedence(self):
        d = boot_gate.decide_exit
        self.assertEqual(d(), 0)
        self.assertEqual(d(log_failed=True), 1)
        self.assertEqual(d(perf_rc=1), 1)
        self.assertEqual(d(perf_rc=2, log_failed=True), 3)
        self.assertEqual(d(crashed=True, log_failed=True), 3)
        self.assertEqual(d(no_perf=True), 3)

    def test_free_port_search(self):
        self.assertEqual(boot_gate.find_free_port_offset(lambda p: True), 50000)
        self.assertEqual(boot_gate.find_free_port_offset(lambda p: p != 51001), 51000)
        self.assertIsNone(boot_gate.find_free_port_offset(lambda p: False))
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(('0.0.0.0', 0))
        try:
            self.assertFalse(boot_gate.udp_port_free(s.getsockname()[1]))
        finally:
            s.close()


if __name__ == '__main__':
    unittest.main()
