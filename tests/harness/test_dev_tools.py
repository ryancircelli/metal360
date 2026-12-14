# SPDX-License-Identifier: 0BSD
"""Regressions for fork-free clients, isolation, and queue argument forwarding."""
import argparse
import importlib.machinery
import importlib.util
import os
import shutil
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
DEV = ROOT / 'tools/dev'
sys.path.insert(0, str(DEV))


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


client = load('metal360_runq', DEV / 'runq')
context = load('metal360_app_context', ROOT / 'harness/app_context.py')
gate = load('metal360_gate', ROOT / 'harness/gates/gate.py')
perf_csv = load('metal360_perf_csv', ROOT / 'harness/perf_csv.py')


class DevTools(unittest.TestCase):
    def test_perf_csv_writer_fills_stage_columns_from_frame_events(self):
        with tempfile.TemporaryDirectory() as d:
            source = Path(d) / 'frames.csv'
            target = Path(d) / 'perf.tsv'
            source.write_text(
                'event,frame_id,time_us,duration_us,warmup\n'
                'guest_swap,1,100000,0,0\n'
                'present_submit,1,100100,0,0\n'
                'cpu_frame_us,0,100000,7000,0\n'
                'gpu_cb,0,101000,5000,0\n'
                'gpu_cb,0,103000,4000,0\n'
                'drawable_wait,0,105000,1500,0\n'
                'shader_compile_us,0,105000,2000,0\n'
            )
            self.assertEqual(perf_csv.convert(source, target), 1)
            rows = [line for line in target.read_text().splitlines() if not line.startswith('#')]
            self.assertEqual(rows[0], 'frame\tt_ms\tframe_ms\tcpu_ms\tgpu_ms\tpresent_wait_ms\tcompile_ms\tdraws')
            self.assertEqual(rows[1], '1\t100.000\t-\t7.000\t6.000\t1.500\t2.000\t1')

    def test_perf_csv_assigns_stage_events_to_the_following_swap(self):
        with tempfile.TemporaryDirectory() as d:
            source, target = Path(d) / 'frames.csv', Path(d) / 'perf.tsv'
            source.write_text(
                'event,frame_id,time_us,duration_us,warmup\n'
                'cpu_frame_us,0,1000,4000,0\n'
                'guest_swap,1,2000,0,0\n'
                'cpu_frame_us,1,3000,9000,0\n'
                'guest_swap,2,4000,0,0\n')
            self.assertEqual(perf_csv.convert(source, target), 2)
            rows = [line for line in target.read_text().splitlines() if not line.startswith('#')]
            self.assertEqual(rows[1].split('\t')[3], '4.000')
            self.assertEqual(rows[2].split('\t')[3], '9.000')

    def test_unknown_bundle_id_uses_metadata(self):
        env = context.private_env({'Metal360Game': 'nfsmw', 'CFBundleIdentifier': 'org.example.custom'}, 'support', 'logs')
        self.assertEqual(env['METAL360_SUPPORT_DIR'], os.path.abspath('support'))
        self.assertNotIn('BO2_SUPPORT_DIR', env)
        self.assertEqual(env['REX_UI_SDL_START_MINIMIZED'], 'true')
        self.assertEqual(env['REX_UI_FULLSCREEN'], 'false')
        self.assertEqual(env['REX_APU_MUTE'], 'true')
        self.assertEqual(env['REX_HEADLESS'], 'true')
        self.assertEqual(env['REX_APP_USER_ROOT'], os.path.abspath('support'))

    def test_headless_metadata_changes_only_queue_clone(self):
        import hashlib
        import json
        import shutil
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            source = root / 'source.app'; (source / 'Contents').mkdir(parents=True)
            info = source / 'Contents/Info.plist'
            info.write_bytes(plistlib.dumps({'Metal360Game': 'nfsmw', 'CFBundleExecutable': 'Launcher'}))
            before = hashlib.sha256(info.read_bytes()).hexdigest()
            out = root / 'job'; clone = out / 'app/renamed.app'
            clone.parent.mkdir(parents=True); shutil.copytree(source, clone)
            with patch.dict(os.environ, {'RUNQ_JOB': 'fixture', 'RUNQ_OUT': str(out)}):
                context.prepare_headless_clone(clone)
                self.assertTrue(plistlib.loads((clone / 'Contents/Info.plist').read_bytes())['LSUIElement'])
                self.assertEqual(json.loads((out / 'clone-policy.json').read_text())['resigned'], False)
                with self.assertRaisesRegex(ValueError, 'outside the queue clone'):
                    context.prepare_headless_clone(source)
            self.assertEqual(hashlib.sha256(info.read_bytes()).hexdigest(), before)
            self.assertFalse(list((clone / 'Contents').glob('*.tmp')))

    def test_headless_metadata_requires_queue_ownership(self):
        with patch.dict(os.environ, {}, clear=True):
            with self.assertRaisesRegex(ValueError, 'queue-owned app clone'):
                context.prepare_headless_clone('/not-a-job/App.app')

    def test_live_runner_uses_environment_for_late_renderer_setting(self):
        import json
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            app = out / 'app/Fake.app'; (app / 'Contents/MacOS').mkdir(parents=True)
            with (app / 'Contents/Info.plist').open('wb') as f:
                plistlib.dump({'CFBundleExecutable': 'fixture'}, f)
            executable = app / 'Contents/MacOS/fixture'
            source = """import json, os, pathlib, sys, time
# headless_active: synthetic engine capability, no window or game code.
out = pathlib.Path(os.environ['RUNQ_OUT'])
(out / 'observed.json').write_text(json.dumps({'args': sys.argv[1:], 'override': os.environ.get('REX_METAL_SHADER_CONSTANT_OVERRIDES')}))
if any(x.startswith('--metal_shader_constant_overrides=') for x in sys.argv[1:]): sys.exit(42)
logs = pathlib.Path(os.environ['METAL360_LOG_DIR'])
(logs / 'fixture.log').write_text('[headless] active 1280x720\\n')
control = pathlib.Path(os.environ['REX_METAL_TEST_CONTROL_DIR'])
captures = 0
(control / 'pid.txt').write_text(str(os.getpid()))
while True:
    for req in control.glob('*.req'):
        text = req.read_text().strip()
        if text == 'capture':
            captures += 1
            (out / 'captures.txt').write_text(str(captures))
            frame = out / 'first.ppm'
            if captures > 1: frame.write_bytes(b'P6\\n1 1\\n255\\nabc')
            reply = 'ok ' + str(frame) if captures > 1 else 'error no rendered output yet'
        else:
            reply = 'ok ready' if text == 'ping' else 'ok closing'
        req.with_suffix('.reply').write_text(reply)
        req.unlink()
        if text == 'close': sys.exit(0)
    time.sleep(0.01)
"""
            executable.write_text('#!' + sys.executable + '\n' + source)
            executable.chmod(0o755)
            env = dict(os.environ, RUNQ_JOB='fixture', RUNQ_OUT=str(out))
            result = subprocess.run([sys.executable, '-I', str(DEV / 'live_session.py'),
                                     '--app', str(app), '--out', str(out), '--lifetime', '0.2',
                                     '--ready-timeout', '3'], env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((out / 'captures.txt').read_text(), '2')
            self.assertFalse((out / 'first.ppm').exists())
            observed = json.loads((out / 'observed.json').read_text())
            self.assertEqual(observed['args'], [])
            self.assertEqual(observed['override'], str(out / 'shader/constants.txt'))
            self.assertTrue(plistlib.loads((app / 'Contents/Info.plist').read_bytes())['LSUIElement'])

    def test_routes_select_v011_script_driver(self):
        live = load('live_route_fixture', DEV / 'live_session.py')
        route = ROOT / 'harness/gates/routes/nfsmw-drive.route'
        for module in (gate, live):
            env = module.route_env(str(route))
            self.assertEqual(env['REX_HID_DRIVERS'], 'script,sdl3')
            self.assertEqual(env['REX_HID_SCRIPT_FILE'], str(route))
            self.assertEqual(env['REX_HID_VIRTUAL_PAD_SCRIPT'], str(route))

    def test_window_gate_explicitly_opts_out_of_headless(self):
        env = context.private_env({'Metal360Game': 'fh1'}, 'support', 'logs', headless=False)
        self.assertEqual(env['REX_HEADLESS'], 'false')
        self.assertEqual(env['REX_UI_SDL_START_MINIMIZED'], 'true')

    def test_wrong_game_metadata_refused_before_queue(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d); (app / 'Contents').mkdir()
            with (app / 'Contents/Info.plist').open('wb') as f:
                plistlib.dump({'Metal360Game': 'assassins-creed'}, f)
            with self.assertRaisesRegex(ValueError, 'wrong game: requested nfshp'):
                context.check_app(app, 'nfshp')

    def test_missing_headless_marker_refused(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d); (app / 'Contents/MacOS').mkdir(parents=True)
            info = {'Metal360Game': 'fh1', 'CFBundleExecutable': 'Launcher'}
            with (app / 'Contents/Info.plist').open('wb') as f:
                plistlib.dump(info, f)
            with self.assertRaisesRegex(ValueError, 'lacks headless_active'):
                context.check_app(app, 'fh1', require_headless=True)

    def test_dynamic_engine_and_chunk_boundary_markers(self):
        for marker in (b'headless_active', b'window_mode=offscreen', b'REX_UI_WINDOW_MODE'):
            with self.subTest(marker=marker), tempfile.TemporaryDirectory() as d:
                app = Path(d); (app / 'Contents/MacOS').mkdir(parents=True)
                (app / 'Contents/MacOS/engine.dylib').write_bytes(b'x' * (256 * 1024 - 5) + marker)
                self.assertTrue(context.headless_capable(app, {}))

    def test_control_ready_without_headless_runtime_line_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            game = gate.Game.__new__(gate.Game)
            game.control = d; game.via_open = False; game.t0 = gate.time.monotonic()
            (Path(d) / 'pid.txt').write_text('1')
            game.alive = lambda: True
            game.ctl = lambda *args: 'ok ready'
            game.log_text = lambda: 'normal startup'
            clock = iter(range(10**6))   # fake clock: each read advances 1 s, sleeps are free
            with patch.object(gate.time, 'monotonic', lambda: next(clock)), patch.object(gate.time, 'sleep', lambda s: None):
                game.t0 = 0
                self.assertFalse(game.wait_ready(60))
                self.assertIn('off-screen startup', game.start_error)
                reads = iter(['normal startup'] * 3)   # the marker reaches the log a few reads after the ping answers
                game.log_text = lambda: next(reads, '[headless] active 1280x720')
                game.t0 = next(clock)
                self.assertTrue(game.wait_ready(60))

    def test_declared_legacy_prefix_gets_private_roots_too(self):
        env = context.private_env({'RexEnvPrefix': 'NFS'}, '/a/save', '/a/log')
        self.assertEqual(env['NFS_SUPPORT_DIR'], env['METAL360_SUPPORT_DIR'])
        self.assertEqual(env['NFS_NO_DIALOG'], '1')

    def test_metal360_apps_get_canonical_setting_names_only(self):
        legacy = {'REX_AUDIO_MUTE': 'true', 'REX_GUEST_TIME_SCALE': '2', 'REX_HID_VIRTUAL_PAD_SCRIPT': 'r',
                  'REX_METAL_SHADER_CONSTANT_OVERRIDES': 'c.txt', 'REX_METAL_TEST_CONTROL_DIR': 'ctl'}
        env = context.canonical_env({'Metal360Game': 'nfsmw'}, dict(legacy))
        self.assertFalse(set(env) & set(context.LEGACY_ENV), env)
        self.assertEqual(env['REX_CLOCK_GUEST_TIME_SCALE'], '2')
        self.assertEqual(env['REX_GPU_METAL_SHADER_CONSTANT_OVERRIDES'], 'c.txt')
        self.assertEqual(env['REX_METAL_TEST_CONTROL_DIR'], 'ctl')   # direct debug env, not a legacy name
        self.assertEqual(context.canonical_env({}, dict(legacy)), legacy)   # fork apps unchanged

    def test_boot_gate_names_dropped_settings(self):
        line = ('[2026-11-29 01:00:00.000] [error] [t1] settings matched no registered setting: '
                'guest_fake_cpu_start (Title), REX_LOG_NOPE (Environment)\n')
        self.assertEqual(gate.settings_dropped('ok\n' + line),
                         'guest_fake_cpu_start (Title), REX_LOG_NOPE (Environment)')
        self.assertEqual(gate.settings_dropped('[info] gpu.metal.shader_constants: 1 entries\n'), '')

    def test_same_second_gates_get_different_run_dirs(self):
        with tempfile.TemporaryDirectory() as d, patch.object(gate, 'RUNS', d), \
                patch.object(gate.time, 'strftime', return_value='1127-070645'), patch.object(gate.os, 'getpid', return_value=1):
            a, b = gate.default_out('fh1', 'drive'), gate.default_out('fh1', 'drive')
            self.assertNotEqual(a, b)
            self.assertTrue(os.path.isdir(a) and os.path.isdir(b))

    def test_two_processes_in_one_second_get_different_run_dirs(self):
        code = ('import sys,importlib.util as u;sys.path.insert(0,sys.argv[3]);s=u.spec_from_file_location("gate",sys.argv[1]);'
                'm=u.module_from_spec(s);s.loader.exec_module(m);m.RUNS=sys.argv[2];print(m.default_out("fh1","drive"))')
        with tempfile.TemporaryDirectory() as d:
            ps = [subprocess.Popen([sys.executable, '-I', '-c', code, str(ROOT / 'harness/gates/gate.py'), d, str(ROOT / 'harness')],
                                   stdout=subprocess.PIPE, text=True) for _ in range(2)]
            outs = [p.communicate()[0].strip() for p in ps]
            self.assertEqual(len(set(outs)), 2, outs)

    def test_reused_control_channel_fails_loud(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, 'control'))
            Path(d, 'control', 'pid.txt').write_text('1')
            with self.assertRaises(SystemExit):
                gate.Game('/x.app', d, 'bo2')

    def test_forwarding_preserves_queue_and_build_flags(self):
        args = ['submit', '--class', 'proof', '--', 'echo', 'hello world']
        self.assertEqual(client.submit_args(args), args)

    def test_route_selects_neutral_runner_with_renamed_app(self):
        with tempfile.TemporaryDirectory(prefix='metal360 tools ') as d:
            app = Path(d) / 'Renamed.app'; (app / 'Contents').mkdir(parents=True)
            (app / 'Contents/MacOS').mkdir()
            (app / 'Contents/MacOS/Renamed').write_bytes(b'synthetic headless_active marker')
            with (app / 'Contents/Info.plist').open('wb') as f:
                plistlib.dump({'Metal360Game': 'nfsmw', 'CFBundleExecutable': 'Renamed'}, f)
            args = ['submit', '--class', 'perf', '--app', str(app), '--route', 'nfsmw-drive', '--wait']
            result = client.submit_args(args)
            outer = result[:result.index('--')]
            self.assertNotIn('--route', outer)
            self.assertIn('--timing', outer)
            self.assertIn('--measured', outer)
            self.assertIn('--wait', outer)
            self.assertEqual(Path(result[-1]).name, 'nfsmw-drive.route')
            self.assertIn('speedrun', result)
            self.assertIn('nfsmw', result)

    def test_legacy_route_uses_installed_runner(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'Contents').mkdir()
            (Path(d) / 'Contents/MacOS').mkdir()
            (Path(d) / 'Contents/MacOS/Engine.dylib').write_bytes(b'synthetic headless_active marker')
            with (Path(d) / 'Contents/Info.plist').open('wb') as f:
                plistlib.dump({'RexEnvPrefix': 'BO2'}, f)
            args = ['submit', '--app', d, '--route', 'town4']
            self.assertEqual(client.submit_args(args), args + ['--env', 'REX_HEADLESS=true'])

    def test_open_queue_allows_slow_windowed_launch(self):
        with tempfile.TemporaryDirectory() as d:
            args = argparse.Namespace(gate='open', game='fh1', app='/fake/FH1.app', out=d,
                                      now=False, klass='harness', env=[], no_seed=True)
            with patch.object(gate, 'check_app'), patch.object(gate, 'runq_submit',
                    return_value=subprocess.CompletedProcess([], 1, '', 'fixture')) as submit:
                gate.queue_gate(args)
                self.assertEqual(submit.call_args.args[-1], 180)
                self.assertEqual(submit.call_args.kwargs['extra'],
                                 ('--window', '--env', 'REX_HEADLESS=false', '--env', 'REX_UI_WINDOW_MODE=hidden'))

    def test_play_forwards_steps_reps_and_bounded_job_timeout(self):
        with tempfile.TemporaryDirectory() as d:
            steps_file = Path(d) / 'route.steps'
            steps_file.write_text('players = 1\npress a\n')
            args = argparse.Namespace(gate='play', game='nfsmw', app='/fake/Game.app', out=d,
                                      now=False, klass='harness', env=[], no_seed=True, route=None,
                                      steps=str(steps_file), reps=3, job_timeout=1234,
                                      at=None, ff=0, secs=45, ready_timeout=240, kinds_from=None,
                                      every=None, until=240, max_black=10, solo=False,
                                      seed_cache=None)
            with patch.object(gate, 'check_app'), patch.object(gate, 'runq_submit',
                    return_value=subprocess.CompletedProcess([], 1, '', 'fixture')) as submit:
                gate.queue_gate(args)
            call = submit.call_args
            self.assertEqual(call.args[5], 1234)
            self.assertIn('--steps', call.args[0])
            self.assertIn(str(steps_file), call.args[0])
            self.assertIn('--reps', call.args[0])
            self.assertIn('3', call.args[0])

    def test_reused_play_output_uses_fresh_attempt_tree(self):
        with tempfile.TemporaryDirectory() as d:
            steps_file = Path(d) / 'route.steps'
            steps_file.write_text('press a\n')
            stale = Path(d) / 'gate.txt'
            stale.write_text('PASS play nfsmw old attempt\n')
            args = argparse.Namespace(gate='play', game='nfsmw', app='/fake/Game.app', out=d,
                                      now=False, klass='harness', env=[], no_seed=True, route=None,
                                      steps=str(steps_file), reps=2, job_timeout=1,
                                      at=None, ff=0, secs=45, ready_timeout=240, kinds_from=None,
                                      every=None, until=240, max_black=10, solo=False, seed_cache=None)
            with patch.object(gate, 'check_app'), patch.object(gate, 'runq_submit',
                    return_value=subprocess.CompletedProcess([], 1, '', 'refused')) as submit:
                self.assertEqual(gate.queue_gate(args), 1)
            attempt = Path(submit.call_args.args[3])
            self.assertTrue(attempt.name.startswith('attempt-'))
            self.assertFalse((attempt / 'support').exists())

    def test_all_honors_job_timeout_override(self):
        with tempfile.TemporaryDirectory() as d:
            a = argparse.Namespace(gate='all', game='nfsmw', app='/fake/Game.app', out=d, route='r',
                                   klass='harness', job_timeout=60, env=[], no_seed=True,
                                   ready_timeout=20, now=False)
            with patch.object(gate, 'check_app'), patch.object(gate, 'resolve_route', return_value='/route'), \
                    patch.object(gate, 'route_len', return_value=100), \
                    patch.object(gate, 'runq_submit', return_value=subprocess.CompletedProcess([], 1, '', 'timeout')) as submit:
                self.assertNotEqual(gate.g_all(a), 0)
            self.assertEqual(submit.call_args.args[5], 60)

    def test_live_does_not_need_daemon_source(self):
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([sys.executable, '-I', str(DEV / 'runq_live.py'), 'help'],
                               env=dict(os.environ, RUNQ_SPOOL=d), capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('swap-patch', r.stdout)

    def test_live_client_has_one_implementation(self):
        """tools/dev/runq_live.py only hosts runq-home/runq_live.py; live logic must never be copied back."""
        shim = (DEV / 'runq_live.py').read_text()
        canonical = (DEV / 'runq-home/runq_live.py').read_text()
        self.assertIn("os.path.join(HERE, 'runq-home', 'runq_live.py')", shim)
        self.assertNotIn('def cmd_live(', shim)
        self.assertNotIn('def live_request(', shim)
        self.assertNotIn('LIVE_HELP', shim)
        self.assertLess(len(shim.splitlines()), 60)
        self.assertIn('def cmd_live(', canonical)

    def test_live_shim_exposes_canonical_client_with_queue_helpers(self):
        import runpy
        with tempfile.TemporaryDirectory() as d:
            with patch.dict(os.environ, {'RUNQ_SPOOL': d, 'METAL360_RUNQ': '/bin/sleep'}):
                saved = sys.modules.pop('queue_client', None)
                try:
                    ns = runpy.run_path(str(DEV / 'runq_live.py'), run_name='runq_live_shim_test')
                finally:
                    if saved is not None:
                        sys.modules['queue_client'] = saved
                self.assertEqual(ns['cmd_live'].__code__.co_filename, str(DEV / 'runq-home/runq_live.py'))
                self.assertEqual(ns['LIVE_DIR'], os.path.join(os.path.abspath(d), 'live'))
                self.assertIn('live_app_preflight', ns)
                # runq's cmd_wait contract: 124 once the timeout passes with the job still pending.
                with patch.object(subprocess, 'call', side_effect=subprocess.TimeoutExpired('runq', 1)):
                    self.assertEqual(ns['cmd_wait'](['job'], 1), 124)

    def test_live_shim_selftest_runs_without_daemon(self):
        if not shutil.which('sips'):
            self.skipTest('sips (macOS) is required for the capture conversion')
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([sys.executable, '-I', str(DEV / 'runq_live.py'), 'selftest'],
                               env=dict(os.environ, RUNQ_SPOOL=d), capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn('selftest: ok', r.stdout)

    def test_live_session_refuses_unqueued_game(self):
        env = dict(os.environ); env.pop('RUNQ_JOB', None)
        r = subprocess.run([sys.executable, '-I', str(DEV / 'live_session.py'), '--app', '/unused', '--out', '/unused'],
                           env=env, capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)
        self.assertIn('runq job required', r.stderr)

    def test_open_control_pid_must_belong_to_bundle(self):
        with tempfile.TemporaryDirectory() as d:
            control = Path(d) / 'control'; control.mkdir()
            (control / 'pid.txt').write_text('1234')
            game = gate.Game.__new__(gate.Game)
            game.app, game.control = '/unique/scratch/App.app', str(control)
            with patch.object(gate, 'app_processes', return_value={1234, 5678}):
                self.assertEqual(game._control_pid(), 1234)
            with patch.object(gate, 'app_processes', return_value={5678}):
                self.assertIsNone(game._control_pid())

    def test_open_missing_pid_still_cleans_up(self):
        from unittest.mock import Mock
        with tempfile.TemporaryDirectory() as d:
            game = Mock(pid=None)
            args = argparse.Namespace(out=d, game='nfsmw')
            self.assertEqual(gate.g_open(args, game), 1)
            game.stop.assert_called_once()

    def test_all_runs_boot_guide_then_drive_and_reports_a_missing_boot(self):
        with tempfile.TemporaryDirectory() as d:
            dirs = [os.path.join(d, g) for g in gate.ALL_GATES]
            for x in dirs:
                os.makedirs(x)
            seen = []
            def fake(b):
                seen.append((b.gate, b.out, getattr(getattr(b, 'boot_first', None), 'out', None), b.route))
                if b.gate == 'drive':
                    raise RuntimeError('game died')
                return 0
            a = argparse.Namespace(gate='all', game='nfsmw', sub=','.join(dirs), env=[], route=None, at=5)
            with patch.object(gate, 'run_inner', side_effect=fake):
                self.assertEqual(gate.all_inner(a), 1)
            self.assertEqual(seen, [('guide', dirs[1], dirs[0], None), ('drive', dirs[2], None, None)])
            self.assertIn('ended before the boot check', open(os.path.join(dirs[0], 'gate.txt')).read())
            self.assertIn('game died', open(os.path.join(dirs[2], 'gate.txt')).read())

    def test_gate_inside_a_runq_job_runs_inline(self):
        a = argparse.Namespace(gate='boot', game='nfsmw', app='/x.app', out='/tmp/x', now=False)
        with patch.dict(os.environ, {'RUNQ_JOB': '1'}), patch.object(gate, 'check_app'), \
                patch.object(gate, 'run_inner', return_value=0) as inner, patch.object(gate, 'runq_submit') as submit:
            self.assertEqual(gate.queue_gate(a), 0)
        inner.assert_called_once(); submit.assert_not_called()

    def test_ready_timeout_reaches_queued_gate(self):
        a = argparse.Namespace(gate='boot', game='fh1', ready_timeout=17, env=[], no_seed=True)
        args = gate.inner_args(a, '/unused')
        self.assertEqual(args[args.index('--ready-timeout') + 1], '17')

    def test_replay_requires_result_pass_not_just_zero_exit(self):
        with tempfile.TemporaryDirectory() as d:
            tool = Path(d) / 'replay'; tool.touch()
            a = argparse.Namespace(game=[d], replay_tool=str(tool), only=None, out=d)
            with patch.object(gate, 'sh', return_value=subprocess.CompletedProcess([], 0, 'no traces ran', '')):
                self.assertEqual(gate.g_replay(a), 1)
            with patch.object(gate, 'sh', return_value=subprocess.CompletedProcess([], 0, '\nRESULT: PASS \n', '')):
                self.assertEqual(gate.g_replay(a), 0)   # the engine replay-gate's own format (gate.py:224)

    def test_replay_finds_pinned_sdk_tool_from_work_dir(self):
        with tempfile.TemporaryDirectory() as d:
            sdk = Path(d) / 'sdk'; tool = sdk / 'tools/gputest/replay-gate/replay-gate'
            tool.parent.mkdir(parents=True); tool.touch()
            build = Path(d) / 'work/build'; build.mkdir(parents=True)
            (build / 'CMakeCache.txt').write_text(f'REXSDK_DIR:PATH={sdk}\n')
            (build / 'rexgpu-replay').touch()
            a = argparse.Namespace(game=[str(build.parent)], replay_tool=None, only=None, out=d)
            with patch.object(gate, 'sh', return_value=subprocess.CompletedProcess([], 0, 'RESULT: PASS', '')) as sh:
                self.assertEqual(gate.g_replay(a), 0)
            self.assertEqual(sh.call_args.args[0], [str(tool), 'check', str(build)])

    def test_speed_csv_has_durations_and_scheduler_summary(self):
        class Fake:
            def __init__(self, out): self.out = out
            def wait_ready(self, timeout): return True
            def alive(self): return True
            def ctl(self, *args): return 'ok'
            def stop(self): pass
            def log(self): return str(Path(self.out) / 'logs' / 'game.log')
            def log_text(self): return ''
        with tempfile.TemporaryDirectory() as d:
            logs = Path(d) / 'logs'; logs.mkdir()
            (logs / 'game.log').write_text('[bench] json {}\n')
            csv = logs / 'frames-test.csv'
            csv.write_text('event,frame_id,time_us,duration_us,warmup\n' + ''.join(   # re-presents are not frames
                f'guest_swap,{i},{i * 16667},0,0\npresent_submit,{i},{i * 16667 + 10},0,0\npresent_submit,{i},{i * 16667 + 9000},0,0\n'
                for i in range(302)))
            a = argparse.Namespace(out=d, route_file='route', ready_timeout=5, game='nfsmw')
            with patch.object(gate, 'route_len', return_value=-20):
                self.assertEqual(gate.g_speedrun(a, Fake(d)), 0)
            import json
            summary = json.loads((Path(d) / 'summary.json').read_text())['summary']
            self.assertEqual(summary['frames'], 301)
            self.assertIn('[bench] json', (Path(d) / 'game.log').read_text())   # runq read_bench input
            self.assertAlmostEqual(summary['fps_avg'], 60, places=2)
            self.assertTrue((Path(d) / 'run/perf.tsv').read_text().startswith('# metal360perf 2'))

    def test_speed_window_runs_from_the_match_line_to_the_route_end(self):
        import datetime
        born = 1_796_429_685_000
        match = datetime.datetime.fromtimestamp((born + 100_000) / 1000).strftime('%Y-%m-%d %H:%M:%S.%f')[:-3]
        log = f'{match} I core t1 [preset] the game\'s client is in a match (cl_ingame)\n'
        window = gate.match_window(f'/x/frames-{born}-77.csv', log, 300)
        self.assertAlmostEqual(window[0], 100_000, delta=1)
        self.assertEqual(window[1], 300_000)
        self.assertIsNone(gate.match_window(f'/x/frames-{born}-77.csv', 'no match here', 300))
        lines = [f'guest_swap,{i},{i * 1_000_000},0,0\n' for i in range(400)]   # one swap a second
        frames = gate.guest_frames(lines, window)
        self.assertEqual((frames[0][0], frames[-1][0], len(frames)), ('100', '300', 201))

    def test_save_unsupported_is_failure(self):
        class Fake:
            def wait_ready(self, timeout): return True
            def ctl(self, *args): return 'error savepoint unavailable'
            def alive(self): return True
            def stop(self): pass
        with tempfile.TemporaryDirectory() as d:
            a = argparse.Namespace(out=d, ready_timeout=5, game='fh1')
            self.assertEqual(gate.g_save(a, Fake()), 1)

    def test_laptop_source_must_match_build_cache(self):
        with tempfile.TemporaryDirectory() as d:
            src = Path(d) / 'source'; src.mkdir(); (src / 'CMakeLists.txt').touch()
            bld = Path(d) / 'build'; bld.mkdir()
            (bld / 'CMakeCache.txt').write_text('CMAKE_HOME_DIRECTORY:INTERNAL=/some/other/source\n')
            r = subprocess.run([sys.executable, str(DEV / 'laptop-check'), '--source', str(src), '--build', str(bld)],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 2)
            self.assertIn('different --source', r.stderr)


class MenuWalk(unittest.TestCase):
    def test_presses_each_menu_rule_and_stops_on_the_goal_screen(self):
        screens = iter(['PRESS START', 'SUPER SPRINT', 'FESTIVAL RACE', 'CAR SELECT'])
        presses = []

        class G:
            def alive(self): return True
            def shot(self, name, screen=False): return next(screens), None
            def ctl(self, text): presses.append(text); return 'ok'

        with patch.object(gate.time, 'sleep'):
            seen, png = gate.menu_walk(G(), lambda text: [{'text': text}], gate.FH1_MENUS, 'car-select', lambda *x: None)
        self.assertEqual(png, 'CAR SELECT')
        self.assertEqual(seen, ['title', 'sign', 'event-card', 'car-select'])
        self.assertEqual(presses, ['press start 200', 'press x 200', 'press a 200'])

if __name__ == '__main__':
    unittest.main()


class LoadGate(unittest.TestCase):
    """The minute after an in-process load must show sound, frames and no fault (12-08 silent-load bug)."""

    @staticmethod
    def wav(path, seconds_loud, seconds_silent, rate=48000):
        from array import array
        import math as m
        loud = array('f', (0.1 * m.sin(i / 7) for i in range(int(seconds_loud * rate) * 2)))
        quiet = array('f', bytes(int(seconds_silent * rate) * 2 * 4))
        with open(path, 'wb') as f:
            f.write(b'\0' * gate.WAV_DATA_START)
            loud.tofile(f)
            quiet.tofile(f)

    def test_silent_or_starved_minute_fails_and_a_playing_one_passes(self):
        log = '[audio] 10 s: 1875 periods pulled; 0 stream periods starved\n' * 6
        with tempfile.TemporaryDirectory() as d:
            w = os.path.join(d, 'mix.wav')
            self.wav(w, 60, 0)
            ok, facts = gate.load_verdict(log, 3500, True, gate.wav_rms_windows(w, 0), 60)
            self.assertTrue(ok, facts)
            self.wav(w, 10, 50)   # the bug: sound stops after the load
            ok, facts = gate.load_verdict(log, 3500, True, gate.wav_rms_windows(w, 0), 60)
            self.assertFalse(ok)
            self.assertIn('-999', facts)
            self.wav(w, 60, 0)
        starved = '[audio] 10 s: 1876 periods pulled; 1845 stream periods starved\n' * 6
        self.assertFalse(gate.load_verdict(starved, 3500, True, [-20.0] * 6, 60)[0])
        self.assertFalse(gate.load_verdict(log, 12, True, [-20.0] * 6, 60)[0], 'frames must advance')
        self.assertFalse(gate.load_verdict(log + 'Guest access violation', 3500, True, [-20.0] * 6, 60)[0])
        self.assertFalse(gate.load_verdict(log, 3500, False, [-20.0] * 6, 60)[0])
        self.assertFalse(gate.load_verdict('', 3500, True, [-20.0] * 6, 60)[0], 'no audio lines proves nothing')


class ShaderCache(unittest.TestCase):
    @staticmethod
    def put_set(folder, body=b'', title='454107D9'):
        """A set in the engine's format (magic, format version big endian, records)."""
        os.makedirs(folder, exist_ok=True)
        open(os.path.join(folder, f'{title}.xsh'), 'wb').write(ShaderCache.XSH + body)
        open(os.path.join(folder, f'{title}.metal.xpso'), 'wb').write(ShaderCache.XPSO + body)

    XSH = b'XESH' + (0x20201219).to_bytes(4, 'big')
    XPSO = b'XEPSXMTL' + (0x20260530).to_bytes(4, 'big')

    @staticmethod
    def rec(i):
        """One 120-byte record that is whole in both formats: .xsh head (hash, 27 ucode dwords) and one .metal.xpso record."""
        return i.to_bytes(8, 'little') + (27).to_bytes(4, 'little') + bytes(108)

    def test_seed_loss_needs_containment_or_a_carry(self):
        # review 12-08 finding 9: allowing the fork seed folders to go needs their records kept somewhere
        with tempfile.TemporaryDirectory() as d:
            old, new, storage = (os.path.join(d, n) for n in ('old.app', 'new.app', 'storage'))
            self.put_set(os.path.join(old, 'Contents/PlugIns/ShaderLibrary.bundle/Contents/Resources/runtime/shader_seed'), body=self.rec(1) + self.rec(2))
            self.put_set(os.path.join(new, 'Contents/Resources/shader_seed'), body=self.rec(2) + self.rec(0) + self.rec(1) + self.rec(2))
            self.put_set(storage, title='4D5307E6')   # another title's list
            self.assertEqual(gate.shader_seed_loss(new, old, storage), {})          # contained, record for record, any order
            self.assertEqual(gate.shader_seed_loss(new, old, None), {})             # fresh profile: containment alone
            self.put_set(os.path.join(new, 'Contents/Resources/shader_seed'), body=self.rec(0))
            self.assertEqual(list(gate.shader_seed_loss(new, old, None)), ['shader-seed-records'])   # nothing carried
            self.assertEqual(list(gate.shader_seed_loss(new, old, storage)), ['shader-seed-records'])   # nowhere
            self.assertEqual(gate.shader_seed_loss(new, old, os.path.join(d, 'none')), {})   # 4e copies it in
            shutil.rmtree(storage)
            self.put_set(storage)
            self.assertEqual(gate.shader_seed_loss(new, old, storage), {})          # 4e merges it

    def test_union_reads_the_legacy_folder_and_says_what_it_left_out(self):
        with tempfile.TemporaryDirectory() as d:
            old, storage = os.path.join(d, 'old.app'), os.path.join(d, 'storage')
            self.put_set(os.path.join(old, 'Contents/MacOS/shader_seed'), self.rec(1))
            self.put_set(storage, self.rec(2), title='4D5307E6')
            note = gate.shader_list_union(old, storage)
            self.assertIn('not carried', note)
            self.assertNotIn('added', note)
            self.assertEqual(open(os.path.join(storage, '4D5307E6.xsh'), 'rb').read(), self.XSH + self.rec(2))
            shutil.rmtree(storage)
            self.put_set(storage, self.rec(2))
            self.assertIn('added', gate.shader_list_union(old, storage))
            self.assertEqual(open(os.path.join(storage, '454107D9.xsh'), 'rb').read(), self.XSH + self.rec(2) + self.rec(1))

    def test_second_start_must_load_what_the_first_saved(self):
        line = '[x] Metal binary archive: loaded {} segment(s) (0 bytes); new pipelines go to a.seg000001.binarchive'
        self.assertEqual(gate.cache_verdict(line.format(0), line.format(3))[0], True)
        self.assertEqual(gate.cache_verdict(line.format(0), line.format(0))[0], False)
        self.assertEqual(gate.cache_verdict('no storage line', line.format(3))[0], False)

    def test_install_moves_bundled_patch_files_to_the_player_folder(self):
        with tempfile.TemporaryDirectory() as d:
            old, new, to = (os.path.join(d, n) for n in ('old.app', 'new.app', 'support/patches'))
            rel = os.path.join('Contents', 'Resources', 'patches')
            os.makedirs(os.path.join(old, rel)); os.makedirs(os.path.join(new, rel))
            for n in ('415608C3 - Cheats.patch.toml', 'shared.patch.toml', 'readme.txt'):
                open(os.path.join(old, rel, n), 'w').write(n)
            open(os.path.join(new, rel, 'shared.patch.toml'), 'w').close()
            self.assertEqual(gate.patch_carry(old, new, to), ['415608C3 - Cheats.patch.toml'])
            self.assertEqual(open(os.path.join(to, '415608C3 - Cheats.patch.toml')).read(), '415608C3 - Cheats.patch.toml')
            self.assertEqual(gate.patch_carry(old, new, to), [])   # never overwrites the player's copy

    def test_install_carries_a_newer_cache_only(self):
        with tempfile.TemporaryDirectory() as d:
            src, to = os.path.join(d, 'old'), os.path.join(d, 'new')
            self.assertEqual(gate.cache_carry(src, to), '')
            os.makedirs(src); open(os.path.join(src, 'a'), 'w').close(); os.utime(os.path.join(src, 'a'), (2000, 2000))
            self.assertTrue(gate.cache_carry(src, to).startswith('no carry'))   # no shader set pair: never carried
            for n, head in (('415608C3.xsh', ShaderCache.XSH), ('415608C3.metal.xpso', ShaderCache.XPSO)):
                f = os.path.join(src, n); open(f, 'wb').write(head); os.utime(f, (2000, 2000))
            self.assertEqual(gate.cache_carry(src, to), 'carry')
            os.makedirs(to); open(os.path.join(to, 'b'), 'w').close(); os.utime(os.path.join(to, 'b'), (1000, 1000))
            self.assertEqual(gate.cache_carry(src, to), 'carry')
            os.utime(os.path.join(to, 'b'), (3000, 3000))
            self.assertNotEqual(gate.cache_carry(src, to), 'carry')


class DefaultSettings(unittest.TestCase):
    def test_planted_default_settings_are_caught_when_read_and_pass_when_ignored(self):
        with tempfile.TemporaryDirectory() as d:
            hostile = gate.plant_hostile_defaults(d, 'bo2')
            self.assertTrue(Path(d, 'home/Library/Application Support/bo2/bo2.toml').is_file())
            self.assertEqual(gate.hostile_read(hostile, 'I hid Script pads: 1 from other.route'), '')
            self.assertIn('pad script', gate.hostile_read(hostile, f'I hid Script pads: 1 from {hostile[0]}'))
            os.makedirs(hostile[1])
            self.assertIn('user folder', gate.hostile_read(hostile, ''))

    def test_only_new_app_support_folders_named_after_the_app_count(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d, 'Library/Application Support'); root.mkdir(parents=True)
            (root / 'old').mkdir()
            with patch.object(gate, 'HOME', d):
                before = set(os.listdir(root))
                (root / 'bo2').mkdir(); (root / 'other-stream').mkdir()
                self.assertEqual(gate.new_appsupport_folders(before, {'bo2', 'old'}), ['bo2'])


class ShotTimeline(unittest.TestCase):
    def test_short_fade_is_fine_but_staying_black_is_not(self):
        g = gate
        fade = [(60, 120, 40), (70, 2, 0), (80, 130, 50)]
        self.assertEqual(g.black_stretch(fade, 10), (10, True))
        stall = [(60, 120, 40), (70, 2, 0), (80, 1, 0), (90, 0, 0)]
        self.assertEqual(g.black_stretch(stall, 10), (30, False))

    def test_failed_captures_are_no_picture(self):
        # review 12-08 finding 17: the first look worked, every later capture failed; the timeline keeps each scheduled
        # look, so the end is not the first picture and the failed stretch counts in full
        rows = [(60, 120, 40), (70, None, None), (80, None, None), (90, None, None)]
        self.assertEqual(gate.black_stretch(rows, 10), (30, False))

    def test_shot_timeline_records_failed_looks(self):
        class G:
            n = 0
            def alive(self): return True
            def shot(self, name):
                G.n += 1
                return ('x.png', (120, 40)) if G.n == 1 else (None, None)
            def log_text(self): return ''
            def stop(self): pass
        with tempfile.TemporaryDirectory() as d:
            a = argparse.Namespace(every=1, until=2, max_black=10, out=d, game='nfsmw')
            self.assertEqual(gate.shot_timeline(a, G(), 0), 1)
            self.assertEqual(open(os.path.join(d, 'shots', 'timeline.tsv')).read(), '0\t120\t40\n1\tnone\tnone\n2\tnone\tnone\n')

    def test_hung_capture_counts_its_real_time(self):
        # review 12-08b finding 9: the t065 look hangs 60 s (its control timeout), then the game recovers; the old loop
        # fired t070..t120 back to back on the recovered frame and saw a 5 s black stretch
        class Clock:
            now = 0.0
            def monotonic(self): return Clock.now
            def sleep(self, s): Clock.now += max(0, s)
        class G:
            def alive(self): return True
            def shot(self, name):
                Clock.now += 60 if name == 't065' else 0.5
                return (None, None) if name == 't065' else ('x.png', (120, 40))
            def log_text(self): return ''
            def stop(self): pass
        with tempfile.TemporaryDirectory() as d, patch.object(gate, 'time', Clock()):
            a = argparse.Namespace(every=5, until=120, max_black=10, out=d, game='nfsmw')
            self.assertEqual(gate.shot_timeline(a, G(), 60), 1)
            self.assertIn('longest black 60s', open(os.path.join(d, 'gate.txt')).read())
        self.assertEqual(gate.black_stretch([(60, 120, 40, 60.5), (65, None, None, 125), (125, 120, 40, 125.5)], 5), (60, True))

    def test_zero_interval_is_refused(self):
        r = subprocess.run([sys.executable, os.path.join(ROOT, 'harness', 'gates', 'gate.py'), 'shot', 'nfsmw', '--every', '0'],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)
        self.assertIn('positive number of seconds', r.stderr)

    def test_zero_max_black_reaches_the_queued_gate(self):
        a = argparse.Namespace(gate='shot', game='nfsmw', every=5, until=60, max_black=0, env=[], no_seed=True)
        args = gate.inner_args(a, '/unused')
        self.assertEqual(args[args.index('--max-black') + 1], '0')

    def test_negative_interval_is_refused(self):
        r = subprocess.run([sys.executable, os.path.join(ROOT, 'harness', 'gates', 'gate.py'), 'shot', 'nfsmw', '--every', '-5'],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)
        self.assertIn('positive number of seconds', r.stderr)


class QueueVerdict(unittest.TestCase):
    """review 12-08e #9 and #11: a gate PASS counts only with the queue's own success, and the bundled-seed gate checks
    every archive variant and the queued marker."""

    def child_pass(self, gates, rc):
        """A runq stub whose job writes PASS for each gate (the --sub dirs of `all`, else the job's out) and exits rc."""
        def submit(args, name, app, out, klass, timeout, **kw):
            dirs = args[args.index('--sub') + 1].split(',') if '--sub' in args else [out]
            for d, g in zip(dirs, gates):
                gate.out_line('PASS', g, 'nfsmw', 'child', d, d)
            return subprocess.CompletedProcess([], rc, 'invalid: thermal throttling', '')
        return patch.object(gate, 'runq_submit', side_effect=submit)

    def records(self, d):
        return [r for r in gate.install_guard.gate_records(d) if r.get('verdict') == 'PASS']

    def test_invalid_queue_result_overrides_a_child_pass(self):
        with tempfile.TemporaryDirectory() as d:
            a = argparse.Namespace(gate='drive', game='nfsmw', app='/fake/Game.app', out=d, now=False, klass='perf',
                                   job_timeout=2, env=[], no_seed=True)
            with patch.object(gate, 'check_app'), self.child_pass(['drive'], 2):
                self.assertEqual(gate.queue_gate(a), 1)
            self.assertEqual(self.records(d), [])
            kept = list(Path(d).glob('*/gate.child.json'))
            self.assertEqual(len(kept), 1)   # the child's own result stays as a diagnostic
            with patch.object(gate, 'check_app'), self.child_pass(['drive'], 0):
                self.assertEqual(gate.queue_gate(a), 0)
            self.assertEqual(len(self.records(d)), 1)

    def test_invalid_queue_result_overrides_all_children(self):
        with tempfile.TemporaryDirectory() as d:
            a = argparse.Namespace(gate='all', game='nfsmw', app='/fake/Game.app', out=d, route='r', klass='perf',
                                   job_timeout=60, env=[], no_seed=True, ready_timeout=20, now=False)
            with patch.object(gate, 'check_app'), patch.object(gate, 'resolve_route', return_value='/route'), \
                    patch.object(gate, 'route_len', return_value=10), self.child_pass(gate.ALL_GATES, 2) as submit:
                self.assertNotEqual(gate.g_all(a), 0)
            self.assertEqual(self.records(d), [])
            # the children write inside this attempt's folder, so two runs sharing --out never read each other's
            args, out = submit.call_args.args[0], submit.call_args.args[3]
            for sub in args[args.index('--sub') + 1].split(','):
                self.assertTrue(sub.startswith(out + os.sep), (sub, out))

    def test_bo2_seed_needs_the_queue_verdict(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, 'logs')); os.makedirs(os.path.join(d, 'run'))
            Path(d, 'logs', 'bo2-1.log').write_text('log'); Path(d, 'run', 'perf.tsv').write_text('perf')
            a = argparse.Namespace(gate='seed', game='bo2', app='/fake/BO2.app', out=d, route=None)
            with patch.object(gate, 'check_app'), patch.object(gate, 'resolve_route', return_value='/route'), \
                    patch.object(gate, 'seed_verdict', return_value=(True, 'hitches 0')), \
                    patch.object(gate, 'sh', return_value=subprocess.CompletedProcess([], 2, 'invalid: contention', '')):
                self.assertEqual(gate.g_seed(a), 1)
            self.assertIn('runq exit 2', Path(d, 'gate.txt').read_text())

    class Log:
        def __init__(self, text, marker=True, queued=99):
            self.text, self.marker, self.queued = text, marker, queued
        def wait_ready(self, _):
            return True
        def wait_log(self, *_):
            return self.marker
        def log_text(self):
            return self.text + (f'[shader-seed] queued {self.queued} pipelines behind the game\'s own\n' if self.marker else '')
        def alive(self):
            return True
        def stop(self):
            pass

    STAGED = ('[shader-prebuild] 10 shaders, 4 binary archives staged from /fixture/shader_prebuild (key a-b)\n'
              '[shader-seed] /fixture/shader_seed: 5 new shaders, 99 pipelines to create (0 already stored, 0 skipped) in 3 ms\n')
    A = '[shader-prebuild] rtv-bindless: 2 of 2 shipped archives installed as segments\n'

    def seed(self, log):
        with tempfile.TemporaryDirectory() as d:
            return gate.g_bundle_seed(argparse.Namespace(ready_timeout=1, game='gears', out=d), log)

    def test_bundle_seed_checks_every_variant_and_the_queued_marker(self):
        ok = self.STAGED + self.A + '[shader-prebuild] rtv-bindless.ns1: 2 of 2 shipped archives installed as segments\n'
        self.assertEqual(self.seed(self.Log(ok)), 0)
        self.assertEqual(self.seed(self.Log(ok, marker=False)), 1)   # the seed pipelines were never queued
        self.assertEqual(self.seed(self.Log(ok, queued=0)), 1)   # queued, but none of them (review core-features #8)
        zero = self.STAGED + self.A + '[shader-prebuild] rtv-bindless.ns1: 0 of 2 shipped archives installed as segments\n'
        self.assertEqual(self.seed(self.Log(zero)), 1)   # a variant that installed nothing
        short = self.STAGED + self.A   # 2 of the 4 staged archives installed
        self.assertEqual(self.seed(self.Log(short)), 1)
