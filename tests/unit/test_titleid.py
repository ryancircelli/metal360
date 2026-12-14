# SPDX-License-Identifier: 0BSD
"""Canonical title ids with an ignored human-readable suffix."""

import tempfile
import unittest
from pathlib import Path

from metal360 import titleid


class ParseTests(unittest.TestCase):
    def test_suffixes_are_ignored(self):
        for text in ("415608C3", "415608c3", "415608C3 [Call of Duty Black Ops II]", "415608C3 - Black Ops II",
                     "415608C3_x", "415608C3.m360", "415608C3 [Name].m360", "  415608C3 "):
            with self.subTest(text):
                self.assertEqual(titleid.parse(text), "415608C3")

    def test_paths_use_the_last_component(self):
        self.assertEqual(titleid.parse(Path("/games/415608C3 [Black Ops II]/")), "415608C3")
        self.assertEqual(titleid.parse("Assets/4d5307e6 [Halo 3].m360"), "4D5307E6")

    def test_non_ids(self):
        for text in ("bo2-360-nx", "415608C", "415608C3X", "4156 08C3", "", "G15608C3"):
            with self.subTest(text):
                self.assertIsNone(titleid.parse(text))

    def test_find_matches_any_suffix(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            (root / "415608C3 [Black Ops II]").mkdir()
            (root / "415608C3.toml").write_text("")
            (root / "454107D9").mkdir()
            self.assertEqual([p.name for p in titleid.find(root, "415608c3")], ["415608C3 [Black Ops II]", "415608C3.toml"])
            self.assertEqual([p.name for p in titleid.find(root, "415608C3", dirs=True)], ["415608C3 [Black Ops II]"])
            self.assertEqual(titleid.find(root / "missing", "415608C3"), [])


if __name__ == "__main__":
    unittest.main()
