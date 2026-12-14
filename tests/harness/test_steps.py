# SPDX-License-Identifier: 0BSD
import os
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, 'harness'))
import steps  # noqa: E402


class TestSteps(unittest.TestCase):
    def test_parse_headers_and_steps(self):
        header, parsed = steps.parse('players = 2\npress a\noptional wait log "ready" timeout=3\n')
        self.assertEqual(header, {'players': '2'})
        self.assertEqual([row[1][0] for row in parsed], ['press', 'optional'])

    def test_rejects_invalid_step_with_line(self):
        with self.assertRaisesRegex(ValueError, 'line 2: unknown step'):
            steps.parse('players = 1\njump now\n')

    def test_wait_log_and_stops_when_game_exits(self):
        ticks = [0.0]
        alive = [True]
        logs = ['boot\n']
        controls = []

        def ctl(command, timeout):
            controls.append(command)
            return 'ok ' + command

        def nap(seconds):
            ticks[0] += seconds
            if ticks[0] >= 0.2:
                logs[0] += '[ready]\n'

        runner = steps.Runner(ctl, lambda: logs[0], lambda: None, tempfile.gettempdir(),
                              say=lambda line: None, now=lambda: ticks[0], nap=nap,
                              alive=lambda: alive[0])
        ok, lines = runner.run(steps.parse('wait log "[ready]" timeout=3\npress a\n')[1])
        self.assertTrue(ok)
        self.assertEqual(controls, ['press a'])
        alive[0] = False
        start = ticks[0]
        ok, lines = runner.run(steps.parse('sleep 600\n')[1])
        self.assertFalse(ok)
        self.assertIn('game exited', lines[0])
        self.assertEqual(ticks[0], start)

    def test_picture_wait_timeout_includes_slow_baseline_capture(self):
        ticks = [0.0]
        with tempfile.TemporaryDirectory() as d:
            def capture():
                ticks[0] += 15
                path = os.path.join(d, f'{ticks[0]}.ppm')
                with open(path, 'wb') as f:
                    f.write(b'P6\n1 1\n255\n' + bytes([10, 10, 10]))
                return path
            runner = steps.Runner(lambda *_: 'ok', lambda: '', capture, d,
                                  say=lambda _: None, now=lambda: ticks[0], nap=lambda s: ticks.__setitem__(0, ticks[0] + s))
            ok, lines = runner.run(steps.parse('wait change timeout=1\n')[1])
            self.assertFalse(ok)
            self.assertIn('timeout', lines[0])

    def test_empty_tap_target_and_hash_inside_quoted_log_are_parsed(self):
        with self.assertRaisesRegex(ValueError, 'tap until needs a wait target'):
            steps.parse('tap a until\n')
        for text in ('wait change timeout=0\n', 'wait stable for=-1\n',
                     'wait change 0.9,0,0.2,1\n', 'tap a every=0 until wait change\n',
                     'wait log "" timeout=1\n'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                steps.parse(text)
        _, parsed = steps.parse('wait log "checkpoint #2" timeout=3\n')
        self.assertEqual(parsed[0][1][2], 'checkpoint #2')


if __name__ == '__main__':
    unittest.main()
