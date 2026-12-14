# SPDX-License-Identifier: 0BSD
"""End-to-end tests of gate.py install (g_install itself) on fake signed bundles in temp dirs, with a fault injected at
each step. Every test asserts the same invariants: the old app is intact and launchable at its path, the user's save is
byte-identical, nothing stray is left beside the app, and the folder lock is free."""
import argparse, fcntl, hashlib, json, os, plistlib, shutil, subprocess, sys, tempfile, time, unittest
from unittest import mock
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gate
ig = gate.install_guard   # gate.py loads its own copy of install_guard; patch that one

NAME = 'Need for Speed Most Wanted.app'
EXE = 'Need for Speed Most Wanted'
SAVE = 'B13EBABEBABEBABE/454107D9/00000001/NAME/NAME'


GAME_BIN = None   # a real Mach-O (sleeps), built once in setUpClass: the game executable inside the bundle


def make_app(path, version, plist_extra):
    files = {f'MacOS/{EXE}': b'#!/bin/sh\n"$(dirname "$0")/nfsmw" "$@"\n', 'MacOS/nfsmw': open(GAME_BIN, 'rb').read(),
             'MacOS/libusb-1.0.dylib': b'usb', 'Resources/AppIcon.icns': b'icon', 'Resources/runtime/version': version}
    for rel, data in files.items():
        f = os.path.join(path, 'Contents', rel)
        os.makedirs(os.path.dirname(f), exist_ok=True)
        open(f, 'wb').write(data)
        if rel.startswith('MacOS/') and not rel.endswith('.dylib'):
            os.chmod(f, 0o755)
    with open(os.path.join(path, 'Contents', 'Info.plist'), 'wb') as f:
        plistlib.dump(dict({'CFBundleExecutable': EXE, 'CFBundleIdentifier': 'io.github.test.nfsmw-360'}, **plist_extra), f)
    subprocess.run(['codesign', '-s', '-', '-f', '--deep', path], check=True, capture_output=True)
    return path


def tree(path):
    """{relative path: md5 + mode} of every file, the byte-identity of a bundle or folder."""
    out = {}
    for root, _, names in os.walk(path):
        for n in names:
            p = os.path.join(root, n)
            with open(p, 'rb') as f:
                out[os.path.relpath(p, path)] = (hashlib.md5(f.read()).hexdigest(), os.stat(p).st_mode)
    return out


