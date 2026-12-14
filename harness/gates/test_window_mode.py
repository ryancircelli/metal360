# SPDX-License-Identifier: 0BSD
"""Offline unit tests for default REX_UI_WINDOW_MODE=hidden and --visible opt-out in gate.py."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest
from unittest import mock

GATES_DIR = Path(__file__).resolve().parent
if str(GATES_DIR) not in sys.path:
    sys.path.insert(0, str(GATES_DIR))

import gate  # noqa: E402


def _make_headless_fake_app(app_path: Path) -> Path:
    contents = app_path / 'Contents'
    macos = contents / 'MacOS'
    macos.mkdir(parents=True, exist_ok=True)
    with open(contents / 'Info.plist', 'wb') as f:
        plistlib.dump(
            {
                'CFBundleIdentifier': 'io.metal360.test.bo2',
                'CFBundleExecutable': 'bo2-launcher',
                'Metal360Game': 'bo2',
                'Metal360SupportName': 'bo2-test',
            },
            f,
        )
    (macos / 'bo2-launcher').write_bytes(b'headless_active')
    (macos / 'bo2').write_bytes(b'headless_active')
    return app_path


class WindowModeHelperTests(unittest.TestCase):
    def test_default_sets_hidden(self):
        env = {}
        gate.apply_window_mode_env(env)
        self.assertEqual(env['REX_UI_WINDOW_MODE'], 'hidden')

    def test_visible_sets_normal(self):
        env = {}
        gate.apply_window_mode_env(env, visible=True)
        self.assertEqual(env['REX_UI_WINDOW_MODE'], 'normal')

    def test_explicit_window_mode_not_clobbered(self):
        env = {'REX_UI_WINDOW_MODE': 'offscreen'}
        gate.apply_window_mode_env(env, visible=False)
        self.assertEqual(env['REX_UI_WINDOW_MODE'], 'offscreen')

        env2 = {'REX_CVAR_UI__WINDOW_MODE': 'normal'}
        gate.apply_window_mode_env(env2, visible=False)
        self.assertNotIn('REX_UI_WINDOW_MODE', env2)
        self.assertEqual(env2['REX_CVAR_UI__WINDOW_MODE'], 'normal')

        env3 = {'REX_CVAR_UI_WINDOW_MODE': 'offscreen'}
        gate.apply_window_mode_env(env3, visible=True)
        self.assertNotIn('REX_UI_WINDOW_MODE', env3)
        self.assertEqual(env3['REX_CVAR_UI_WINDOW_MODE'], 'offscreen')

    def test_runq_extra_and_inner_args(self):
        args_default = argparse.Namespace(gate='drive', game='bo2', env=[], no_seed=False, visible=False)
        self.assertEqual(gate.window_mode_runq_extra(args_default, environ={}), ('--env', 'REX_UI_WINDOW_MODE=hidden'))
        self.assertNotIn('--visible', gate.inner_args(args_default, '/tmp/out'))

        args_vis = argparse.Namespace(gate='drive', game='bo2', env=[], no_seed=False, visible=True)
        self.assertEqual(gate.window_mode_runq_extra(args_vis, environ={}), ('--env', 'REX_UI_WINDOW_MODE=normal'))
        self.assertIn('--visible', gate.inner_args(args_vis, '/tmp/out'))

        self.assertEqual(
            gate.window_mode_runq_extra(args_default, environ={'REX_UI_WINDOW_MODE': 'offscreen'}),
            ('--env', 'REX_UI_WINDOW_MODE=offscreen'),
        )
        self.assertEqual(
            gate.window_mode_runq_extra(args_default, environ={'REX_CVAR_UI__WINDOW_MODE': 'normal'}),
            ('--env', 'REX_CVAR_UI__WINDOW_MODE=normal'),
        )
        args_flag = argparse.Namespace(
            gate='drive', game='bo2', env=['REX_UI_WINDOW_MODE=offscreen'], no_seed=False, visible=False
        )
        self.assertEqual(gate.window_mode_runq_extra(args_flag, environ={}), ())


class GameLaunchWindowModeTests(unittest.TestCase):
    def _launch_env(self, *, visible=False, env_override=None, os_env_extra=None):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = _make_headless_fake_app(root / 'BO2.app')
            out = root / 'run'
            clean_os_env = {k: v for k, v in os.environ.items() if k not in gate.WINDOW_MODE_ENV_KEYS}
            if os_env_extra:
                clean_os_env.update(os_env_extra)
            captured = {}

            class FakeProc:
                pid = 99999

                def poll(self):
                    return None

            def fake_popen(cmd, env=None, **kwargs):
                captured['cmd'] = cmd
                captured['env'] = dict(env or {})
                return FakeProc()

            with mock.patch.dict(os.environ, clean_os_env, clear=True), \
                 mock.patch.object(gate, 'prepare_headless_clone'), \
                 mock.patch.object(gate.subprocess, 'Popen', side_effect=fake_popen):
                g = gate.Game(str(app), str(out), 'bo2', seed=False, env=env_override, visible=visible)
                return g.env, captured['env']

    def test_game_default_injects_hidden(self):
        game_env, popen_env = self._launch_env()
        self.assertEqual(game_env['REX_UI_WINDOW_MODE'], 'hidden')
        self.assertEqual(popen_env['REX_UI_WINDOW_MODE'], 'hidden')

    def test_game_visible_sets_normal(self):
        game_env, popen_env = self._launch_env(visible=True)
        self.assertEqual(game_env['REX_UI_WINDOW_MODE'], 'normal')
        self.assertEqual(popen_env['REX_UI_WINDOW_MODE'], 'normal')

    def test_game_respects_explicit_caller_env(self):
        game_env, popen_env = self._launch_env(os_env_extra={'REX_UI_WINDOW_MODE': 'offscreen'})
        self.assertEqual(game_env['REX_UI_WINDOW_MODE'], 'offscreen')
        self.assertEqual(popen_env['REX_UI_WINDOW_MODE'], 'offscreen')

        game_env2, popen_env2 = self._launch_env(os_env_extra={'REX_CVAR_UI__WINDOW_MODE': 'normal'})
        self.assertNotIn('REX_UI_WINDOW_MODE', game_env2)
        self.assertEqual(popen_env2['REX_CVAR_UI__WINDOW_MODE'], 'normal')

        game_env3, popen_env3 = self._launch_env(env_override={'REX_UI_WINDOW_MODE': 'offscreen'})
        self.assertEqual(game_env3['REX_UI_WINDOW_MODE'], 'offscreen')
        self.assertEqual(popen_env3['REX_UI_WINDOW_MODE'], 'offscreen')


if __name__ == '__main__':
    unittest.main()
