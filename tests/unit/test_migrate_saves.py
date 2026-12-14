# SPDX-License-Identifier: 0BSD
"""`metal360 migrate-saves`: legacy support folders move to <title_id>/, never overwriting."""

import contextlib
import io
import tempfile
import unittest
from pathlib import Path

from metal360 import cli, migrate_saves


def write(path: Path, data: bytes = b"x") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


class MigrateSavesTests(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)

    def test_dry_run_changes_nothing(self):
        write(self.root / "bo2-360-nx" / "profile" / "save.bin", b"s")
        res = migrate_saves.migrate(self.root)
        self.assertEqual(res[0].moved, ["profile/save.bin"])
        self.assertTrue((self.root / "bo2-360-nx" / "profile" / "save.bin").exists())
        self.assertFalse((self.root / "415608C3").exists())

    def test_apply_renames_whole_folder(self):
        write(self.root / "nfsmw-360" / "a" / "b.bin", b"1")
        migrate_saves.migrate(self.root, apply=True)
        self.assertEqual((self.root / "454107D9" / "a" / "b.bin").read_bytes(), b"1")
        self.assertFalse((self.root / "nfsmw-360").exists())

    def test_two_legacy_names_merge_without_overwriting(self):
        write(self.root / "bo2-360-nx" / "save.bin", b"old")
        write(self.root / "bo2-plain" / "save.bin", b"different")
        write(self.root / "bo2-plain" / "same.bin", b"s")
        write(self.root / "bo2-360-nx" / "same.bin", b"s")
        write(self.root / "bo2-plain" / "extra.toml", b"e")
        res = migrate_saves.migrate(self.root, apply=True)
        self.assertEqual((self.root / "415608C3" / "save.bin").read_bytes(), b"old")
        self.assertEqual((self.root / "415608C3" / "extra.toml").read_bytes(), b"e")
        self.assertEqual((self.root / "bo2-plain" / "save.bin").read_bytes(), b"different")   # conflict kept
        self.assertFalse((self.root / "bo2-360-nx").exists())
        self.assertEqual(res[1].collisions, ["save.bin"])
        self.assertEqual(res[1].dropped_identical, ["same.bin"])

    def test_title_id_folder_with_name_suffix_is_canonicalised(self):
        write(self.root / "4D5307E6 [Halo 3]" / "x.bin")
        write(self.root / "415608C3" / "keep.bin")
        migrate_saves.migrate(self.root, apply=True)
        self.assertTrue((self.root / "4D5307E6" / "x.bin").exists())
        self.assertTrue((self.root / "415608C3" / "keep.bin").exists())

    def test_symlinks_are_not_followed(self):
        outside = self.root / "outside"
        write(outside / "secret.bin")
        (self.root / "fh1").mkdir()
        (self.root / "fh1" / "link").symlink_to(outside, target_is_directory=True)
        res = migrate_saves.migrate(self.root, apply=True)
        self.assertEqual(res[0].skipped_symlinks, ["link"])
        self.assertTrue((outside / "secret.bin").exists())
        self.assertFalse((self.root / "4D5309C9" / "link").exists())

    def test_cli_is_dry_run_unless_apply(self):
        write(self.root / "me2" / "f")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(cli.main(["migrate-saves", "--support-root", str(self.root)]), 0)
        self.assertIn("Dry run", out.getvalue())
        self.assertTrue((self.root / "me2" / "f").exists())
        with contextlib.redirect_stdout(io.StringIO()):
            cli.main(["migrate-saves", "--support-root", str(self.root), "--apply"])
        self.assertTrue((self.root / "454108CE" / "f").exists())


if __name__ == "__main__":
    unittest.main()
