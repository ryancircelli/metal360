# SPDX-License-Identifier: 0BSD
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools' / 'dev'))
import check_workdir  # noqa: E402


class TestCheckWorkdir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.work = Path(self.tmp.name)
        self.analysis = self.work / 'analysis'
        self.generated = self.work / 'codegen' / 'out' / 'default'
        self.analysis.mkdir()
        self.generated.mkdir(parents=True)
        barriers = {'data': {'sites': [{'function': '0x100', 'label': 'loc_200'}, {'function': '0x0', 'label': 'loc_0'}]}}
        (self.analysis / 'barriers.json').write_text(json.dumps(barriers))
        (self.analysis / 'setjmp.json').write_text(json.dumps({'status': 'derived', 'data': {'setjmp': '0x100', 'longjmp': '0x110', 'site_count': 2}}))
        (self.work / 'codegen' / 'src').mkdir()
        (self.work / 'codegen' / 'src' / 'main.cpp').write_text('[defaults]\nmetal_draw = true\n')

    def test_detects_all_three_silent_losses(self):
        (self.generated / 'main_recomp.0.cpp').write_text('ordinary generated function\n')
        (self.generated / 'module').mkdir()
        (self.generated / 'module' / 'x_recomp.0.cpp').write_text('no barrier marker\n')
        findings = check_workdir.check(self.work)
        self.assertTrue(any('derived barrier 0x100' in line and 'not active' in line for line in findings))
        self.assertTrue(any('derived setjmp/longjmp mapping not routed' in line for line in findings))
        self.assertTrue(any('flat metal_*' in line for line in findings))
        self.assertTrue(any('never analysed' in line for line in findings))

    def test_accepts_active_barrier_and_routed_setjmp(self):
        (self.generated / 'main_recomp.0.cpp').write_text('DEFINE_REX_FUNC(sub_100) {\nloc_200:\n' + check_workdir.MARK + '\n}\n')
        (self.generated / 'module').mkdir()
        (self.generated / 'module' / 'x_recomp.0.cpp').write_text('DEFINE_REX_FUNC(sub_100) {\nloc_200:\n' + check_workdir.MARK + '\n}\n')
        (self.analysis / 'modules').mkdir()
        (self.analysis / 'modules' / 'module').mkdir()
        (self.analysis / 'modules' / 'module' / 'barriers.json').write_text(json.dumps({'data': {'sites': [{'function': '0x100', 'label': 'loc_200'}]}}))
        (self.work / 'codegen' / 'setjmp.toml').write_text('setjmp_address = 0x100\nlongjmp_address = 0x110\n')
        (self.work / 'codegen' / 'src' / 'main.cpp').write_text('[defaults]\nrenderer.setting = true\n')
        self.assertFalse(any(line.startswith('FINDING') for line in check_workdir.check(self.work)))

    def test_rejects_commented_barriers_and_jump_mappings(self):
        (self.work / 'codegen' / 'src' / 'main.cpp').unlink()
        generated = self.generated / 'main_recomp.0.cpp'
        config = self.work / 'codegen' / 'setjmp.toml'
        config.write_text('setjmp_address = 0x100\nlongjmp_address = 0x110\n')
        for source in (
            'DEFINE_REX_FUNC(sub_100) {\nloc_200:\n// ' + check_workdir.MARK + '\n}\n',
            '/*\nDEFINE_REX_FUNC(sub_100) {\nloc_200:\n' + check_workdir.MARK + '\n}\n*/\n',
            'DEFINE_REX_FUNC(sub_100) {\nloc_200:\nconst char* example = "'
            + check_workdir.MARK + '";\n}\n',
        ):
            with self.subTest(source=source):
                generated.write_text(source)
                findings = check_workdir.check(self.work)
                self.assertTrue(any('derived barrier 0x100 loc_200 not active' in line for line in findings))
        generated.write_text(
            'DEFINE_REX_FUNC(sub_100) {\nloc_200:\n'
            '/* trailing instructions follow */\n'
            + check_workdir.MARK + '  // active\n}\n'
        )
        for config_text in (
            '# setjmp_address = 0x100\n# longjmp_address = 0x110\n',
            'example = """\nsetjmp_address = 0x100\nlongjmp_address = 0x110\n"""\n',
            '[other]\nsetjmp_address = 0x100\nlongjmp_address = 0x110\n',
        ):
            with self.subTest(config=config_text):
                config.write_text(config_text)
                findings = check_workdir.check(self.work)
                self.assertIn('barriers derived 1 active 1', findings)
                self.assertTrue(any('derived setjmp/longjmp mapping not routed' in line for line in findings))

    def test_exact_function_label_and_both_jump_mappings_are_required(self):
        (self.generated / 'main_recomp.0.cpp').write_text('DEFINE_REX_FUNC(sub_999) {\nloc_200:\n' + check_workdir.MARK + '\n}\n')
        (self.generated / 'module').mkdir()
        (self.generated / 'module' / 'x_recomp.0.cpp').write_text('DEFINE_REX_FUNC(sub_100) {\nloc_200:\n' + check_workdir.MARK + '\n}\n')
        (self.analysis / 'modules').mkdir()
        (self.analysis / 'modules' / 'module').mkdir()
        (self.analysis / 'modules' / 'module' / 'barriers.json').write_text(json.dumps({'data': {'sites': [
            {'function': '0x100', 'label': 'loc_200'}, {'function': '0x100', 'label': 'loc_201'}]}}))
        (self.analysis / 'modules' / 'module' / 'setjmp.json').write_text(json.dumps({'status': 'derived', 'data': {'setjmp': '0x100', 'longjmp': '0x110'}}))
        (self.work / 'codegen' / 'module-setjmp.toml').write_text('setjmp_address = 0x100\n')
        findings = check_workdir.check(self.work)
        self.assertTrue(any('derived barrier 0x100 loc_200 not active' in line for line in findings))
        self.assertTrue(any('loc_201 not active' in line for line in findings))
        self.assertTrue(any('setjmp' in line and 'routed False' in line for line in findings))


if __name__ == '__main__':
    unittest.main()
