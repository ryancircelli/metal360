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
        self.assertEqual(found.launch_modules[0]["binary"], "title415608c3_mp")
        self.assertEqual(found.launch_modules[0]["sha256"], hashlib.sha256(synth.make_xex(TID, media_id=2)).hexdigest())
        self.assertEqual(sorted(m["file"] for m in found.modules), ["Plugin.DLL", "libs/a.xex.DLL"])
        self.assertIsNone(found.overrides)

    def found(self, files: dict[str, bytes], title_id="415608C3", game_id="g"):
        for rel, data in files.items():
            (self.game / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.game / rel).write_bytes(data)
        return discover.discover(self.root, self.game, "default.xex", title_id, game_id)

    def test_black_ops_pattern_second_executable_is_a_launch_module(self):
        x = synth.make_xex(TID)
        found = self.found({"default.xex": x, "default_mp.xex": synth.make_xex(TID, media_id=2),
                            "default_mp.xexp": x}, game_id="bo1")
        self.assertEqual([(m["file"], m["binary"]) for m in found.launch_modules], [("default_mp.xex", "bo1_mp")])
        self.assertEqual(found.modules, [])

    def test_halo_pattern_nested_dlls_keep_their_guest_path(self):
        found = self.found({"default.xex": synth.make_xex(TID), "WaveShell-Xbox.dll": dll(), "waves/L360.dll": dll(),
                            "waves/Q10.dll": dll()})
        self.assertEqual(found.launch_modules, [])
        self.assertEqual({m["file"]: m["guest_path"] for m in found.modules},
                         {"WaveShell-Xbox.dll": "WaveShell-Xbox.dll", "waves/L360.dll": "waves/L360.dll",
                          "waves/Q10.dll": "waves/Q10.dll"})

    def test_forza_pattern_dll_flagged_xex_files_are_modules_not_launch_modules(self):
        found = self.found({"default.xex": synth.make_xex(TID), "SpeechFacade_default.xex": dll(),
                            "XMediaFacade_default.xex": dll()})
        self.assertEqual(found.launch_modules, [])
        self.assertEqual(sorted(m["file"] for m in found.modules), ["SpeechFacade_default.xex", "XMediaFacade_default.xex"])

    def test_need_for_speed_pattern_xex_dll_suffix(self):
        found = self.found({"Default.XEX": synth.make_xex(TID), "Alaska.xex.DLL": dll()})
        self.assertEqual([m["file"] for m in found.modules], ["Alaska.xex.DLL"])
        self.assertEqual(found.launch_modules, [])

    def test_console_system_update_payload_is_not_game_code(self):
        found = self.found({"default.xex": synth.make_xex(TID), "$SystemUpdate/Dash.Search.xex": synth.make_xex(0xFFFE07D1),
                            "$SystemUpdate/nuihud.xex": dll(0)})
        self.assertEqual((found.modules, found.launch_modules), ([], []))

    def test_other_titles_executable_on_the_disc_is_skipped(self):
        # Mass Effect 2 ships Unreap.xex of a different title; only a same-title executable is a launch module.
        found = self.found({"default.xex": synth.make_xex(0x454108CE), "Unreap.xex": synth.make_xex(0x4D5308C5)},
                           title_id="454108CE", game_id="me2")
        self.assertEqual((found.modules, found.launch_modules), ([], []))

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

    def test_repo_games_need_no_package_except_the_three_with_core_debt(self):
        import argparse
        from metal360 import compat
        root = Path(__file__).resolve().parents[2]
        args = argparse.Namespace(generic=False, package=None, dry_run=True)
        for e in compat.load(root / "compat" / "compat.toml"):
            (self.game / "default.xex").write_bytes(synth.make_xex(int(e.title_id, 16)))
            ident = identify.annotate(identify.read_identity(self.game), root)
            with self.subTest(e.name):
                self.assertEqual(ident.slug, e.slug)
                self.assertTrue(ident.slug)
                if e.title_id in {"415608C3", "454107D9", "4D5309C9"}:   # their packages still carry core debt
                    self.assertEqual(ident.package, e.package)
                else:
                    self.assertEqual(build.choose_package(ident, root, args)["id"], "generic")

    def test_unindexed_title_builds_without_a_package(self):
        (self.game / "default.xex").write_bytes(synth.make_xex(0x12345678))
        ident = identify.read_identity(self.game)
        import argparse
        pkg = build.choose_package(ident, Path(__file__).resolve().parents[2],
                                   argparse.Namespace(generic=False, package=None, dry_run=True))
        self.assertEqual((pkg["id"], pkg["manifest_checked"]), ("generic", False))


if __name__ == "__main__":
    unittest.main()
