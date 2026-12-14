# SPDX-License-Identifier: 0BSD
import hashlib, json, os, plistlib, sys, tempfile, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import install_guard as ig


def app(root, name, files, plist=None):
    p = os.path.join(root, name + '.app')
    for rel, data in files.items():
        f = os.path.join(p, 'Contents', rel)
        os.makedirs(os.path.dirname(f), exist_ok=True)
        open(f, 'wb').write(data)
    with open(os.path.join(p, 'Contents', 'Info.plist'), 'wb') as f:
        plistlib.dump(plist or {'CFBundleIdentifier': 'x.bo1', 'NSMicrophoneUsageDescription': 'mic'}, f)
    return p


OLD = {'MacOS/bo1': b'1', 'MacOS/bo1_mp': b'2', 'MacOS/librexgpu-metal.dylib': b'm', 'Resources/AppIcon.icns': b'i', 'Resources/runtime/a': b'r'}


class T(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.r = self.d.name
        self.old = app(self.r, 'old', OLD)

    def tearDown(self):
        self.d.cleanup()

    def test_fork_bo2_app_support_folder_is_its_bundle_id_tail(self):
        fork = app(self.r, 'fork', OLD, {'CFBundleIdentifier': 'io.github.ryancircelli.bo2-360-nx', 'BO2PackedBy': 'tools/mac/pack_app.py'})
        self.assertEqual(ig.support_name(fork), 'bo2-360-nx')
        self.assertIsNone(ig.support_name(self.old))   # other apps without a folder key stay unnamed
        new = app(self.r, 'new', OLD, {'CFBundleIdentifier': 'io.github.ryancircelli.bo2-360-nx', 'Metal360SupportName': 'bo2-360-nx'})
        self.assertNotIn('support-folder', ig.losses(new, fork))

    def test_fork_app_folder_follows_the_launcher_not_the_bundle_id(self):
        # launcher.c uses RexSupportFolder, else its built-in "bo2-360-nx"; the bundle id never names the folder
        fork = app(self.r, 'fork2', OLD, {'CFBundleIdentifier': 'io.github.ryancircelli.bo2zm', 'BO2PackedBy': 'tools/mac/pack_app.py'})
        self.assertEqual(ig.support_name(fork), 'bo2-360-nx')
        new = app(self.r, 'new2', OLD, {'CFBundleIdentifier': 'io.github.ryancircelli.bo2zm', 'Metal360SupportName': 'bo2zm'})
        self.assertIn('support-folder', ig.losses(new, fork))   # saves really live in bo2-360-nx: must refuse
        slash = app(self.r, 'fork3', OLD, {'CFBundleIdentifier': 'x.y', 'BO2PackedBy': 'p', 'RexSupportFolder': 'a/b'})
        self.assertEqual(ig.support_name(slash), 'bo2-360-nx')   # the launcher ignores a key holding '/'
        named = app(self.r, 'fork4', OLD, {'CFBundleIdentifier': 'x.y', 'BO2PackedBy': 'p', 'RexSupportFolder': 'nfsmw-360'})
        self.assertEqual(ig.support_name(named), 'nfsmw-360')

    def test_identical_has_no_losses(self):
        self.assertEqual(ig.losses(app(self.r, 'n', OLD), self.old), {})

    def test_the_incident_lost_bo1_mp(self):
        n = app(self.r, 'n', {k: v for k, v in OLD.items() if k != 'MacOS/bo1_mp'})
        self.assertIn('file:MacOS/bo1_mp', ig.losses(n, self.old))

    def test_manifest_mode_binary_and_dylib_and_dir_icon_plist_id(self):
        n = app(self.r, 'n', {'MacOS/bo1': b'1'}, {'CFBundleIdentifier': 'other'})
        L = ig.losses(n, self.old, {'modes': {'multiplayer': 'bo1_mp'}, 'required_paths': ['Resources/data']})
        for k in ['file:MacOS/bo1_mp', 'file:MacOS/librexgpu-metal.dylib', 'file:Resources/AppIcon.icns', 'dir:Resources/runtime',
                  'bundle-id', 'plist-key:NSMicrophoneUsageDescription', 'file:Resources/data']:
            self.assertIn(k, L)

    def test_first_install_only_checks_manifest(self):
        n = app(self.r, 'n', {'MacOS/bo1': b'1'})
        self.assertEqual(list(ig.losses(n, None, {'binaries': ['bo1_mp']})), ['file:MacOS/bo1_mp'])

    def test_required_payload_rejects_missing_truncated_and_linked_files(self):
        rel = 'Resources/data/update/default.xexp'
        digest = hashlib.sha256(b'complete').hexdigest()
        other = 'Resources/data/update/Update.esp'
        manifest = {'required_payload_sha256': {rel: digest, other: digest}}
        optional_manifest = {'optional_payload_if_base': True, 'required_payload_sha256': {rel: digest, other: digest}}
        base_plist = {'Metal360Build': json.dumps({'has_dlc': False, 'has_title_update': False})}
        goty_plist = {'Metal360Build': json.dumps({'has_dlc': True, 'has_title_update': True})}

        complete = app(self.r, 'complete', {rel: b'complete', other: b'complete'}, goty_plist)
        empty_default = app(self.r, 'empty_default', OLD)
        empty_goty = app(self.r, 'empty_goty', OLD, goty_plist)
        base = app(self.r, 'base', OLD, base_plist)
        base_partial = app(self.r, 'base_partial', {other: b'complete'}, base_plist)
        missing = app(self.r, 'missing', {other: b'complete'}, goty_plist)
        partial = app(self.r, 'partial', {rel: b'com', other: b'complete'}, goty_plist)

        self.assertEqual(ig.required_payload_problems(complete, manifest), [])
        self.assertEqual(ig.required_payload_problems(complete, optional_manifest), [])
        # 0 of N required files MUST fail for a standard manifest, an unstamped app, or a GOTY build
        self.assertEqual(len(ig.required_payload_problems(empty_default, manifest)), 2)
        self.assertEqual(len(ig.required_payload_problems(empty_default, optional_manifest)), 2)
        self.assertEqual(len(ig.required_payload_problems(empty_goty, optional_manifest)), 2)
        self.assertEqual(len(ig.required_payload_problems(base, manifest)), 2)
        # Legitimate Fallout 3 base-disc build with explicit build record passes when optional_payload_if_base is set
        self.assertEqual(ig.required_payload_problems(base, optional_manifest), [])
        # Stamp without has_dlc/has_title_update keys (e.g. missing work/data.json) is unknown, NOT base-disc
        unknown_stamp = app(self.r, 'unknown_stamp', OLD, {'Metal360Build': json.dumps({'game': 'fallout3'})})
        self.assertEqual(len(ig.required_payload_problems(unknown_stamp, optional_manifest)), 2)
        # Even a base-disc build fails if partial payload files are present
        self.assertIn(f'missing or linked: Contents/{rel}', ig.required_payload_problems(base_partial, optional_manifest)[0])
        self.assertIn(f'missing or linked: Contents/{rel}', ig.required_payload_problems(missing, manifest)[0])
        self.assertIn(f'SHA-256 mismatch: Contents/{rel}', ig.required_payload_problems(partial, manifest)[0])
        payload = os.path.join(partial, 'Contents', rel)
        os.unlink(payload)
        os.symlink(os.path.join(complete, 'Contents', rel), payload)
        self.assertIn(f'missing or linked: Contents/{rel}', ig.required_payload_problems(partial, manifest)[0])

    def test_report_marks_allowed(self):
        n = app(self.r, 'n', {'MacOS/bo1': b'1'})
        L = ig.losses(n, self.old)
        self.assertIn('ALLOWED file:MacOS/bo1_mp', ig.report(n, self.old, L, {'file:MacOS/bo1_mp'}))

    def test_gates_must_pass_on_same_build(self):
        a = app(self.r, 'n', OLD)
        b = ig.fingerprint(a)
        m = {'gates': ['boot', 'open']}
        rec = lambda g, v, build: dict(gate=g, game='bo1', verdict=v, build=build)
        self.assertEqual(ig.missing_gates('bo1', b, m, [rec('boot', 'PASS', b), rec('open', 'FAIL', b)]), ['open'])
        self.assertEqual(ig.missing_gates('bo1', b, m, [rec('boot', 'PASS', b), rec('open', 'PASS', 'other')]), ['open'])
        self.assertEqual(ig.missing_gates('bo1', b, m, [rec('boot', 'PASS', b), rec('open', 'PASS', b)]), [])

    def test_fingerprint_follows_content_not_path(self):
        self.assertEqual(ig.fingerprint(app(self.r, 'a', OLD)), ig.fingerprint(app(self.r, 'b', OLD)))
        self.assertNotEqual(ig.fingerprint(app(self.r, 'c', dict(OLD, **{'MacOS/bo1': b'9'}))), ig.fingerprint(self.old))

    def test_fingerprint_covers_identity_and_runtime_settings(self):
        base = ig.fingerprint(self.old)
        self.assertNotEqual(ig.fingerprint(app(self.r, 'i', OLD, {'CFBundleIdentifier': 'x.bo1', 'Metal360SupportName': 'other'})), base)
        self.assertNotEqual(ig.fingerprint(app(self.r, 'j', OLD, {'CFBundleIdentifier': 'y.bo1'})), base)
        self.assertNotEqual(ig.fingerprint(app(self.r, 'k', dict(OLD, **{'Resources/runtime/a': b'z'}))), base)

    # review 12-08e #10: a repack with other shader-set files or other required game data is a different build
    def test_fingerprint_covers_the_shader_set_and_required_paths(self):
        gears = {'CFBundleIdentifier': 'x.gears', 'Metal360Game': 'gears'}
        files = dict(OLD, **{'Resources/shader_seed/4D5307D5.xsh': b's', 'Resources/shader_prebuild/index.tsv': b'p'})
        base = ig.fingerprint(app(self.r, 'g1', files, gears))
        for rel in ('Resources/shader_seed/4D5307D5.xsh', 'Resources/shader_prebuild/index.tsv'):
            self.assertNotEqual(ig.fingerprint(app(self.r, 'g-' + rel[-3:], dict(files, **{rel: b''}), gears)), base, rel)
        me2 = {'CFBundleIdentifier': 'x.me2', 'Metal360Game': 'me2'}
        disc = dict(OLD, **{'Resources/data/disc2/BioGame/a.pcc': b'1', 'Resources/data/other/x': b'1'})
        base = ig.fingerprint(app(self.r, 'm1', disc, me2))
        self.assertNotEqual(ig.fingerprint(app(self.r, 'm2', dict(disc, **{'Resources/data/disc2/BioGame/a.pcc': b'2'}), me2)), base)
        # outside what any gate proves: not part of the build
        self.assertEqual(ig.fingerprint(app(self.r, 'm3', dict(disc, **{'Resources/data/other/x': b'2'}), me2)), base)

    def test_fingerprint_reads_a_linked_resource_folder(self):
        shared = os.path.join(self.r, 'shared'); os.makedirs(shared)
        open(os.path.join(shared, 'index.tsv'), 'w').write('one')
        a = app(self.r, 'l', OLD)
        os.symlink(shared, os.path.join(a, 'Contents', 'Resources', 'shader_prebuild'))
        before = ig.fingerprint(a)
        open(os.path.join(shared, 'index.tsv'), 'w').write('two')
        self.assertNotEqual(ig.fingerprint(a), before)

    def test_required_paths_read_without_tomllib_match_the_manifest(self):
        for g in os.listdir(ig.MANIFEST_DIR):
            self.assertEqual(ig.required_paths(g), ig.load_manifest(g).get('required_paths', []), g)

    def test_support_folder_change_is_distinct_loss(self):
        old = app(self.r, 'support-old', OLD, {'CFBundleIdentifier': 'x.bo1', 'Metal360SupportName': 'old'})
        new = app(self.r, 'support-new', OLD, {'CFBundleIdentifier': 'x.bo1', 'Metal360SupportName': 'new'})
        self.assertIn('support-folder', ig.losses(new, old))

    def test_running_process_refused(self):
        class Result:
            returncode = 0
            stdout = '123 /Apps (x+1)/Game.app/Contents/MacOS/game -a\n456 /Apps (x+1)/Game2.app/Contents/MacOS/game\n'
        self.assertEqual(ig.running_pids('/Apps (x+1)/Game.app', lambda cmd, **kw: Result()), ['123'])
        Result.returncode = 1   # cannot list processes: fail closed
        with self.assertRaises(RuntimeError):
            ig.running_pids('/Apps (x+1)/Game.app', lambda cmd, **kw: Result())

    def test_md5_guard_rejects_changed_required_file(self):
        support = os.path.join(self.r, 'profile'); os.makedirs(os.path.join(support, 'saves', 'NAME'))
        path = os.path.join(support, 'saves', 'NAME', 'NAME'); open(path, 'wb').write(b'career')
        hashes = ig.required_support_files(support, {'required_support_files': ['**/NAME/NAME']})
        ig.verify_support_files(support, hashes)
        open(path, 'wb').write(b'changed')
        with self.assertRaisesRegex(ValueError, 'changed'):
            ig.verify_support_files(support, hashes)

    def test_atomic_swap_verification_failure_restores_old_app(self):
        dest = os.path.join(self.r, 'live.app'); staged = os.path.join(self.r, '.staged.app')
        os.makedirs(dest); open(os.path.join(dest, 'launchable'), 'w').write('old')
        os.makedirs(staged); open(os.path.join(staged, 'launchable'), 'w').write('new')
        with self.assertRaisesRegex(RuntimeError, 'verification'):
            ig.atomic_install(staged, dest, lambda _: 'forced')
        self.assertEqual(open(os.path.join(dest, 'launchable')).read(), 'old')
        self.assertEqual(open(os.path.join(staged, 'launchable')).read(), 'new')   # new app moved back, nothing deleted
        self.assertEqual(sorted(os.listdir(self.r)), sorted(['.staged.app', 'live.app', 'old.app']))

    def test_records_of_gate_all_count(self):
        import json
        for rel in ('one/gate.json', 'all/boot/gate.json', 'all/drive/gate.json'):
            p = os.path.join(self.r, 'runs', rel); os.makedirs(os.path.dirname(p))
            json.dump({'gate': os.path.basename(os.path.dirname(p))}, open(p, 'w'))
        self.assertEqual(sorted(r['gate'] for r in ig.gate_records(os.path.join(self.r, 'runs'))), ['boot', 'drive', 'one'])

    def test_every_manifest_parses(self):
        for g in os.listdir(ig.MANIFEST_DIR):
            m = ig.load_manifest(g)
            if m:
                self.assertTrue(m['gates'], g)


if __name__ == '__main__':
    unittest.main()


class Review1206(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory(); self.r = self.d.name

    def tearDown(self):
        self.d.cleanup()

    def test_metal360_folder_falls_back_to_the_game_name_like_the_launcher(self):
        self.assertEqual(ig.support_name(app(self.r, 'n', {'MacOS/fh1': b'x'}, {'Metal360Game': 'fh1'})), 'fh1')

    def test_snapshot_is_every_file_outside_cache_and_globs_only_strict_for_fork_apps(self):
        s = os.path.join(self.r, 's'); os.makedirs(os.path.join(s, 'cache', 'shaders')); os.makedirs(os.path.join(s, 'saves'))
        open(os.path.join(s, 'cache', 'shaders', 'a.xsh'), 'w').write('c'); open(os.path.join(s, 'saves', 'slot'), 'w').write('x')
        m = {'required_support_files': ['**/NAME/NAME']}
        with self.assertRaisesRegex(ValueError, 'missing'):
            ig.required_support_files(s, m)
        self.assertEqual(set(ig.required_support_files(s, m, strict=False)), {'saves/slot'})

    def test_migration_leaves_the_cache_to_cache_carry(self):
        a, b = os.path.join(self.r, 'a'), os.path.join(self.r, 'b')
        os.makedirs(os.path.join(a, 'cache', 'shaders')); open(os.path.join(a, 'cache', 'shaders', 'x'), 'w').write('o')
        open(os.path.join(a, 'save'), 'w').write('s')
        ig.migrate_support(a, b)
        self.assertEqual(sorted(os.listdir(b)), ['save'])

    def test_bo2_manifest_allows_the_mods_that_mods_carry_moves(self):
        lost = {'dir:MacOS/scripts': '', 'file:MacOS/scripts/m/main.gsc': ''}
        self.assertEqual(ig.reviewed(lost, ig.load_manifest('bo2')), set(lost))


class ReviewedLossTest(unittest.TestCase):
    def test_manifest_patterns_allow_only_matching_losses(self):
        L = {'file:MacOS/librexruntime.dylib': '', 'plist-key:RexGameTitle': '', 'file:MacOS/libusb-1.0.dylib': ''}
        m = {'allow_loss': {'file:MacOS/librexruntime.dylib': 'renamed', 'plist-key:Rex*': 'fork keys'}}
        self.assertEqual(ig.reviewed(L, m), {'file:MacOS/librexruntime.dylib', 'plist-key:RexGameTitle'})
        self.assertEqual(ig.reviewed(L, None), set())

    def test_every_manifest_parses(self):
        for game in os.listdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "games")):
            m = ig.load_manifest(game)
            self.assertIn('libusb-1.0.dylib', m['binaries'], game)   # owner rule: receiver pads in every game


