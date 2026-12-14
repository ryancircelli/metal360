# SPDX-License-Identifier: 0BSD
"""Multi-disc classification and atomic layout on synthetic media, without game boots."""
import contextlib
import io
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from metal360 import cli, discs, identify, layout
from metal360.errors import Metal360Error
from tests.fixtures.formats import synth

TID = 0x425307D5


def xex(number=1, count=2, title=TID):
    raw = bytearray(synth.make_xex(title))
    off = struct.unpack_from('>I', raw, 44)[0]
    raw[off + 18:off + 20] = bytes([number, count])
    return bytes(raw)


class Discs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.boot = self.folder('boot', {'default.xex': xex(), 'data/a.bin': b'boot'})
        self.ident = identify.read_identity(self.boot)

    def folder(self, name, files):
        path = self.tmp / name
        path.mkdir()
        for n, data in files.items():
            p = path / n
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
        return path

    def installer(self, image=False):
        files = {'default.xex': synth.make_xex(0xFFED2000), 'ExpansionInstaller.ini': b'TitleID=425307D5',
                 'content/0000000000000000/FFED2000/FFFFFFFF/addon':
                 synth.make_stfs({'dlc.bin': b'addon'}, title_id=TID),
                 'title_update.bin': synth.make_stfs({'default.xexp': b'patch'}, title_id=TID, content_type=0xB0000)}
        if image:
            p = self.tmp / 'installer.iso'
            p.write_bytes(synth.make_xiso(files))
            return p
        return self.folder('installer', files)

    def test_identity_preserves_disc_number_and_count(self):
        self.assertEqual((self.ident.disc_number, self.ident.disc_count), (1, 2))
        second = self.folder('second', {'default.xex': xex(2)})
        self.assertEqual(identify.read_identity(second).disc_number, 2)

    def test_installer_image_and_folder_are_not_game_discs(self):
        for image in (False, True):
            p = discs.plan(self.ident, [self.installer(image)])
            self.assertEqual(len(p.games), 0)
            self.assertEqual([c.kind for c in p.content], ['dlc', 'title-update'])
            dlc, update = discs.extract_content(p, self.tmp / f'inputs-{image}')
            sel = layout.select_packages(self.ident.title_id, dlc, update, strict=True)
            work = self.tmp / f'work-{image}'
            work.mkdir()
            record = layout.lay_out(self.ident, sel, work, media=p)
            self.assertEqual((work / 'data/content/0000000000000000/425307D5/00000002/addon/dlc.bin').read_bytes(), b'addon')
            self.assertEqual((work / 'data/game/default.xexp').read_bytes(), b'patch')
            self.assertEqual((work / 'data/game/default.xex').read_bytes(), xex())
            self.assertEqual(record['install_discs'], [str((self.tmp / ('installer.iso' if image else 'installer')).resolve())])
            self.assertFalse((work / 'data/disc1').exists())

    def test_wrong_title_duplicate_number_bad_count_and_missing_refused(self):
        cases = [('wrong', xex(2, title=0x12345678), '12345678'),
                 ('dupe', xex(), 'duplicates disc number'),
                 ('count', xex(2, count=3), 'numbering must agree'),
                 ('zero', xex(0), 'numbering must agree')]
        for name, data, message in cases:
            folder = self.folder(name, {'default.xex': data})
            with self.assertRaisesRegex(Metal360Error, message):
                discs.plan(self.ident, [folder])
        with self.assertRaisesRegex(Metal360Error, 'does not exist'):
            discs.plan(self.ident, [self.tmp / 'missing'])

    def test_different_executable_refused_before_layout(self):
        second = self.folder('second', {'default.xex': xex(2) + b'different code'})
        with self.assertRaisesRegex(Metal360Error, 'separately recompiled executable'):
            discs.plan(self.ident, [second])

    def test_numbered_layout_keeps_conflicting_assets_and_invalidates_cache(self):
        # Exercise staging independently of the distinct-XEX runtime gate above.
        second = self.folder('second', {'default.xex': xex(2), 'data/a.bin': b'second', 'only2': b'2'})
        p = discs.Plan(games=[identify.read_identity(second)])
        work = self.tmp / 'work'
        work.mkdir()
        one = layout.lay_out(self.ident, layout.Selection(), work, media=p)
        self.assertEqual((work / 'data/game/data/a.bin').read_bytes(), b'boot')
        self.assertEqual((work / 'data/disc2/data/a.bin').read_bytes(), b'second')
        self.assertEqual({r['path'] for r in one['disc_conflicts']}, {'data/a.bin', 'default.xex'})
        self.assertTrue(layout.lay_out(self.ident, layout.Selection(), work, media=p)['skipped'])
        (second / 'data/a.bin').write_bytes(b'changed')
        two = layout.lay_out(self.ident, layout.Selection(), work, media=p)
        self.assertNotEqual(one['stamp'], two['stamp'])
        self.assertEqual((work / 'data/disc2/data/a.bin').read_bytes(), b'changed')

    def test_dry_run_classifies_addons_without_extracting_or_building(self):
        installer = self.installer(True)
        with patch('metal360.build.doctor.run_checks', return_value=[]), patch('metal360.discs.extract_content') as extract:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = cli.main(['build', str(self.boot), '--disc', str(installer), '--generic', '--dry-run'])
            self.assertEqual(code, 0)
            self.assertIn('2 add-on disc package(s)', out.getvalue())
            extract.assert_not_called()


    def test_numbered_game_discs_accept_header_number_change_and_stream_images(self):
        folder = self.folder('second', {'default.xex': xex(2), 'data/a.bin': b'second'})
        iso = self.tmp / 'second.iso'
        iso.write_bytes(synth.make_xiso({'default.xex': xex(2), 'data/a.bin': b'second'}))
        for path in (folder, iso):
            media = discs.plan(self.ident, [path])
            self.assertEqual([g.disc_number for g in media.games], [2])
        with self.assertRaisesRegex(Metal360Error, 'duplicates disc number 2'):
            discs.plan(self.ident, [folder, iso])

    def test_cli_installs_addons_before_pipeline_and_keeps_boot_input(self):
        installer = self.installer(True)
        work = self.tmp / 'cli-work'
        app = self.tmp / 'Test.app'
        with patch('metal360.build.doctor.run_checks', return_value=[]), \
             patch('metal360.pipeline.stages.ensure_tools'), \
             patch('metal360.pipeline.stages.run', return_value=app) as pipeline:
            with contextlib.redirect_stdout(io.StringIO()):
                code = cli.main(['build', str(self.boot), '--disc', str(installer),
                                 '--generic', '--work', str(work), '--out', str(app)])
        self.assertEqual(code, 0)
        self.assertEqual(pipeline.call_args.args[4].input, str(self.boot))
        self.assertEqual((work / 'data/game/default.xex').read_bytes(), xex())
        self.assertTrue((work / 'data/game/default.xexp').is_file())
        self.assertTrue((work / 'data/content/0000000000000000/425307D5/00000002/addon/dlc.bin').is_file())