class E2E(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        global GAME_BIN
        cls.top = tempfile.TemporaryDirectory()
        t = cls.top.name
        GAME_BIN = f'{t}/game'
        subprocess.run(['cc', '-x', 'c', '-o', GAME_BIN, '-'], input=b'#include <unistd.h>\nint main(void){sleep(30);return 0;}\n', check=True)
        subprocess.run(['git', 'init', '-q', '--bare', '-b', 'main', f'{t}/origin.git'], check=True)
        subprocess.run(['git', 'clone', '-q', f'{t}/origin.git', f'{t}/repo'], check=True, capture_output=True)
        g = ['git', '-C', f'{t}/repo', '-c', 'user.name=t', '-c', 'user.email=t@t']
        subprocess.run(g + ['commit', '-q', '--allow-empty', '-m', 'x'], check=True)
        subprocess.run(g + ['push', '-q', 'origin', 'HEAD:main'], check=True, capture_output=True)
        cls.repo = f'{t}/repo'

    @classmethod
    def tearDownClass(cls):
        cls.top.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        r = self.tmp.name
        self.dest_dir = os.path.join(r, 'Launchers (test) [x+y]')   # spaces, brackets and + would break a pgrep regex
        os.makedirs(self.dest_dir)
        self.dest = os.path.join(self.dest_dir, NAME)
        self.support = os.path.join(r, 'Application Support')
        self.save = os.path.join(self.support, 'nfsmw-360', SAVE)
        os.makedirs(os.path.dirname(self.save))
        open(self.save, 'wb').write(os.urandom(4096))
        open(os.path.join(self.support, 'nfsmw-360', 'settings.ini'), 'w').write('a=1\n')
        make_app(self.dest, b'old', {'RexSupportFolder': 'nfsmw-360'})
        self.new = make_app(os.path.join(r, 'cand', 'nfsmw.app'), b'new', {'Metal360Game': 'nfsmw', 'Metal360SupportName': 'nfsmw-360'})
        self.old_tree, self.support_tree = tree(self.dest), tree(self.support)
        self.runs = os.path.join(r, 'runs')
        self.record_gates(self.new)
        env = mock.patch.dict(os.environ, {'METAL360_SUPPORT_ROOT': self.support})
        env.start(); self.addCleanup(env.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def record_gates(self, app):
        build = ig.fingerprint(app)
        for g in ('boot', 'guide', 'open', 'cache', 'drive'):
            os.makedirs(os.path.join(self.runs, f'{g}-{build}'), exist_ok=True)
            json.dump(dict(verdict='PASS', gate=g, game='nfsmw', build=build), open(os.path.join(self.runs, f'{g}-{build}', 'gate.json'), 'w'))

    def install(self, **kw):
        n = len(os.listdir(self.tmp.name))
        a = argparse.Namespace(game='nfsmw', app=self.new, dest=self.dest_dir, out=os.path.join(self.tmp.name, f'out{n}'),
                               repo=self.repo, integration='origin/main', head='HEAD', allow_loss=[], runs=[self.runs],
                               dry_run=False, restore_dir=None, migrate_support=False)
        vars(a).update(kw)
        rc = gate.g_install(a)
        self.out = a.out
        return rc, open(os.path.join(a.out, 'gate.txt')).read()

    def restored(self, rel, out=None):
        """rel inside the one attempt folder this install made under its restore dir."""
        base = os.path.join(out or self.out, 'restore')
        attempts = os.listdir(base)
        self.assertEqual(len(attempts), 1, attempts)
        return os.path.join(base, attempts[0], rel)

    # invariants
    def assertLockFree(self):
        fd = os.open(self.dest_dir, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)

    def assertOldIntact(self, extra_entries=()):
        self.assertEqual(tree(self.dest), self.old_tree)
        self.assertTrue(os.access(os.path.join(self.dest, 'Contents', 'MacOS', EXE), os.X_OK))
        self.assertEqual(subprocess.run(['codesign', '--verify', '--deep', '--strict', self.dest]).returncode, 0)
        self.assertEqual(tree(self.support), self.support_tree)
        self.assertEqual(sorted(os.listdir(self.dest_dir)), sorted([NAME, *extra_entries]))
        self.assertLockFree()

    # the happy paths
    def test_install_swaps_and_keeps_user_files(self):
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertEqual(tree(self.dest), tree(self.new))
        self.assertEqual(tree(self.support), self.support_tree)
        self.assertEqual(os.listdir(self.dest_dir), [NAME])
        self.assertEqual(tree(self.restored(NAME)), self.old_tree)
        self.assertLockFree()

    def test_first_install_needs_no_save(self):
        shutil.rmtree(self.dest)
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertEqual(tree(self.dest), tree(self.new))

    # faults, one per step
    def test_rename_in_fails(self):
        real = os.rename
        def rename(s, d):
            if os.path.basename(s).startswith(f'.{NAME}.staged-') and d == self.dest:
                raise OSError(28, 'No space left on device')
            return real(s, d)
        with mock.patch.object(ig.os, 'rename', rename):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('installed app untouched', line)
        self.assertOldIntact()

    def verify_fails_on_dest(self, during=None):
        """The check after the swap fails; during() runs first, in the window where the new build is live."""
        real = ig.launch_problems
        def problems(app, manifest=None):
            if app != self.dest:
                return real(app, manifest)
            if during:
                during()
            return ['forced']
        return mock.patch.object(ig, 'launch_problems', problems)

    def test_verify_fails_after_swap_rolls_back(self):
        with self.verify_fails_on_dest():
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('post-swap verification failed', line)
        self.assertOldIntact()

    def test_rollback_also_fails_names_the_old_app_and_blocks_next_install(self):
        real = os.rename
        def rename(s, d):
            if '.rollback-' in s and d == self.dest:
                raise OSError(1, 'Operation not permitted')
            return real(s, d)
        with self.verify_fails_on_dest(), mock.patch.object(ig.os, 'rename', rename):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('ROLLBACK FAILED', line)
        parked = [n for n in os.listdir(self.dest_dir) if '.rollback-' in n]
        self.assertEqual(len(parked), 1)
        self.assertIn(os.path.join(self.dest_dir, parked[0]), line)
        self.assertEqual(tree(os.path.join(self.dest_dir, parked[0])), self.old_tree)
        self.assertEqual(tree(self.support), self.support_tree)
        self.assertEqual(tree(self.restored(NAME)), self.old_tree)
        self.assertLockFree()
        rc, line = self.install()   # the next install must refuse and must not delete the parked old app
        self.assertEqual(rc, 1)
        self.assertIn('interrupted-install', line)
        self.assertEqual(tree(os.path.join(self.dest_dir, parked[0])), self.old_tree)

    def cp_fails(self, match):
        real = subprocess.run
        def run(cmd, *args, **kw):
            if cmd[0] == 'cp' and match(cmd[-1]):
                os.makedirs(os.path.join(cmd[-1], 'Contents'), exist_ok=True)   # a partial copy, then the disk is full
                raise subprocess.CalledProcessError(1, cmd, stderr='No space left on device')
            return real(cmd, *args, **kw)
        return mock.patch.object(gate.subprocess, 'run', run)

    def test_disk_full_while_staging(self):
        with self.cp_fails(lambda d: '.staged-' in d):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('installed app untouched', line)
        self.assertOldIntact()

    def test_disk_full_on_restore_copy(self):
        with self.cp_fails(lambda d: d.endswith(NAME) and '/restore/' in d):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertOldIntact()

    def test_disk_full_on_support_backup(self):
        with self.cp_fails(lambda d: 'support-nfsmw-360' in d):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertOldIntact()

    def test_process_appears_between_check_and_swap(self):
        with mock.patch.object(ig, 'running_pids', side_effect=[[], ['4242']]):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('immediately before swap', line)
        self.assertOldIntact()

    def test_real_running_game_is_seen(self):
        macos = os.path.join(self.dest, 'Contents', 'MacOS')
        # the launcher script (sh, path only in its command line) with its game child, and the game started as ./nfsmw
        # (path only in the executable, not the command line); the folder name has spaces, brackets and '+'
        procs = [subprocess.Popen([os.path.join(macos, EXE)], start_new_session=True),
                 subprocess.Popen(['./nfsmw'], cwd=macos, start_new_session=True)]
        try:
            time.sleep(0.3)
            seen = ig.running_pids(self.dest)
            for p in procs:
                self.assertIn(str(p.pid), seen)
            rc, line = self.install()
        finally:
            for p in procs:
                os.killpg(p.pid, 9); p.wait()
        self.assertEqual(rc, 1)
        self.assertIn('is running', line)
        self.assertOldIntact()

    def test_save_changed_during_install(self):
        real = subprocess.run
        def run(cmd, *args, **kw):
            if cmd[0] == 'cp' and '.staged-' in cmd[-1]:
                open(self.save, 'ab').write(b'played')   # the game saved after the snapshot
                self.support_tree = tree(self.support)
            return real(cmd, *args, **kw)
        with mock.patch.object(gate.subprocess, 'run', run):
            rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('missing or changed', line)
        self.assertOldIntact()

    def test_save_missing_refuses(self):
        os.remove(self.save)
        self.support_tree = tree(self.support)
        rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('required support file missing: **/NAME/NAME', line)
        self.assertOldIntact()

    def test_old_app_names_no_support_folder_refuses(self):
        info = os.path.join(self.dest, 'Contents', 'Info.plist')
        p = plistlib.load(open(info, 'rb')); del p['RexSupportFolder']; plistlib.dump(p, open(info, 'wb'))
        subprocess.run(['codesign', '-s', '-', '-f', '--deep', self.dest], check=True, capture_output=True)
        self.old_tree = tree(self.dest)
        rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('support folder not found', line)
        self.assertOldIntact()

    def test_new_app_not_launchable_refused(self):
        os.chmod(os.path.join(self.new, 'Contents', 'MacOS', EXE), 0o644)
        rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('not executable', line)
        self.assertOldIntact()

    def test_lock_held_by_another_install(self):
        fd = os.open(self.dest_dir, os.O_RDONLY)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            rc, line = self.install()
        finally:
            os.close(fd)
        self.assertEqual(rc, 1)
        self.assertIn('another install holds the lock', line)
        self.assertOldIntact()

    def test_leftover_from_crashed_install_refused_and_kept(self):
        left = os.path.join(self.dest_dir, f'.{NAME}.rollback-{os.getpid()}')
        os.makedirs(left)
        rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('interrupted-install', line)
        self.assertOldIntact(extra_entries=[os.path.basename(left)])

    # support folder changes
    def new_with_support(self, name):
        shutil.rmtree(self.new)
        self.new = make_app(self.new, b'new', {'Metal360Game': 'nfsmw', 'Metal360SupportName': name})
        self.record_gates(self.new)

    def test_support_change_refused_without_flag(self):
        self.new_with_support('nfsmw-new')
        rc, line = self.install()
        self.assertEqual(rc, 1)
        self.assertIn('support-folder', line)
        self.assertOldIntact()

    def test_migration_copies_save(self):
        self.new_with_support('nfsmw-new')
        rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 0, line)
        self.assertEqual(open(os.path.join(self.support, 'nfsmw-new', SAVE), 'rb').read(), open(self.save, 'rb').read())
        self.assertEqual(tree(os.path.join(self.support, 'nfsmw-360')), tree(self.restored('support-nfsmw-360')))

    def test_migration_never_copies_over_newer_data(self):
        self.new_with_support('nfsmw-new')
        newer = os.path.join(self.support, 'nfsmw-new', SAVE)
        os.makedirs(os.path.dirname(newer)); open(newer, 'wb').write(b'newer career')
        os.utime(newer, (time.time() + 60, time.time() + 60))
        self.support_tree = tree(self.support)
        rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1)
        self.assertIn('newer data', line)
        self.assertOldIntact()

    # review 12-06 (D5, D6)
    def old_patch_app(self):
        shutil.rmtree(self.dest)
        make_app(self.dest, b'old', {'RexSupportFolder': 'nfsmw-360'})
        f = os.path.join(self.dest, 'Contents', 'Resources', 'patches', 'X.patch.toml')
        os.makedirs(os.path.dirname(f)); open(f, 'w').write('cheat\n')
        subprocess.run(['codesign', '-s', '-', '-f', '--deep', self.dest], check=True, capture_output=True)
        self.old_tree = tree(self.dest)
        return dict(allow_loss=['dir:Resources/patches,file:Resources/patches/X.patch.toml'])

    def test_carries_wait_for_the_swap(self):
        kw = self.old_patch_app()
        with self.verify_fails_on_dest():
            rc, line = self.install(**kw)
        self.assertEqual(rc, 1, line)
        self.assertOldIntact()   # support folder untouched: no patch carried before a commit that did not happen

    def test_carries_after_a_good_swap(self):
        rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 0, line)
        self.assertEqual(open(os.path.join(self.support, 'nfsmw-360', 'patches', 'X.patch.toml')).read(), 'cheat\n')

    def test_metal360_upgrade_without_a_save_installs_and_guards_every_file(self):
        shutil.rmtree(self.dest)
        make_app(self.dest, b'old', {'Metal360Game': 'nfsmw', 'Metal360SupportName': 'nfsmw-360'})
        os.remove(self.save)
        self.old_tree = tree(self.dest)
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertIn('1 user file(s) snapshotted', line)   # settings.ini, guarded although no manifest glob names it


    # review 12-08 finding 5: the restore folder
    def test_restore_dir_naming_the_install_folder_is_refused(self):
        rc, line = self.install(restore_dir=self.dest_dir)
        self.assertEqual(rc, 1, line)
        self.assertIn('overlaps the installed app', line)
        self.assertOldIntact()

    def test_restore_dir_inside_a_support_folder_is_refused(self):
        rc, line = self.install(restore_dir=os.path.join(self.support, 'nfsmw-360', 'r'))
        self.assertEqual(rc, 1, line)
        self.assertIn('overlaps the old support folder', line)
        self.assertOldIntact()

    def test_reused_restore_dir_keeps_earlier_recovery_copies(self):
        rd = os.path.join(self.tmp.name, 'rd')
        rc, line = self.install(restore_dir=rd)
        self.assertEqual(rc, 0, line)
        rc, line = self.install(restore_dir=rd)   # same build again: its restore copy is the new app
        self.assertEqual(rc, 0, line)
        attempts = sorted(os.listdir(rd))
        self.assertEqual(len(attempts), 2, attempts)
        self.assertIn(self.old_tree, [tree(os.path.join(rd, x, NAME)) for x in attempts])
        self.assertTrue(all(os.path.isdir(os.path.join(rd, x, 'support-nfsmw-360')) for x in attempts))

    # review 12-08 finding 4: migration is staged and published with the app, or not at all
    def migration_setup(self):
        """New support folder nfsmw-new already holds an older, different save and an older shader cache; the old
        folder holds a newer valid shader set, so both the migration and the cache carry would change nfsmw-new."""
        self.new_with_support('nfsmw-new')
        dst = os.path.join(self.support, 'nfsmw-new')
        os.makedirs(os.path.join(dst, os.path.dirname(SAVE)))
        open(os.path.join(dst, SAVE), 'wb').write(b'older career')
        os.makedirs(os.path.join(dst, 'cache', 'shaders'))
        open(os.path.join(dst, 'cache', 'shaders', 'old.bin'), 'wb').write(b'old cache')
        for f in (os.path.join(dst, SAVE), os.path.join(dst, 'cache', 'shaders', 'old.bin')):
            os.utime(f, (time.time() - 3600, time.time() - 3600))
        sh = os.path.join(self.support, 'nfsmw-360', 'cache', 'shaders', 'shareable')
        os.makedirs(sh)
        E2E.put_set(sh, E2E.rec(9))
        self.support_tree = tree(self.support)

    def assertSupportUntouched(self):
        self.assertEqual(tree(self.support), self.support_tree)
        self.assertEqual(sorted(os.listdir(self.support)), ['nfsmw-360', 'nfsmw-new'])

    def test_migration_publishes_with_the_app(self):
        self.migration_setup()
        rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 0, line)
        dst = os.path.join(self.support, 'nfsmw-new')
        self.assertEqual(open(os.path.join(dst, SAVE), 'rb').read(), open(self.save, 'rb').read())
        self.assertTrue(os.path.isfile(os.path.join(dst, 'cache', 'shaders', 'shareable', '454107D9.xsh')))
        self.assertEqual(sorted(os.listdir(self.support)), ['nfsmw-360', 'nfsmw-new'])
        self.assertEqual(open(self.restored(os.path.join('support-nfsmw-new', SAVE)), 'rb').read(), b'older career')

    def test_late_process_refusal_leaves_both_support_folders(self):
        self.migration_setup()
        with mock.patch.object(ig, 'running_pids', side_effect=[[], ['4242']]):
            rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('immediately before swap', line)
        self.assertOldIntact()
        self.assertSupportUntouched()

    def test_rollback_after_swap_leaves_both_support_folders(self):
        self.migration_setup()
        with self.verify_fails_on_dest():
            rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('post-swap verification failed', line)
        self.assertOldIntact()
        self.assertSupportUntouched()

    def test_disk_full_during_migration_leaves_both_support_folders(self):
        self.migration_setup()
        real = shutil.copytree
        def copytree(src, dst, *args, **kw):
            os.makedirs(os.path.join(dst, os.path.dirname(SAVE)), exist_ok=True)
            open(os.path.join(dst, SAVE), 'wb').write(b'half')   # partial copy, then the disk is full
            raise OSError(28, 'No space left on device')
        with mock.patch.object(ig.shutil, 'copytree', copytree):
            rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('installed app untouched', line)
        self.assertOldIntact()
        self.assertSupportUntouched()

    def test_support_folder_in_use_is_refused(self):
        held = os.path.join(self.support, 'nfsmw-360', 'settings.ini')
        p = subprocess.Popen([sys.executable, '-c', f'f = open({held!r}); import time; time.sleep(60)'])
        try:
            time.sleep(0.5)
            rc, line = self.install()
        finally:
            p.kill(); p.wait()
        self.assertEqual(rc, 1, line)
        self.assertIn(f'(pids {p.pid})', line)
        self.assertOldIntact()

    # review 12-08 finding 7: an allowed fresh profile installs the same way it dry-runs, and copies nothing
    def test_fresh_profile_dry_run_and_commit_agree(self):
        self.new_with_support('nfsmw-new')
        rc_dry, line = self.install(allow_loss=['support-folder'], dry_run=True)
        self.assertEqual(rc_dry, 0, line)
        rc, line = self.install(allow_loss=['support-folder'])
        self.assertEqual(rc, 0, line)
        self.assertIn('fresh profile', line)
        self.assertEqual(tree(self.dest), tree(self.new))
        self.assertEqual(tree(self.support), self.support_tree)   # old folder untouched, nothing copied into nfsmw-new
        self.assertFalse(os.path.exists(os.path.join(self.support, 'nfsmw-new')))

    def test_unreviewed_support_change_is_refused_by_dry_run_too(self):
        self.new_with_support('nfsmw-new')
        rc, line = self.install(dry_run=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('support-folder', line)

    def test_forza_manifest_allows_the_fresh_profile(self):
        self.assertEqual(ig.reviewed({'support-folder': '', 'bundle-id': ''}, ig.load_manifest('fh1')), {'support-folder', 'bundle-id'})


    # review 12-08 finding 9: the manifest's PlugIns allowance holds only when the old seed records are kept
    def test_old_seed_records_kept_nowhere_are_refused(self):
        shutil.rmtree(self.dest)
        make_app(self.dest, b'old', {'RexSupportFolder': 'nfsmw-360'})
        plug = os.path.join(self.dest, 'Contents', 'PlugIns', 'ShaderLibrary.bundle', 'Contents')
        seed = os.path.join(plug, 'Resources', 'runtime', 'shader_seed')
        os.makedirs(seed)
        with open(os.path.join(plug, 'Info.plist'), 'wb') as f:
            plistlib.dump({'CFBundleIdentifier': 'io.github.test.shaders', 'CFBundlePackageType': 'BNDL'}, f)
        self.put_set(seed, self.rec(1))
        subprocess.run(['codesign', '-s', '-', '-f', '--deep', self.dest], check=True, capture_output=True)
        storage = os.path.join(self.support, 'nfsmw-360', 'cache', 'shaders', 'shareable')   # another format version
        os.makedirs(storage)
        self.put_set(storage, b'', other=True)
        self.old_tree, self.support_tree = tree(self.dest), tree(self.support)
        rc, line = self.install()
        self.assertEqual(rc, 1, line)
        self.assertIn('shader-seed-records', line)
        self.assertOldIntact()


    # review 12-08b: shader lists in the engine's record format; carries staged with the swap; fresh profile untouched
    @staticmethod
    def rec(i):
        """One 120-byte record, whole in both formats (.xsh head with 27 ucode dwords; one .metal.xpso record)."""
        return i.to_bytes(8, 'little') + (27).to_bytes(4, 'little') + bytes(108)

    XSH = b'XESH' + (0x20201219).to_bytes(4, 'big')        # the engine's headers: magic, format version (big endian)
    XPSO = b'XEPSXMTL' + (0x20260530).to_bytes(4, 'big')

    @staticmethod
    def put_set(folder, body, other=False, title='454107D9'):
        """A set in the engine's format; other: a later format version (headers differ in the last byte)."""
        os.makedirs(folder, exist_ok=True)
        bump = lambda h: h[:-1] + bytes([h[-1] + 1]) if other else h
        open(f'{folder}/{title}.xsh', 'wb').write(bump(E2E.XSH) + body)
        open(f'{folder}/{title}.metal.xpso', 'wb').write(bump(E2E.XPSO) + body)

    def seed_old(self, body):
        """The installed fork app ships a shader list in its PlugIns bundle."""
        plug = os.path.join(self.dest, 'Contents', 'PlugIns', 'ShaderLibrary.bundle', 'Contents')
        self.put_set(os.path.join(plug, 'Resources', 'runtime', 'shader_seed'), body)
        with open(os.path.join(plug, 'Info.plist'), 'wb') as f:
            plistlib.dump({'CFBundleIdentifier': 'io.github.test.shaders', 'CFBundlePackageType': 'BNDL'}, f)
        subprocess.run(['codesign', '-s', '-', '-f', '--deep', self.dest], check=True, capture_output=True)
        self.old_tree = tree(self.dest)

    def seed_new(self, body):
        self.put_set(os.path.join(self.new, 'Contents', 'Resources', 'shader_seed'), body)
        subprocess.run(['codesign', '-s', '-', '-f', '--deep', self.new], check=True, capture_output=True)
        self.record_gates(self.new)

    # finding 6: a carry that fails leaves the old app installed, and a retry still carries the old app's files
    def test_failed_carry_keeps_the_old_app_and_a_retry_carries(self):
        kw = self.old_patch_app()
        real = shutil.copy2
        def copy2(src, dst, *a, **k):
            if src.endswith('.patch.toml'):
                raise OSError(28, 'No space left on device')
            return real(src, dst, *a, **k)
        with mock.patch.object(gate.shutil, 'copy2', copy2):
            rc, line = self.install(**kw)
        self.assertEqual(rc, 1, line)
        self.assertIn('installed app untouched', line)
        self.assertOldIntact()
        self.assertEqual(ig.leftovers(os.path.join(self.support, 'nfsmw-360')), [])
        rc, line = self.install(**kw)
        self.assertEqual(rc, 0, line)
        self.assertEqual(open(os.path.join(self.support, 'nfsmw-360', 'patches', 'X.patch.toml')).read(), 'cheat\n')

    # finding 7: a fresh profile gets nothing from the old app, and the old shipped list must be in the new app's
    def test_fresh_profile_gets_no_carry(self):
        self.seed_old(self.rec(1))
        self.new_with_support('nfsmw-new')
        self.seed_new(self.rec(0) + self.rec(1))
        rc, line = self.install(allow_loss=['support-folder'])
        self.assertEqual(rc, 0, line)
        self.assertEqual(tree(self.support), self.support_tree)
        self.assertFalse(os.path.exists(os.path.join(self.support, 'nfsmw-new')))

    def test_fresh_profile_refuses_an_old_list_the_new_app_lacks(self):
        self.seed_old(self.rec(1))
        self.new_with_support('nfsmw-new')
        self.seed_new(self.rec(0))
        rc, line = self.install(allow_loss=['support-folder'])
        self.assertEqual(rc, 1, line)
        self.assertIn('shader-seed-records', line)
        self.assertOldIntact()

    # finding 4: on --migrate-support the seed check reads the cache step 4c carries in, not the one it replaces
    def test_migration_seed_check_reads_the_carried_cache(self):
        self.seed_old(self.rec(1))
        self.new_with_support('nfsmw-new')
        self.seed_new(self.rec(0))
        self.put_set(os.path.join(self.support, 'nfsmw-360', 'cache', 'shaders', 'shareable'), self.rec(2), title='4D5307E6')  # other title
        self.support_tree = tree(self.support)
        rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('shader-seed-records', line)
        self.assertOldIntact()

    # finding 4: installing the same lists again does not grow the owner's stored list
    def test_repeat_installs_keep_each_record_once(self):
        self.seed_old(self.rec(1) + self.rec(2))
        storage = os.path.join(self.support, 'nfsmw-360', 'cache', 'shaders', 'shareable')
        self.put_set(storage, self.rec(1) + self.rec(1) + self.rec(3))
        self.seed_new(self.rec(1) + self.rec(2) + self.rec(3))
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        want = self.XSH + self.rec(1) + self.rec(3) + self.rec(2)
        self.assertEqual(open(f'{storage}/454107D9.xsh', 'rb').read(), want)
        shutil.rmtree(self.dest); shutil.copytree(self.new, self.dest, symlinks=True)   # next update replaces this app
        self.seed_new(self.rec(1) + self.rec(2) + self.rec(3) + self.rec(4))
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertEqual(open(f'{storage}/454107D9.xsh', 'rb').read(), want)


    # review 12-08d finding 1: a symlink in a support folder (the owner's BO2 DLC folder links into the build tree) is
    # never written or deleted through, stays as it is with its target, and its files are guarded like the rest
    def link(self, folder, rel, files):
        """folder/rel becomes a symlink to a shared folder outside every support folder holding files."""
        shared = os.path.join(self.tmp.name, 'shared', rel.replace('/', '_'))
        for n, data in files.items():
            os.makedirs(os.path.dirname(os.path.join(shared, n)), exist_ok=True)
            open(os.path.join(shared, n), 'wb').write(data)
        at = os.path.join(self.support, folder, rel)
        os.makedirs(os.path.dirname(at), exist_ok=True)
        os.symlink(shared, at)
        self.support_tree = tree(self.support)
        return at, shared, tree(shared)

    def assertLinkIntact(self, at, shared, before):
        self.assertTrue(os.path.islink(at), at)
        self.assertEqual(os.readlink(at), shared)
        self.assertEqual(tree(shared), before)

    def test_late_refusal_leaves_a_linked_destination_profile(self):
        # migration: nfsmw-new links PROFILE to shared storage; nfsmw-360 holds a newer save at the same path
        self.migration_setup()
        prof = os.path.dirname(SAVE)
        shutil.rmtree(os.path.join(self.support, 'nfsmw-new', prof))   # the profile there is the link, not a folder
        at, shared, before = self.link('nfsmw-new', prof, {'NAME': b'shared career'})
        os.utime(os.path.join(shared, 'NAME'), (time.time() - 7200, time.time() - 7200))
        before = tree(shared)
        with mock.patch.object(ig, 'running_pids', side_effect=[[], ['4242']]):
            rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertIn('symlink', line)
        self.assertLinkIntact(at, shared, before)
        self.assertOldIntact()

    def test_linked_folder_survives_late_refusal_and_install(self):
        at, shared, before = self.link('nfsmw-360', 'content/00000002', {'dlc/pack.bin': b'dlc', 'dlc/x': b'y'})
        with mock.patch.object(ig, 'running_pids', side_effect=[[], ['4242']]):
            rc, line = self.install()
        self.assertEqual(rc, 1, line)
        self.assertLinkIntact(at, shared, before)
        self.assertOldIntact()
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertLinkIntact(at, shared, before)
        self.assertEqual(tree(self.support), self.support_tree)

    def test_linked_files_are_in_the_user_file_snapshot(self):
        at, shared, before = self.link('nfsmw-360', 'content/00000002', {'dlc/pack.bin': b'dlc'})
        real = subprocess.run
        def run(cmd, *args, **kw):
            if cmd[0] == 'cp' and '.staged-' in cmd[-1]:
                open(os.path.join(shared, 'dlc', 'pack.bin'), 'ab').write(b'changed')
            return real(cmd, *args, **kw)
        with mock.patch.object(gate.subprocess, 'run', run):
            rc, line = self.install()
        self.assertEqual(rc, 1, line)
        self.assertIn('content/00000002/dlc/pack.bin', line)

    def test_carry_into_a_linked_patches_folder_is_refused(self):
        kw = self.old_patch_app()
        at, shared, before = self.link('nfsmw-360', 'patches', {'mine.patch.toml': b'mine'})
        rc, line = self.install(**kw)
        self.assertEqual(rc, 1, line)
        self.assertIn('symlink', line)
        self.assertLinkIntact(at, shared, before)
        self.assertOldIntact()

    # review 12-08d finding 2: a save made after staging is never discarded by publishing the staged profile
    def test_save_added_between_staging_and_publish_refuses(self):
        late = os.path.join(self.support, 'nfsmw-360', 'B13EBABEBABEBABE', '454107D9', '00000001', 'SLOT2', 'SLOT2')
        real = ig.profile_pids
        calls = []
        def pids(s, *a, **k):
            calls.append(s)
            if len(calls) == 2:   # the last check before the swap: the old app saved a new slot and exited
                os.makedirs(os.path.dirname(late), exist_ok=True)
                open(late, 'wb').write(b'new slot')
                self.support_tree = {k: v for k, v in tree(self.support).items() if '.staged-' not in k}
            return real(s, *a, **k)
        with mock.patch.object(ig, 'profile_pids', pids):
            rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 1, line)
        self.assertIn('changed after staging', line)
        self.assertEqual(open(late, 'rb').read(), b'new slot')
        self.assertOldIntact()

    def test_displaced_profile_is_kept_as_a_recovery_copy(self):
        kw = self.old_patch_app()
        live = tree(os.path.join(self.support, 'nfsmw-360'))
        rc, line = self.install(**kw)
        self.assertEqual(rc, 0, line)
        self.assertEqual(tree(self.restored('displaced-support-nfsmw-360')), live)

    # review 12-08d finding 8: a stored list cut inside its last record never hides the records the union appends
    def test_truncated_stored_list_keeps_appended_records_whole(self):
        self.seed_old(self.rec(1) + self.rec(2))
        storage = os.path.join(self.support, 'nfsmw-360', 'cache', 'shaders', 'shareable')
        self.put_set(storage, self.rec(3) + self.rec(4)[:50])   # the engine was stopped while writing record 4
        self.seed_new(self.rec(1) + self.rec(2) + self.rec(3))
        rc, line = self.install()
        self.assertEqual(rc, 0, line)
        self.assertEqual(open(f'{storage}/454107D9.xsh', 'rb').read(), self.XSH + self.rec(3) + self.rec(1) + self.rec(2))

    def test_truncated_old_shipped_list_is_not_carryable(self):
        self.seed_old(self.rec(1) + self.rec(2)[:50])
        self.seed_new(self.rec(0))
        rc, line = self.install()
        self.assertEqual(rc, 1, line)
        self.assertIn('shader-seed-records', line)
        self.assertIn('not a valid set', open(os.path.join(self.out, 'install-diff.txt')).read())
        self.assertOldIntact()

    # review 12-08e finding 1: a save written while the new build is live is never deleted or hidden by the install
    def play_in_window(self, slot=b'slot two', career=b'career after publish'):
        """The owner starts the new build in the window after publish: the career save changes and a new slot appears."""
        late = os.path.join(self.support, 'nfsmw-360', os.path.dirname(os.path.dirname(SAVE)), 'SLOT2', 'SLOT2')
        def play():
            os.makedirs(os.path.dirname(late), exist_ok=True)
            open(late, 'wb').write(slot)
            open(self.save, 'wb').write(career)
        return late, play

    def test_career_saved_after_publish_keeps_the_install(self):
        late, play = self.play_in_window()
        real = ig.launch_problems
        def problems(app, manifest=None):
            if app == self.dest:
                play()
            return real(app, manifest)
        with mock.patch.object(ig, 'launch_problems', problems):
            rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 0, line)
        self.assertEqual(tree(self.dest), tree(self.new))
        self.assertEqual(open(self.save, 'rb').read(), b'career after publish')
        self.assertEqual(open(late, 'rb').read(), b'slot two')

    def test_failed_swap_merges_saves_written_after_publish(self):
        late, play = self.play_in_window()
        with self.verify_fails_on_dest(play):
            rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 1, line)
        self.assertIn('post-swap verification failed', line)
        self.assertEqual(tree(self.dest), self.old_tree)   # the old app is back
        self.assertEqual(open(self.save, 'rb').read(), b'career after publish')   # NAME as the owner saved it
        self.assertEqual(open(late, 'rb').read(), b'slot two')
        live = os.path.join(self.support, 'nfsmw-360')
        self.assertFalse(os.path.exists(os.path.join(live, 'patches')))   # the install's own carries are rolled back
        self.assertEqual(sorted(os.listdir(self.support)), ['nfsmw-360'])
        kept = self.restored('rolled-back-support-nfsmw-360')
        self.assertEqual(open(os.path.join(kept, SAVE), 'rb').read(), b'career after publish')
        self.assertEqual(open(self.restored(os.path.join('rolled-back-support-nfsmw-360.replaced', SAVE)), 'rb').read(),
                         open(self.restored(os.path.join('support-nfsmw-360', SAVE)), 'rb').read())   # the one it replaced
        self.assertLockFree()

    def test_failed_swap_with_the_game_running_is_not_rolled_back(self):
        late, play = self.play_in_window()
        playing = []
        real = ig.profile_pids
        with self.verify_fails_on_dest(lambda: (play(), playing.append(1))), \
                mock.patch.object(ig, 'profile_pids', lambda s, *a, **k: ['4242'] if playing else real(s, *a, **k)):
            rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 1, line)
        self.assertIn('NOT ROLLED BACK', line)
        self.assertEqual(tree(self.dest), tree(self.new))   # the build the owner is playing stays
        self.assertEqual(open(self.save, 'rb').read(), b'career after publish')
        self.assertEqual(open(late, 'rb').read(), b'slot two')
        parked = [n for n in os.listdir(self.dest_dir) if '.rollback-' in n]
        self.assertEqual(len(parked), 1)
        self.assertEqual(tree(os.path.join(self.dest_dir, parked[0])), self.old_tree)
        rc, line = self.install()   # recovery is by hand: the next install refuses and keeps both parked copies
        self.assertEqual(rc, 1)
        self.assertIn('interrupted-install', line)

    def test_migration_rollback_keeps_a_save_the_new_build_wrote(self):
        self.migration_setup()
        late = os.path.join(self.support, 'nfsmw-new', os.path.dirname(os.path.dirname(SAVE)), 'SLOT2', 'SLOT2')
        def play():
            os.makedirs(os.path.dirname(late), exist_ok=True)
            open(late, 'wb').write(b'new build slot')
        with self.verify_fails_on_dest(play):
            rc, line = self.install(migrate_support=True)
        self.assertEqual(rc, 1, line)
        self.assertEqual(open(late, 'rb').read(), b'new build slot')
        self.assertEqual(open(os.path.join(self.support, 'nfsmw-new', SAVE), 'rb').read(), b'older career')
        os.remove(late); os.rmdir(os.path.dirname(late))   # the kept save is the only difference from before
        self.assertOldIntact()

    # review 12-08e finding 4: recovery copies reach linked DLC through a relative link too
    def test_recovery_copies_keep_relative_and_absolute_dlc_links(self):
        kw = self.old_patch_app()
        dlc = os.path.join(self.support, 'dlc-store')
        os.makedirs(dlc)
        open(os.path.join(dlc, 'pack.bin'), 'wb').write(b'dlc')
        live = os.path.join(self.support, 'nfsmw-360')
        os.makedirs(os.path.join(live, 'content'))
        os.symlink('../../dlc-store', os.path.join(live, 'content', '00000002'))
        at, shared, before = self.link('nfsmw-360', 'content/00000003', {'pack.bin': b'abs'})
        rc, line = self.install(**kw)
        self.assertEqual(rc, 0, line)
        for copy in ('support-nfsmw-360', 'displaced-support-nfsmw-360'):
            self.assertEqual(open(self.restored(os.path.join(copy, 'content/00000002/pack.bin')), 'rb').read(), b'dlc', copy)
            self.assertEqual(open(self.restored(os.path.join(copy, 'content/00000003/pack.bin')), 'rb').read(), b'abs', copy)
        self.assertEqual(os.readlink(os.path.join(live, 'content', '00000002')), '../../dlc-store')   # live link as it was
        self.assertLinkIntact(at, shared, before)

    def test_rolled_back_generation_keeps_a_relative_dlc_link(self):
        late, play = self.play_in_window()
        dlc = os.path.join(self.support, 'dlc-store')
        os.makedirs(dlc)
        open(os.path.join(dlc, 'pack.bin'), 'wb').write(b'dlc')
        os.makedirs(os.path.join(self.support, 'nfsmw-360', 'content'))
        os.symlink('../../dlc-store', os.path.join(self.support, 'nfsmw-360', 'content', '00000002'))
        with self.verify_fails_on_dest(play):
            rc, line = self.install(**self.old_patch_app())
        self.assertEqual(rc, 1, line)
        self.assertEqual(open(self.restored('rolled-back-support-nfsmw-360/content/00000002/pack.bin'), 'rb').read(), b'dlc')


