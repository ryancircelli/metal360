# SPDX-License-Identifier: 0BSD
"""Frames tool self-test (harness/spec/frames.md)."""
import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, 'harness'))
import frames  # noqa: E402


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = frames.main(list(argv))
    return code, out.getvalue(), err.getvalue()


class Rules(unittest.TestCase):
    def test_natural_order(self):
        self.assertEqual(sorted(['s10.png', 's2.png', 'S1.png'], key=frames.natural), ['S1.png', 's2.png', 's10.png'])

    def test_match_any_order_and_tie_goes_to_earliest(self):
        ref = [('r1', bytes([0] * 3)), ('r2', bytes([100] * 3)), ('r3', bytes([100] * 3))]
        test = [('t1', bytes([98] * 3)), ('t2', bytes([5] * 3)), ('t3', bytes([60] * 3))]
        rows = frames.match(test, ref, 12)
        self.assertEqual([(r['ref'], r['mad'], r['ok']) for r in rows],
                         [('r2', 2.0, True), ('r1', 5.0, True), ('r2', 40.0, False)])

    def test_setup_errors(self):
        tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, tmp)
        self.assertEqual(run('compare', os.path.join(tmp, 'missing'), tmp)[0], 2)
        self.assertEqual(run('compare', tmp, tmp, '--size', '0')[0], 2)
        self.assertEqual(run('bogus')[0], 2)
        open(os.path.join(tmp, 'a.png'), 'w').close()
        os.environ['FFMPEG'] = os.path.join(tmp, 'no-ffmpeg')
        try:
            code, _, err = run('video', tmp, os.path.join(tmp, 'o.mp4'))
        finally:
            del os.environ['FFMPEG']
        self.assertEqual(code, 2)
        self.assertIn('ffmpeg', err)


@unittest.skipUnless(shutil.which('ffmpeg'), 'ffmpeg not on PATH')
class RoundTrip(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='frames-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def folder(self, name, colours):
        d = os.path.join(self.tmp, name)
        os.makedirs(d)
        for i, c in enumerate(colours, 1):
            subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', f'color=c={c}:s=65x37', '-frames:v', '1',
                            os.path.join(d, f'shot{i}.png')], check=True)
        return d

    def test_video_then_compare(self):
        shots = self.folder('shots', ['red', 'green', 'blue'])
        os.makedirs(os.path.join(shots, 'sub'))   # subfolders are not frames
        mp4 = os.path.join(self.tmp, 'v', 'out.mp4')
        code, out, _ = run('video', shots, mp4, '--fps', '1')
        self.assertEqual(code, 0, out)
        self.assertTrue(os.path.getsize(mp4) > 0)
        js = os.path.join(self.tmp, 'c.json')
        code, out, _ = run('compare', mp4, shots, '--fps', '1', '--json', js)
        self.assertEqual(code, 0, out)
        rep = json.load(open(js))
        self.assertTrue(rep['pass'])
        self.assertEqual([f['ref'] for f in rep['frames']], ['shot1.png', 'shot2.png', 'shot3.png'])
        self.assertEqual(rep['frames'][0]['test'], 'frame000001')

    def test_compare_fails_on_other_frames(self):
        a = self.folder('a', ['red', 'white'])
        b = self.folder('b', ['red', 'black'])
        code, out, _ = run('compare', a, b)
        self.assertEqual(code, 1)
        self.assertIn('shot1.png  ->  shot1.png  mad 0.00  ok', out)
        self.assertIn('compare: 1/2 frames within mad 12', out)

    def test_empty_folder(self):
        empty = os.path.join(self.tmp, 'empty')
        os.makedirs(empty)
        self.assertEqual(run('video', empty, os.path.join(self.tmp, 'o.mp4'))[0], 2)


if __name__ == '__main__':
    unittest.main()
