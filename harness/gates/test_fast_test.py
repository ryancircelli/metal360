# SPDX-License-Identifier: 0BSD
"""Offline unit tests for harness/gates/fast_test.py and gate.py fast-test subcommands."""

from __future__ import annotations

import json
from pathlib import Path
import plistlib
import socket
import subprocess
import sys
import tempfile
import unittest

GATES_DIR = Path(__file__).resolve().parent
if str(GATES_DIR) not in sys.path:
    sys.path.insert(0, str(GATES_DIR))

import fast_test  # noqa: E402


def _make_fake_app(app_path: Path, binary_bytes: bytes = b'bin-v1', frameworks_dylib: bool = False) -> Path:
    contents = app_path / 'Contents'
    macos = contents / 'MacOS'
    macos.mkdir(parents=True, exist_ok=True)
    with open(contents / 'Info.plist', 'wb') as f:
        plistlib.dump(
            {
                'CFBundleIdentifier': 'com.metal360.test.bo2',
                'CFBundleExecutable': 'bo2-launcher',
                'Metal360Game': 'bo2',
                'Metal360SupportName': 'bo2-test',
            },
            f,
        )
    (macos / 'bo2-launcher').write_bytes(binary_bytes)
    if frameworks_dylib:
        fw = contents / 'Frameworks'
        fw.mkdir(parents=True, exist_ok=True)
        (fw / 'librex_core.dylib').write_bytes(b'old-fw-core')
        (fw / 'librex_gpu.dylib').write_bytes(b'old-fw-gpu')
    else:
        (macos / 'librex_core.dylib').write_bytes(b'old-macos-core')
    return app_path


class PickFreePortOffsetTests(unittest.TestCase):
    def test_skips_offset_with_bound_engine_solo_port(self):
        # Solo mode binds offset + 0..16 (3074 maps to offset + 16).
        base = fast_test.pick_free_port_offset(start=31000, step=1000, max_tries=15, fallback=None)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as blocker:
            blocker.bind(('0.0.0.0', base + 16))
            picked = fast_test.pick_free_port_offset(start=base, step=1000, max_tries=10, fallback=None)
        self.assertNotEqual(picked, base)
        self.assertGreaterEqual(picked, base + 1000)

    def test_skips_offset_with_bound_multi_instance_port(self):
        # Multi-instance (instances=2) also probes privileged block at offset + 256..287.
        base = fast_test.pick_free_port_offset(
            start=33000, step=1000, max_tries=15, instances=2, fallback=None
        )
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as blocker:
            blocker.bind(('0.0.0.0', base + 256 + 16))
            picked = fast_test.pick_free_port_offset(
                start=base, step=1000, max_tries=10, instances=2, fallback=None
            )
        self.assertNotEqual(picked, base)

    def test_returns_safe_fallback_or_raises_when_fallback_none(self):
        base = fast_test.pick_free_port_offset(start=32000, step=1000, max_tries=15, fallback=None)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as blocker:
            blocker.bind(('0.0.0.0', base + 16))
            self.assertEqual(
                fast_test.pick_free_port_offset(start=base, step=1000, max_tries=1),
                fast_test.FALLBACK_PORT_OFFSET,
            )
            with self.assertRaises(RuntimeError):
                fast_test.pick_free_port_offset(start=base, step=1000, max_tries=1, fallback=None)


