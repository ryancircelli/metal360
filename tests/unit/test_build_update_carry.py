# SPDX-License-Identifier: 0BSD
"""Owner identity builds carry existing update assets without dropping or overwriting them."""

import tempfile
import unittest
from pathlib import Path

from metal360.build import preserve_update_assets
from metal360.errors import Metal360Error


class PreserveUpdateAssets(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.app = root / "Owner.app"
        self.source = self.app / "Contents/Resources/data/update"
        self.source.mkdir(parents=True)
        (self.source / "patch.ff").write_bytes(b"existing patch")
        (self.source / "localized").mkdir()
        (self.source / "localized/en.ff").write_bytes(b"localized update")
        self.dest = root / "work/data/update"

    def tearDown(self):
        self.tmp.cleanup()

    def test_carries_missing_files_and_is_idempotent(self):
        self.dest.mkdir(parents=True)
        (self.dest / "patch.ff").write_bytes(b"existing patch")
        self.assertEqual(preserve_update_assets(self.app, self.dest), 1)
        self.assertEqual((self.dest / "localized/en.ff").read_bytes(), b"localized update")
        self.assertEqual(preserve_update_assets(self.app, self.dest), 0)

    def test_refuses_conflicting_update_instead_of_overwriting_either(self):
        self.dest.mkdir(parents=True)
        (self.dest / "patch.ff").write_bytes(b"different selected update")
        with self.assertRaisesRegex(Metal360Error, "refusing to discard either version"):
            preserve_update_assets(self.app, self.dest)
        self.assertEqual((self.dest / "patch.ff").read_bytes(), b"different selected update")


if __name__ == "__main__":
    unittest.main()