class ProfilePids(unittest.TestCase):
    # review 12-08b finding 11: the shell that started the install (md5 of a save, then gate.py install) names the
    # support folder on its command line; it is not a game using the folder
    def test_the_installs_own_shells_are_not_users(self):
        with tempfile.TemporaryDirectory() as sup:
            me, parent = os.getpid(), os.getppid()
            ps = (f'{me} {parent} python3 gate.py install nfsmw\n'
                  f'{parent} 1 zsh -c md5 {sup}/settings.ini && python3 gate.py install nfsmw\n'
                  f'4242 1 /Games/nfsmw --user_data_root={sup}\n')
            run = lambda cmd, **kw: subprocess.CompletedProcess(cmd, 0 if cmd[0] == 'ps' else 1, ps if cmd[0] == 'ps' else '', '')
            self.assertEqual(ig.profile_pids(sup, run), ['4242'])


class ShaderIndex(unittest.TestCase):
    def test_engine_index_shapes_are_valid(self):
        with tempfile.TemporaryDirectory() as d:
            E2E.put_set(d, b''); os.rename(f'{d}/454107D9.xsh', f'{d}/T.xsh'); os.rename(f'{d}/454107D9.metal.xpso', f'{d}/T.metal.xpso')
            v = f'{d}/metal-prebuild/msc1-ps1-sh1'; os.makedirs(v)
            for n in ('vs_0_0.metallib', 'rtv.gpubin'):
                open(f'{v}/{n}', 'wb').write(b'x')
            open(f'{v}/index.tsv', 'w').write('shader\tvs_0_0.metallib\tvs\tmain0\nsize\tvs_0_0.metallib\t1\n'
                                              'archive\trtv\trtv.gpubin\nsize\trtv.gpubin\t1\n')
            self.assertEqual(gate.valid_shader_cache(d), (True, ''))
            os.remove(f'{v}/rtv.gpubin')
            self.assertFalse(gate.valid_shader_cache(d)[0])


if __name__ == '__main__':
    unittest.main()
