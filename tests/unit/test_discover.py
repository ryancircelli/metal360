# SPDX-License-Identifier: 0BSD
"""Zero-TOML build inputs: modules read from XEX2 headers, optional overrides found by title id."""

import hashlib
import tempfile
import unittest
from pathlib import Path

from metal360 import build, discover, identify
from tests.fixtures.formats import synth

TID = 0x415608C3


def dll(tid=TID) -> bytes:
    data = bytearray(synth.make_xex(tid))
    data[4:8] = (8).to_bytes(4, "big")   # module flags: DLL module
    return bytes(data)


class DiscoverTests(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name) / "repo"
        self.game = Path(d.name) / "game"
        self.game.mkdir(parents=True)
        self.root.mkdir()

    def test_xexp_patch_is_not_an_executable(self):
        (self.game / "default.xex").write_bytes(synth.make_xex(TID))
        (self.game / "default.xexp").write_bytes(synth.make_xex(TID))   # a delta patch can start with an XEX2 header
        found = discover.discover(self.root, self.game, "default.xex", "415608C3", "title415608c3")
        self.assertEqual((found.launch_modules, found.modules), ([], []))

    def test_modules_and_companions_found_by_magic(self):
        (self.game / "default.xex").write_bytes(synth.make_xex(TID))
        (self.game / "default_mp.xex").write_bytes(synth.make_xex(TID, media_id=2))
        (self.game / "Plugin.DLL").write_bytes(dll())
        (self.game / "libs").mkdir()
        (self.game / "libs" / "a.xex.DLL").write_bytes(dll())
        (self.game / "movie.bik").write_bytes(b"BIKi" + b"\0" * 64)
        found = discover.discover(self.root, self.game, "default.xex", "415608C3", "title415608c3")
        self.assertEqual([m["file"] for m in found.launch_modules], ["default_mp.xex"])
        self.assertEqual(found.launch_modules[0]["binary"], "default_mp")
        self.assertEqual(found.launch_modules[0]["sha256"], hashlib.sha256(synth.make_xex(TID, media_id=2)).hexdigest())
        self.assertEqual(sorted(m["file"] for m in found.modules), ["Plugin.DLL", "libs/a.xex.DLL"])
        self.assertIsNone(found.overrides)

    def test_main_executable_is_matched_case_insensitively(self):
        (self.game / "Default.XEX").write_bytes(synth.make_xex(TID))
        found = discover.discover(self.root, self.game, "default.xex", "415608C3", "g")
        self.assertEqual((found.modules, found.launch_modules), ([], []))

    def test_overrides_by_title_id_with_optional_name(self):
        (self.root / "overrides").mkdir()
        (self.root / "overrides" / "415608C3 [Black Ops II].toml").write_text("")
        self.assertEqual(discover.find_overrides(self.root, "415608C3").name, "415608C3 [Black Ops II].toml")
        (self.root / "overrides" / "415608C3 [Black Ops II].toml").unlink()
        pkg = self.root / "packages" / "415608C3 - Black Ops II"
        pkg.mkdir(parents=True)
        (pkg / "overrides.toml").write_text("")
        (pkg / "default_mp-overrides.toml").write_text("")
        self.assertEqual(discover.find_overrides(self.root, "415608c3"), pkg / "overrides.toml")
        (self.game / "default.xex").write_bytes(synth.make_xex(TID))
        (self.game / "default_mp.xex").write_bytes(synth.make_xex(TID))
        found = discover.discover(self.root, self.game, "default.xex", "415608C3", "g")
        self.assertEqual(found.launch_modules[0]["overrides"], str(pkg / "default_mp-overrides.toml"))
        self.assertIsNone(discover.find_overrides(self.root, "454107D9"))

    def test_unindexed_title_builds_without_a_package(self):
        (self.game / "default.xex").write_bytes(synth.make_xex(0x12345678))
        ident = identify.read_identity(self.game)
        import argparse
        pkg = build.choose_package(ident, Path(__file__).resolve().parents[2],
                                   argparse.Namespace(generic=False, package=None, dry_run=True))
        self.assertEqual((pkg["id"], pkg["manifest_checked"]), ("generic", False))


if __name__ == "__main__":
    unittest.main()