class DisposableBundleModeTest(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.r = self.d.name
        self.old = app(
            self.r,
            'old-layout',
            dict(OLD, **{'MacOS/libold_engine.dylib': b'old', 'Resources/legacy_dir/foo': b'x'}),
            {'CFBundleIdentifier': 'x.old', 'CFBundleExecutable': 'bo1', 'OldKey': '1'},
        )

    def tearDown(self):
        self.d.cleanup()

    def _make_exec_app(self, name, files, plist=None):
        p = app(self.r, name, files, plist or {'CFBundleIdentifier': 'x.new', 'CFBundleExecutable': 'bo1'})
        for b in ('bo1', 'bo1_mp'):
            exe = os.path.join(p, 'Contents', 'MacOS', b)
            if os.path.isfile(exe):
                os.chmod(exe, 0o755)
        return p

    @staticmethod
    def _ok_codesign(cmd, **kw):
        class R:
            returncode = 0
            stdout = ''
            stderr = ''
        return R()

    @staticmethod
    def _bad_codesign(cmd, **kw):
        class R:
            returncode = 1
            stdout = ''
            stderr = 'invalid signature (code or signature have been modified)'
        return R()

    def test_disposable_mode_allows_engine_and_resource_layout_changes_without_allow_loss(self):
        manifest = {
            'bundle_mode': 'disposable',
            'binaries': ['bo1', 'librexnew.dylib'],
            'required_paths': ['Resources/data'],
            'gates': ['boot', 'open'],
        }
        new = self._make_exec_app(
            'new-layout',
            {'MacOS/bo1': b'new', 'MacOS/librexnew.dylib': b'n', 'Resources/data/game.xex': b'g'},
        )
        # In disposable mode, removing old dylibs/dirs/plist keys does not require [allow_loss]
        self.assertEqual(ig.losses(new, self.old, manifest), {})
        # In legacy diff mode (default), those exact changes would be flagged as losses
        diff_manifest = {k: v for k, v in manifest.items() if k != 'bundle_mode'}
        diff_losses = ig.losses(new, self.old, diff_manifest)
        self.assertIn('file:MacOS/libold_engine.dylib', diff_losses)
        self.assertIn('dir:Resources/legacy_dir', diff_losses)
        self.assertIn('plist-key:OldKey', diff_losses)

        build = ig.fingerprint(new)
        records = [
            {'game': 'bo1', 'gate': 'boot', 'verdict': 'PASS', 'build': build},
            {'game': 'bo1', 'gate': 'open', 'verdict': 'PASS', 'build': build},
        ]
        self.assertEqual(
            ig.validate_disposable_install('bo1', new, manifest, records, run=self._ok_codesign),
            [],
        )

    def test_disposable_mode_catches_missing_required_files_bad_codesign_and_missing_gates(self):
        manifest = {
            'bundle_mode': 'disposable',
            'binaries': ['bo1', 'libusb-1.0.dylib'],
            'required_paths': ['Resources/data'],
            'gates': ['boot', 'open'],
        }
        # Missing libusb-1.0.dylib and Resources/data
        broken = self._make_exec_app('broken', {'MacOS/bo1': b'new'})
        build = ig.fingerprint(broken)
        records = [
            {'game': 'bo1', 'gate': 'boot', 'verdict': 'PASS', 'build': build},
            {'game': 'bo1', 'gate': 'open', 'verdict': 'PASS', 'build': 'stale-build'},
        ]
        fails = ig.validate_disposable_install('bo1', broken, manifest, records, run=self._bad_codesign)
        joined = '\n'.join(fails)
        self.assertIn('file:MacOS/libusb-1.0.dylib', joined)
        self.assertIn('file:Resources/data', joined)
        self.assertIn('codesign verification failed', joined)
        self.assertIn('missing PASS gates', joined)
        self.assertIn('open', joined)

    def test_invalid_bundle_mode_raises(self):
        with self.assertRaises(ValueError):
            ig.bundle_mode({'bundle_mode': 'unknown'})
        with self.assertRaises(ValueError):
            ig.validate_disposable_install('bo1', self.old, {'bundle_mode': 'diff'}, [])

    def test_nfsmw_manifest_allows_legacy_console_id_loss(self):
        m = ig.load_manifest('nfsmw')
        self.assertIn('file:Resources/data/game/console_id.txt', m.get('allow_loss', {}))
        old = app(self.r, 'nfsmw-old', dict(OLD, **{'Resources/data/game/console_id.txt': b'legacy'}))
        new = app(self.r, 'nfsmw-new', OLD)
        L = ig.losses(new, old)
        self.assertIn('file:Resources/data/game/console_id.txt', L)
        self.assertIn('file:Resources/data/game/console_id.txt', ig.reviewed(L, m))