class PersistentCloneTests(unittest.TestCase):
    def test_reuse_same_fingerprint_and_invalidate_on_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_fake_app(root / 'src' / 'BO2 Zombies.app', b'binary-v1')
            clone_dir = root / 'clones'

            mgr = fast_test.PersistentClone(src, clone_dir)
            first = mgr.prepare()
            self.assertFalse(first['reused'])
            self.assertFalse(first['warmed'])
            self.assertTrue(Path(first['clone_app']).is_dir())
            self.assertTrue(Path(first['meta_path']).is_file())

            # Mark warmed and drop a marker file to prove reuse does not recreate the clone.
            mgr.mark_warmed()
            marker = Path(first['clone_app']) / 'Contents' / 'Resources' / 'warm-marker.txt'
            marker.parent.mkdir(parents=True, exist_ok=True)
            marker.write_text('kept', encoding='utf-8')

            second = fast_test.prepare_persistent_clone(src, clone_dir)
            self.assertTrue(second['reused'])
            self.assertTrue(second['warmed'])
            self.assertEqual(second['fingerprint'], first['fingerprint'])
            self.assertTrue(marker.is_file())

            # Mutate source binary -> fingerprint changes -> clone is replaced cleanly.
            (src / 'Contents' / 'MacOS' / 'bo2-launcher').write_bytes(b'binary-v2-changed')
            third = fast_test.prepare_persistent_clone(src, clone_dir)
            self.assertFalse(third['reused'])
            self.assertFalse(third['warmed'])
            self.assertNotEqual(third['fingerprint'], first['fingerprint'])
            self.assertFalse(marker.exists())
            self.assertEqual(
                (Path(third['clone_app']) / 'Contents' / 'MacOS' / 'bo2-launcher').read_bytes(),
                b'binary-v2-changed',
            )

    def test_accepts_direct_app_destination(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_fake_app(root / 'src' / 'Game.app', b'v1')
            dest_app = root / 'persistent' / 'Game-Clone.app'
            res = fast_test.prepare_persistent_clone(src, dest_app)
            self.assertEqual(Path(res['clone_app']), dest_app)
            self.assertFalse(res['reused'])
            res2 = fast_test.prepare_persistent_clone(src, dest_app)
            self.assertTrue(res2['reused'])

    def test_swapped_or_mutated_clone_is_never_reused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_fake_app(root / 'src' / 'BO2.app', b'v1', frameworks_dylib=True)
            clone_dir = root / 'clones'
            first = fast_test.prepare_persistent_clone(src, clone_dir)
            self.assertFalse(first['reused'])

            sdk_build = root / 'sdk-build'
            sdk_build.mkdir()
            (sdk_build / 'librex_core.dylib').write_bytes(b'swapped-core')

            def ok_sign(cmd: list[str]) -> subprocess.CompletedProcess:
                return subprocess.CompletedProcess(cmd, 0, stdout='', stderr='')

            fast_test.swap_engine_dylibs(
                first['clone_app'],
                sdk_build,
                codesign_runner=ok_sign,
                running_pids_fn=lambda _app: set(),
            )
            # PersistentClone must NOT misreport a swapped clone as unmodified reused.
            after_swap = fast_test.prepare_persistent_clone(src, clone_dir)
            self.assertFalse(after_swap['reused'])
            self.assertEqual(
                (Path(after_swap['clone_app']) / 'Contents' / 'Frameworks' / 'librex_core.dylib').read_bytes(),
                b'old-fw-core',
            )
            self.assertFalse((clone_dir / fast_test.DYLIB_SWAP_META_FILENAME).exists())

            # Out-of-band mutation of the clone binary also invalidates reuse.
            (Path(after_swap['clone_app']) / 'Contents' / 'MacOS' / 'bo2-launcher').write_bytes(b'tampered')
            after_tamper = fast_test.prepare_persistent_clone(src, clone_dir)
            self.assertFalse(after_tamper['reused'])


class DylibSwapTests(unittest.TestCase):
    def test_dry_run_makes_no_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clone_app = _make_fake_app(root / 'BO2.app', frameworks_dylib=False)
            sdk_build = root / 'sdk-build'
            (sdk_build / 'lib').mkdir(parents=True)
            (sdk_build / 'lib' / 'librex_core.dylib').write_bytes(b'new-core')

            res = fast_test.swap_engine_dylibs(clone_app, sdk_build, dry_run=True)
            self.assertTrue(res['dry_run'])
            self.assertFalse(res['codesigned'])
            self.assertEqual(len(res['swapped']), 1)
            self.assertEqual(
                (clone_app / 'Contents' / 'MacOS' / 'librex_core.dylib').read_bytes(),
                b'old-macos-core',
            )
            self.assertFalse(Path(res['meta_path']).exists())

    def test_real_swap_matches_bundle_layout_and_runs_codesign(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clone_app = _make_fake_app(root / 'BO2.app', frameworks_dylib=True)
            sdk_build = root / 'sdk-build'
            (sdk_build / 'out').mkdir(parents=True)
            (sdk_build / 'out' / 'librex_core.dylib').write_bytes(b'fresh-core-v2')
            (sdk_build / 'out' / 'librex_gpu.dylib').write_bytes(b'fresh-gpu-v2')
            # Stray test lib not present in bundle must NOT be scooped into the clone.
            (sdk_build / 'out' / 'librex_stray_test.dylib').write_bytes(b'stray')

            signed_cmds: list[list[str]] = []
            fixed_calls: list[tuple[Path, bool, str]] = []

            def fake_codesign(cmd: list[str]) -> subprocess.CompletedProcess:
                signed_cmds.append(cmd)
                return subprocess.CompletedProcess(cmd, 0, stdout='', stderr='')

            def fake_fix(tmp_path: Path, in_frameworks: bool, dylib_name: str) -> None:
                # Must operate on the staging temp file, not the live destination.
                self.assertNotEqual(tmp_path.name, dylib_name)
                fixed_calls.append((tmp_path, in_frameworks, dylib_name))

            res = fast_test.swap_engine_dylibs(
                clone_app,
                sdk_build,
                dry_run=False,
                codesign_runner=fake_codesign,
                running_pids_fn=lambda _app: set(),
                macho_fixer=fake_fix,
            )
            self.assertFalse(res['dry_run'])
            self.assertTrue(res['codesigned'])
            self.assertEqual(len(res['swapped']), 2)
            self.assertEqual(len(fixed_calls), 2)
            self.assertTrue(all(in_fw for _, in_fw, _ in fixed_calls))
            self.assertFalse((clone_app / 'Contents' / 'Frameworks' / 'librex_stray_test.dylib').exists())
            self.assertFalse((clone_app / 'Contents' / 'MacOS' / 'librex_stray_test.dylib').exists())
            self.assertEqual(
                (clone_app / 'Contents' / 'Frameworks' / 'librex_core.dylib').read_bytes(),
                b'fresh-core-v2',
            )
            self.assertEqual(
                (clone_app / 'Contents' / 'Frameworks' / 'librex_gpu.dylib').read_bytes(),
                b'fresh-gpu-v2',
            )
            # 2 dylibs + 1 bundle re-sign
            self.assertEqual(len(signed_cmds), 3)
            for cmd in signed_cmds:
                self.assertEqual(cmd[:4], ['codesign', '--force', '--sign', '-'])
            self.assertEqual(signed_cmds[-1][4], str(clone_app))

            meta = json.loads(Path(res['meta_path']).read_text(encoding='utf-8'))
            self.assertIn('engine_sha', meta)
            self.assertIn('timestamp', meta)
            self.assertEqual(len(meta['swapped']), 2)

    def test_codesign_failure_raises(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clone_app = _make_fake_app(root / 'BO2.app')
            sdk_build = root / 'sdk-build'
            sdk_build.mkdir()
            (sdk_build / 'librex_core.dylib').write_bytes(b'fresh')

            def failing_codesign(cmd: list[str]) -> subprocess.CompletedProcess:
                return subprocess.CompletedProcess(cmd, 1, stdout='', stderr='signing error')

            with self.assertRaises(RuntimeError):
                fast_test.swap_engine_dylibs(
                    clone_app,
                    sdk_build,
                    dry_run=False,
                    codesign_runner=failing_codesign,
                    running_pids_fn=lambda _app: set(),
                )

    def test_refuses_swap_while_clone_running(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            clone_app = _make_fake_app(root / 'BO2.app')
            sdk_build = root / 'sdk-build'
            sdk_build.mkdir()
            (sdk_build / 'librex_core.dylib').write_bytes(b'fresh')

            with self.assertRaisesRegex(RuntimeError, 'running'):
                fast_test.swap_engine_dylibs(
                    clone_app,
                    sdk_build,
                    dry_run=False,
                    running_pids_fn=lambda _app: {4242},
                )
            self.assertEqual(
                (clone_app / 'Contents' / 'MacOS' / 'librex_core.dylib').read_bytes(),
                b'old-macos-core',
            )


class SavepointRegistryTests(unittest.TestCase):
    def test_exact_match_and_stale_rejection(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            reg = root / 'savepoints'
            src_sp = root / 'captured.rexsp'
            src_sp.write_bytes(b'REXSP-DATA')

            stored = fast_test.register_savepoint_fixture(
                reg, 'bo2', 'abc12345def67890', 'town4', src_sp, engine_sha='deadbeef1234', forced=0
            )
            self.assertEqual(
                stored,
                fast_test.savepoint_fixture_path(reg, 'bo2', 'abc12345def67890', 'town4'),
            )
            self.assertEqual(
                fast_test.find_matching_savepoint(reg, 'bo2', 'abc12345def67890', 'town4'),
                stored,
            )
            self.assertEqual(
                fast_test.find_matching_savepoint(
                    reg, 'bo2', 'abc12345def67890', 'town4', engine_sha='deadbeef1234'
                ),
                stored,
            )
            # Stale build fingerprint or mismatched engine SHA must be rejected.
            self.assertIsNone(
                fast_test.find_matching_savepoint(reg, 'bo2', '9999999999999999', 'town4')
            )
            self.assertIsNone(
                fast_test.find_matching_savepoint(
                    reg, 'bo2', 'abc12345def67890', 'town4', engine_sha='other-sha'
                )
            )
            # Non-zero forced count cannot be registered.
            with self.assertRaises(ValueError):
                fast_test.register_savepoint_fixture(
                    reg, 'bo2', 'abc12345def67890', 'town4', src_sp, forced=1
                )
            # Tampered sidecar with forced != 0 is rejected on lookup.
            meta_path = fast_test.savepoint_meta_path(stored)
            meta = json.loads(meta_path.read_text(encoding='utf-8'))
            meta['forced'] = 2
            meta_path.write_text(json.dumps(meta), encoding='utf-8')
            self.assertIsNone(
                fast_test.find_matching_savepoint(reg, 'bo2', 'abc12345def67890', 'town4')
            )

    def test_rejects_unsafe_tokens(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                fast_test.savepoint_fixture_path(tmp, '../bo2', 'fp1', 'town4')


class GateCliIntegrationTests(unittest.TestCase):
    def test_clone_prepare_and_dylib_swap_dry_run_cli(self):
        gate_py = GATES_DIR / 'gate.py'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_fake_app(root / 'src' / 'BO2 Zombies.app', b'cli-v1')
            dest = root / 'clones' / 'BO2 Zombies.app'
            sdk_build = root / 'sdk-build'
            sdk_build.mkdir()
            (sdk_build / 'librex_core.dylib').write_bytes(b'cli-new-dylib')

            r1 = subprocess.run(
                [sys.executable, str(gate_py), 'clone-prepare', '--app', str(src), '--dest', str(dest)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr + r1.stdout)
            self.assertIn('PASS clone-prepare app created', r1.stdout)

            r2 = subprocess.run(
                [sys.executable, str(gate_py), 'clone-prepare', '--app', str(src), '--dest', str(dest)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr + r2.stdout)
            self.assertIn('PASS clone-prepare app reused', r2.stdout)

            r3 = subprocess.run(
                [
                    sys.executable,
                    str(gate_py),
                    'dylib-swap',
                    '--app',
                    str(dest),
                    '--sdk-build',
                    str(sdk_build),
                    '--dry-run',
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r3.returncode, 0, r3.stderr + r3.stdout)
            self.assertIn('PASS dylib-swap app dry-run 1 dylib(s)', r3.stdout)

    def test_savepoints_cli_list_register_get_and_resolve(self):
        import gate

        gate_py = GATES_DIR / 'gate.py'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = _make_headless_or_basic_app(root / 'BO2.app')
            sp_dir = root / 'savepoints'
            src_sp = root / 'town4.rexsp'
            src_sp.write_bytes(b'REXSP-GOLDEN')

            r_empty = subprocess.run(
                [sys.executable, str(gate_py), 'savepoints', 'list', '--savepoints-dir', str(sp_dir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_empty.returncode, 0, r_empty.stderr + r_empty.stdout)
            self.assertIn('PASS savepoints all listed 0 golden savepoint(s)', r_empty.stdout)

            r_reg = subprocess.run(
                [
                    sys.executable,
                    str(gate_py),
                    'savepoints',
                    'register',
                    'bo2',
                    '--scene',
                    'town4',
                    '--file',
                    str(src_sp),
                    '--app',
                    str(app),
                    '--engine-sha',
                    'd347126f',
                    '--savepoints-dir',
                    str(sp_dir),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_reg.returncode, 0, r_reg.stderr + r_reg.stdout)
            self.assertIn('PASS savepoints bo2 registered scene=town4', r_reg.stdout)

            r_list = subprocess.run(
                [sys.executable, str(gate_py), 'savepoints', 'list', 'bo2', '--savepoints-dir', str(sp_dir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_list.returncode, 0, r_list.stderr + r_list.stdout)
            self.assertIn('bo2\ttown4\t', r_list.stdout)
            self.assertIn('PASS savepoints bo2 listed 1 golden savepoint(s)', r_list.stdout)

            r_get = subprocess.run(
                [
                    sys.executable,
                    str(gate_py),
                    'savepoints',
                    'get',
                    'bo2',
                    'town4',
                    '--app',
                    str(app),
                    '--savepoints-dir',
                    str(sp_dir),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_get.returncode, 0, r_get.stderr + r_get.stdout)
            self.assertIn('PASS savepoints bo2 found scene=town4', r_get.stdout)

            # Resolve by scene name and by explicit path.
            resolved_by_name = gate.resolve_savepoint_path('town4', 'bo2', str(app), str(sp_dir))
            self.assertTrue(Path(resolved_by_name).is_file())
            self.assertEqual(
                Path(gate.resolve_savepoint_path(str(src_sp), 'bo2', str(app), str(sp_dir))).resolve(),
                src_sp.resolve(),
            )

            # apply_savepoint_env sets REX_KERNEL_LOAD_SAVEPOINT without clobbering explicit override.
            env = {}
            gate.apply_savepoint_env(env, resolved_by_name)
            self.assertEqual(env['REX_KERNEL_LOAD_SAVEPOINT'], resolved_by_name)
            env_explicit = {'REX_KERNEL_LOAD_SAVEPOINT': '/custom/other.rexsp'}
            gate.apply_savepoint_env(env_explicit, resolved_by_name)
            self.assertEqual(env_explicit['REX_KERNEL_LOAD_SAVEPOINT'], '/custom/other.rexsp')

            # Unknown scene fails cleanly.
            with self.assertRaises(FileNotFoundError):
                gate.resolve_savepoint_path('nonexistent_scene', 'bo2', str(app), str(sp_dir))

    def test_resolve_clone_app_preserves_swapped_clone(self):
        import gate

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_fake_app(root / 'src' / 'BO2.app', b'v1', frameworks_dylib=True)
            clone_dir = root / 'clones'
            prepared = gate.resolve_clone_app(str(clone_dir), str(src), explicit_src=True)
            self.assertTrue(Path(prepared).is_dir())

            sdk_build = root / 'sdk-build'
            sdk_build.mkdir()
            (sdk_build / 'librex_core.dylib').write_bytes(b'swapped-engine')

            def ok_sign(cmd: list[str]) -> subprocess.CompletedProcess:
                return subprocess.CompletedProcess(cmd, 0, stdout='', stderr='')

            fast_test.swap_engine_dylibs(
                prepared,
                sdk_build,
                codesign_runner=ok_sign,
                running_pids_fn=lambda _app: set(),
            )
            # When --app is omitted (explicit_src=False), --clone preserves the swapped clone.
            kept = gate.resolve_clone_app(str(clone_dir), str(src), explicit_src=False)
            self.assertEqual(kept, prepared)
            self.assertEqual(
                (Path(kept) / 'Contents' / 'Frameworks' / 'librex_core.dylib').read_bytes(),
                b'swapped-engine',
            )


def _make_headless_or_basic_app(app_path: Path) -> Path:
    return _make_fake_app(app_path, b'headless_active')


class CpuTierTests(unittest.TestCase):
    def test_wrap_cpu_tier_modes(self):
        base = ['/path/to/game', '--flag']
        self.assertEqual(fast_test.wrap_cpu_tier(base, 'normal', env={}), base)
        self.assertEqual(
            fast_test.wrap_cpu_tier(base, 'utility', env={}),
            ['/usr/bin/taskpolicy', '-c', 'utility', '/path/to/game', '--flag'],
        )
        e_core = fast_test.wrap_cpu_tier(base, 'e-core', env={})
        self.assertEqual(
            e_core,
            ['/usr/bin/taskpolicy', '-c', 'background', '/path/to/game', '--flag'],
        )
        self.assertNotIn('-b', e_core)

    def test_env_fallback_and_cli_precedence(self):
        base = ['/path/to/game']
        self.assertEqual(fast_test.resolve_cpu_tier(None, env={}), 'normal')
        self.assertEqual(fast_test.resolve_cpu_tier(None, env={'METAL360_CPU_TIER': 'e-core'}), 'e-core')
        self.assertEqual(
            fast_test.wrap_cpu_tier(base, None, env={'METAL360_CPU_TIER': 'utility'}),
            ['/usr/bin/taskpolicy', '-c', 'utility', '/path/to/game'],
        )
        # Explicit CLI tier overrides METAL360_CPU_TIER.
        self.assertEqual(
            fast_test.resolve_cpu_tier('normal', env={'METAL360_CPU_TIER': 'e-core'}),
            'normal',
        )
        self.assertEqual(
            fast_test.wrap_cpu_tier(base, 'normal', env={'METAL360_CPU_TIER': 'e-core'}),
            base,
        )

    def test_invalid_cpu_tier_rejected(self):
        with self.assertRaises(ValueError):
            fast_test.resolve_cpu_tier('turbo', env={})
        with self.assertRaises(ValueError):
            fast_test.resolve_cpu_tier(None, env={'METAL360_CPU_TIER': 'bogus'})
        with self.assertRaises(ValueError):
            fast_test.wrap_cpu_tier(['/bin/echo'], 'invalid', env={})

        gate_py = GATES_DIR / 'gate.py'
        r = subprocess.run(
            [sys.executable, str(gate_py), 'savepoints', 'list', '--cpu-tier', 'bogus'],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 2)
        self.assertIn('invalid cpu tier', r.stderr)

    def test_game_launch_wraps_command_and_records_metadata(self):
        import os
        from unittest import mock
        import gate

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = _make_headless_or_basic_app(root / 'BO2.app')
            captured = {}

            class FakeProc:
                pid = 77777

                def poll(self):
                    return None

            def fake_popen(cmd, env=None, **kwargs):
                captured['cmd'] = list(cmd)
                return FakeProc()

            with mock.patch.dict(os.environ, {}, clear=False), \
                 mock.patch.object(gate, 'prepare_headless_clone'), \
                 mock.patch.object(gate.subprocess, 'Popen', side_effect=fake_popen):
                os.environ.pop('METAL360_CPU_TIER', None)
                gate.Game(str(app), str(root / 'run-normal'), 'bo2', seed=False, cpu_tier='normal')
                self.assertEqual(captured['cmd'][0], str(app / 'Contents' / 'MacOS' / 'bo2-launcher'))

                gate.Game(str(app), str(root / 'run-ecore'), 'bo2', seed=False, cpu_tier='e-core')
                self.assertEqual(captured['cmd'][:3], ['/usr/bin/taskpolicy', '-c', 'background'])
                self.assertEqual(captured['cmd'][3], str(app / 'Contents' / 'MacOS' / 'bo2-launcher'))

            # Control-cache keys must separate normal vs e-core runs.
            k_norm = gate.control_key('bo2', str(app), 'town4', cpu_tier='normal')
            k_ecore = gate.control_key('bo2', str(app), 'town4', cpu_tier='e-core')
            self.assertNotEqual(k_norm, k_ecore)

            # gate.json records cpu_tier.
            out_dir = root / 'gate-out'
            gate.out_line('PASS', 'boot', 'bo2', 'ok', str(out_dir), out=str(out_dir), cpu_tier='e-core')
            meta = json.loads((out_dir / 'gate.json').read_text(encoding='utf-8'))
            self.assertEqual(meta['cpu_tier'], 'e-core')

    def test_quiet_mode_defaults_cpu_tier_and_respects_overrides(self):
        with tempfile.TemporaryDirectory() as tmp:
            flag = Path(tmp) / 'quiet'
            # Off by default when no flag and no env.
            self.assertFalse(fast_test.is_quiet_mode(env={}, flag_path=flag))
            self.assertEqual(fast_test.resolve_cpu_tier(None, env={}, flag_path=flag), 'normal')

            # METAL360_QUIET=1 activates quiet mode -> defaults to e-core.
            self.assertTrue(fast_test.is_quiet_mode(env={'METAL360_QUIET': '1'}, flag_path=flag))
            self.assertEqual(
                fast_test.resolve_cpu_tier(None, env={'METAL360_QUIET': '1'}, flag_path=flag),
                'e-core',
            )

            # Flag file activates quiet mode -> defaults to e-core.
            flag.write_text('', encoding='utf-8')
            self.assertTrue(fast_test.is_quiet_mode(env={}, flag_path=flag))
            self.assertEqual(fast_test.resolve_cpu_tier(None, env={}, flag_path=flag), 'e-core')

            # METAL360_QUIET=0 overrides flag file -> normal.
            self.assertFalse(fast_test.is_quiet_mode(env={'METAL360_QUIET': '0'}, flag_path=flag))
            self.assertEqual(
                fast_test.resolve_cpu_tier(None, env={'METAL360_QUIET': '0'}, flag_path=flag),
                'normal',
            )

            # Explicit --cpu-tier or METAL360_CPU_TIER overrides quiet mode.
            self.assertEqual(
                fast_test.resolve_cpu_tier('normal', env={'METAL360_QUIET': '1'}, flag_path=flag),
                'normal',
            )
            self.assertEqual(
                fast_test.resolve_cpu_tier('utility', env={}, flag_path=flag),
                'utility',
            )
            self.assertEqual(
                fast_test.resolve_cpu_tier(None, env={'METAL360_CPU_TIER': 'normal'}, flag_path=flag),
                'normal',
            )


if __name__ == '__main__':
    unittest.main()
