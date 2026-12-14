#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Tests the runq sync safety rules using only temporary directories."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

MODULE_PATH = Path(__file__).with_name('sync_runq.py')
spec = importlib.util.spec_from_file_location('sync_runq', MODULE_PATH)
sync_runq = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync_runq)


class SyncRunqTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.target = self.root / 'spool' / 'bin'
        self.source.mkdir()
        self.target.mkdir(parents=True)
        self.baseline = self.root / 'baseline.json'
        self.state = self.root / 'spool' / '.metal360-runq-sync.json'
        (self.source / 'runq').write_text('force-low-power power_mode_hands_off\n')
        (self.source / 'runq_live.py').write_text('live helper\n')
        (self.source / 'live_session.py').write_text(
            "import sys\n# REX_HID_SCRIPT_FILE\n"
            "if '--check-harness-import' in sys.argv: print('harness import OK')\n")
        (self.source / 'boot_test.sh').write_text('#!/bin/bash\nCFBundleExecutable\n')
        for name in ('runq', 'boot_test.sh'):
            (self.source / name).chmod(0o755)

    def tearDown(self):
        self.temp.cleanup()

    def digest(self, path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def test_dry_run_does_not_write(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=False)
        self.assertFalse(self.state.exists())
        self.assertFalse((self.target / 'runq.pre-metal360-runq-home').exists())
        self.assertEqual((self.target / 'runq').read_text(), 'old runq')

    def test_first_sync_accepts_only_pinned_baseline_and_backs_up(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        for name in sync_runq.SYNC_FILES:
            self.assertEqual((self.target / name).read_bytes(), (self.source / name).read_bytes())
            self.assertEqual((self.target / (name + sync_runq.BACKUP_SUFFIX)).read_text(), 'old ' + name)
        self.assertTrue((self.target / 'buildq').is_symlink())
        self.assertEqual(os_readlink(self.target / 'buildq'), 'runq')
        self.assertEqual(json.loads(self.state.read_text())['files']['runq'], self.digest(self.source / 'runq'))

    def test_untracked_installed_edit_refuses_before_any_write(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        (self.target / 'live_session.py').write_text('manual edit')
        with self.assertRaisesRegex(ValueError, 'has edits not in repo/last sync'):
            sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        self.assertEqual((self.target / 'runq').read_text(), 'old runq')
        self.assertFalse((self.target / 'runq.pre-metal360-runq-home').exists())
        self.assertFalse(self.state.exists())

    def test_last_synced_copy_allows_next_repo_update(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        (self.source / 'runq').write_text('force-low-power power_mode_hands_off new version\n')
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        self.assertEqual((self.target / 'runq').read_bytes(), (self.source / 'runq').read_bytes())
        self.assertEqual((self.target / 'runq.pre-metal360-runq-home').read_text(), 'old runq')

    def test_failed_publication_rolls_back_and_retry_from_new_source_succeeds(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
            if name in ('runq', 'boot_test.sh'):
                (self.target / name).chmod(0o755)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        original = sync_runq.atomic_copy
        calls = 0

        def fail_second(source, target):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise OSError('simulated interrupted publication')
            original(source, target)

        with patch.object(sync_runq, 'atomic_copy', side_effect=fail_second):
            with self.assertRaisesRegex(OSError, 'simulated interrupted publication'):
                sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        for name in sync_runq.SYNC_FILES:
            self.assertEqual((self.target / name).read_text(), 'old ' + name)
        for name in ('runq', 'boot_test.sh'):
            self.assertEqual((self.target / name).stat().st_mode & 0o777, 0o755)
        self.assertFalse(self.state.exists())
        (self.source / 'runq').write_text('force-low-power power_mode_hands_off newer source\n')
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        self.assertEqual((self.target / 'runq').read_bytes(), (self.source / 'runq').read_bytes())

    def test_failed_buildq_swap_rollback_removes_backup_and_allows_retry(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        buildq = self.target / 'buildq'
        buildq.write_text('legacy buildq')
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        original = sync_runq.atomic_write

        def fail_receipt(path, data):
            if path == self.state:
                raise OSError('simulated receipt write failure')
            return original(path, data)

        with patch.object(sync_runq, 'atomic_write', side_effect=fail_receipt):
            with self.assertRaisesRegex(OSError, 'simulated receipt write failure'):
                sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        self.assertEqual(buildq.read_text(), 'legacy buildq')
        self.assertFalse((self.target / ('buildq' + sync_runq.BACKUP_SUFFIX)).exists())
        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)
        self.assertTrue(buildq.is_symlink())

    def test_journal_restores_executable_modes(self):
        for name in sync_runq.SYNC_FILES:
            path = self.target / name
            path.write_text('old ' + name)
            path.chmod(0o755 if name in ('runq', 'boot_test.sh') else 0o644)
        journal = {
            'version': 2,
            'files': {name: sync_runq.encode_previous(self.target / name) for name in sync_runq.SYNC_FILES},
            'buildq': sync_runq.encode_previous(self.target / 'buildq'),
            'state': sync_runq.encode_previous(self.state),
        }
        journal_path = self.target.parent / sync_runq.JOURNAL_NAME
        sync_runq.atomic_write(journal_path, json.dumps(journal).encode())
        (self.target / 'runq').write_text('partially published')
        sync_runq.recover_interrupted_sync(self.target, self.state)
        for name in ('runq', 'boot_test.sh'):
            self.assertEqual((self.target / name).stat().st_mode & 0o777, 0o755)

    def test_retry_recovers_durable_journal_after_interrupted_publication(self):
        for name in sync_runq.SYNC_FILES:
            (self.target / name).write_text('old ' + name)
        self.baseline.write_text(json.dumps({'files': {n: self.digest(self.target / n) for n in sync_runq.SYNC_FILES}}))
        journal = {
            'version': 2,
            'files': {name: sync_runq.encode_previous(self.target / name) for name in sync_runq.SYNC_FILES},
            'buildq': sync_runq.encode_previous(self.target / 'buildq'),
            'state': sync_runq.encode_previous(self.state),
        }
        journal_path = self.target.parent / sync_runq.JOURNAL_NAME
        sync_runq.atomic_write(journal_path, json.dumps(journal).encode())
        sync_runq.atomic_copy(self.source / 'runq', self.target / 'runq')

        sync_runq.sync(self.source, self.target, self.baseline, self.state, apply=True)

        self.assertFalse(journal_path.exists())
        for name in sync_runq.SYNC_FILES:
            self.assertEqual((self.target / name).read_bytes(), (self.source / name).read_bytes())

    def test_legacy_journal_refuses_without_deleting_buildq_backup(self):
        backup = self.target / ('buildq' + sync_runq.BACKUP_SUFFIX)
        backup.write_text('preexisting buildq backup')
        (self.target / 'runq').write_text('partially published')
        journal_path = self.target.parent / sync_runq.JOURNAL_NAME
        journal_path.write_text(json.dumps({'files': {'runq': {'bytes': 'b2xk'}},
                                             'buildq': None, 'state': None}))
        with self.assertRaisesRegex(ValueError, 'legacy runq sync journal'):
            sync_runq.recover_interrupted_sync(self.target, self.state)
        self.assertEqual(backup.read_text(), 'preexisting buildq backup')
        self.assertEqual((self.target / 'runq').read_text(), 'partially published')
        self.assertTrue(journal_path.exists())

    def test_applied_live_session_resolves_harness_from_sync_receipt(self):
        source = Path(__file__).resolve().parent / 'runq-home'
        target = self.target.parent / 'installed' / 'bin'
        target.mkdir(parents=True)
        state = target.parent / '.metal360-runq-sync.json'
        sync_runq.sync(source, target, self.root / 'missing-baseline.json', state, apply=True)
        receipt = json.loads(state.read_text())
        self.assertEqual(receipt['repo_root'], str(Path(__file__).resolve().parents[2]))
        result = subprocess.run([sys.executable, '-I', str(target / 'live_session.py'), '--check-harness-import'],
                                capture_output=True, text=True, env=dict(os.environ, RUNQ_SPOOL=str(target.parent)))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('harness import OK', result.stdout)


def os_readlink(path):
    import os
    return os.readlink(path)


if __name__ == '__main__':
    unittest.main(verbosity=2)
