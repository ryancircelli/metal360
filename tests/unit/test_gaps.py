# SPDX-License-Identifier: 0BSD
"""Image-backed code-gap derivation on invented PPC words and generated-code shapes."""

import struct
import tempfile
import unittest
from pathlib import Path

from metal360.analysis import gaps, model


class GapTests(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.root = Path(t.name)
        (self.root / "game_init.cpp").write_text(
            "PPCFuncMapping PPCFuncMappings[] = {\n{ 0x82000000, sub_82000000 },\n"
            "{ 0x82000020, sub_82000020 },\n};\n")
        (self.root / "game_recomp.0.cpp").write_text(
            "DEFINE_REX_FUNC(sub_82000000) {\n\t// add r3,r4,r5\n\t// mr r3,r4\n}\n")

    def image(self, words):
        data = struct.pack(f">{len(words)}I", *words)
        return model.Image(0x82000000, len(data), 0x82000000, len(data), data)

    def test_called_stub_after_terminator_is_a_gap(self):
        # blr at 0x82000004 ends the function; 0x82000008 is a one-word jump stub that a branch reaches
        words = [0x38600000, 0x4E800020, 0x4E800420, 0, 0, 0, 0, 0]
        (self.root / "game_recomp.0.cpp").write_text(
            "DEFINE_REX_FUNC(sub_82000000) {\n\t// bl 0x82000008\n\tsub_82000008(ctx, base);\n}\n")
        result = gaps.derive_gaps(self.root, self.image(words))
        rows = {int(r["address"], 16): r for r in result.data["functions"]}
        self.assertEqual(rows[0x82000008]["end"], "0x8200000C")
        self.assertIn('"0x82000008" = { end = 0x8200000C }', gaps.render_gaps_toml(result))

    def test_tail_that_jumps_back_extends_the_function_above(self):
        # blr at 0x82000004 ends the function; the word at 0x82000008 branches back to 0x82000000
        words = [0x38600000, 0x4E800020, 0x4BFFFFF8, 0, 0, 0, 0, 0]
        (self.root / "game_recomp.0.cpp").write_text(
            "DEFINE_REX_FUNC(sub_82000000) {\n\t// li r3,0\n\t// blr\n\t// b 0x82000008\n\tsub_82000008(ctx, base);\n}\n")
        result = gaps.derive_gaps(self.root, self.image(words))
        rows = {int(r["address"], 16): r for r in result.data["functions"]}
        self.assertEqual(list(rows), [0x82000000])
        self.assertEqual(rows[0x82000000]["end"], "0x8200000C")

    def test_label_inside_function_is_not_a_gap(self):
        words = [0x38600000, 0x4E800020, 0x4E800420, 0, 0, 0, 0, 0]
        (self.root / "game_recomp.0.cpp").write_text(
            "DEFINE_REX_FUNC(sub_82000000) {\n\t// b 0x82000008\nloc_82000008:\n}\n")
        result = gaps.derive_gaps(self.root, self.image(words))
        self.assertEqual(result.data["functions"], [])

    def test_padding_only_gap_is_not_derived(self):
        result = gaps.derive_gaps(self.root, self.image([0, 0, 0x60000000, 0, 0, 0, 0, 0]))
        self.assertEqual(result.status, "derived")
        self.assertEqual(result.data["functions"], [])

    def test_unaligned_data_word_is_not_a_code_target(self):
        img = self.image([0, 0, 0, 0, 0, 0, 0, 0x82000001])
        img.code_size = 16
        result = gaps.derive_gaps(self.root, img)
        self.assertTrue(all(int(r["address"], 16) % 4 == 0 for r in result.data["functions"]))

    def test_forward_jump_inside_region_is_not_terminator(self):
        self.assertFalse(gaps._ends_function(0x48000008, 0x82000010, 0x82000020))
        self.assertTrue(gaps._ends_function(0x48000008, 0x82000018, 0x82000020))


if __name__ == "__main__":
    unittest.main()
