# SPDX-License-Identifier: 0BSD
"""`metal360 pack-ipa` and `metal360 build --target ios`: option parsing, validation, packer command lines, module staging."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from metal360 import cli, ios_build
from metal360.errors import Exit, Metal360Error
from metal360.pipeline import compile as compile_stage

from tests.unit.test_cli import run


class PackIpaCliTests(unittest.TestCase):
    def test_pack_ipa_standalone_builds_the_packer_command(self):
        args = cli.build_parser().parse_args([
            "pack-ipa", "--standalone", "--game-module", "g/nfsmw", "--base-ipa", "base.ipa",
            "--engine-dylib-dir", "eng", "--embed-m360", "a.m360", "--icon", "i.png", "--bundle-id", "com.x.y",
            "--display-name", "My Game", "--shader-seed-dir", "seed", "--shader-prebuild-dir", "nfsmw=pre",
            "--out", "My Game.ipa"])
        with mock.patch.object(ios_build, "run_pack") as pack:
            self.assertEqual(ios_build.cmd_pack_ipa(args, Path("/repo")), Exit.OK)
        root, argv = pack.call_args.args
        self.assertEqual(root, Path("/repo"))
        self.assertEqual(argv[0], "--standalone")
        pairs = dict(zip(argv[1::2], argv[2::2]))
        self.assertEqual(pairs["--bundle-id"], "com.x.y")
        self.assertEqual(pairs["--display-name"], "My Game")
        self.assertEqual(pairs["--embed-m360"], "a.m360")
        self.assertEqual(pairs["--output"], "My Game.ipa")
        self.assertEqual(pairs["--shader-prebuild-dir"], "nfsmw=pre")
        self.assertEqual(pairs["--game-module"], "g/nfsmw")

    def test_pack_ipa_multi_game_has_no_standalone_flag(self):
        args = cli.build_parser().parse_args(["pack-ipa", "--game-module", "a", "--game-module", "b"])
        with mock.patch.object(ios_build, "run_pack") as pack:
            ios_build.cmd_pack_ipa(args, Path("/repo"))
        self.assertNotIn("--standalone", pack.call_args.args[1])
        self.assertEqual(pack.call_args.args[1].count("--game-module"), 2)

    def test_pack_ipa_usage_errors(self):
        for argv, text in ((["pack-ipa"], "at least one --game-module"),
                           (["pack-ipa", "--standalone", "--game-module", "a", "--game-module", "b"], "exactly one"),
                           (["pack-ipa", "--game-module", "a", "--bundle-id", "x.y"], "need --standalone"),
                           (["pack-ipa", "--standalone", "--multi-game", "--game-module", "a"], "not both")):
            code, _, err = run(*argv)
            self.assertEqual(code, Exit.USAGE, argv)
            self.assertIn(text, err)

    def test_pack_ipa_runs_the_real_script_and_reports_its_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, _, err = run("pack-ipa", "--standalone", "--base-ipa", str(Path(tmp) / "none.ipa"),
                               "--engine-dylib-dir", tmp, "--game-module", tmp, "--out", str(Path(tmp) / "o.ipa"))
        self.assertEqual(code, Exit.INSTALL)
        self.assertIn("Packing the .ipa failed", err)


class BuildTargetTests(unittest.TestCase):
    def parse(self, *extra):
        return cli.build_parser().parse_args(["build", "game", *extra])

    def test_target_defaults_to_macos(self):
        args = self.parse()
        self.assertEqual(args.target, "macos")
        ios_build.check_build_options(args)

    def test_target_ios_options_parse(self):
        args = self.parse("--target", "ios", "--ios-sdk-dir", "/sdk", "--engine-dylib-dir", "e", "--base-ipa", "b.ipa",
                          "--embed-m360", "g.m360", "--icon", "i.png", "--shader-seed-dir", "s",
                          "--shader-prebuild-dir", "p", "--multi-game", "--out", "G.ipa")
        self.assertEqual((args.target, args.multi_game, args.out), ("ios", True, Path("G.ipa")))
        self.assertEqual(args.ios_sdk_dir, Path("/sdk"))
        self.assertEqual(args.shader_prebuild_dir, ["p"])

    def test_ios_only_options_are_refused_for_macos_builds(self):
        with self.assertRaisesRegex(Metal360Error, "--icon.*only apply with --target ios"):
            ios_build.check_build_options(self.parse("--icon", "i.png"))

    def test_ios_out_must_be_an_ipa_and_inputs_must_exist(self):
        with self.assertRaisesRegex(Metal360Error, "must be an .ipa"):
            ios_build.check_build_options(self.parse("--target", "ios", "--out", "App.app"))
        with self.assertRaisesRegex(Metal360Error, "--embed-m360 .* does not exist"):
            ios_build.check_build_options(self.parse("--target", "ios", "--embed-m360", "/nope/g.m360"))

    def test_bad_target_is_a_usage_error(self):
        code, _, err = run("build", "game", "--target", "tvos")
        self.assertEqual(code, Exit.USAGE)


class IOSStagingTests(unittest.TestCase):
    def test_stage_module_writes_manifest_and_companions(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            main, mp = tmp / "main.dylib", tmp / "libgame_bo2mp.dylib"
            main.write_bytes(b"m")
            mp.write_bytes(b"c")
            out = ios_build.stage_module(tmp / "mod", game_id="bo2", display_name="Black Ops II", title_id="415608C3",
                                         executable="default.xex", dylib=main,
                                         companions=[("default_mp.xex", mp)], extra_dylibs=[], cover=None)
            manifest = json.loads((out / "GameModule.json").read_text())
            self.assertEqual(manifest["dylibName"], "libgame_bo2.dylib")
            self.assertEqual(manifest["launchModules"], {"default.xex": "libgame_bo2.dylib",
                                                         "default_mp.xex": "libgame_bo2mp.dylib"})
            self.assertEqual(manifest["entrySymbol"], "rex_ios_run_title")
            self.assertTrue((out / "libgame_bo2.dylib").is_file() and (out / "libgame_bo2mp.dylib").is_file())

    def test_engine_dylibs_are_found_beside_librexbase(self):
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp) / "rexglue-sdk" / "lib"
            lib.mkdir(parents=True)
            (lib / "librexbase.dylib").write_bytes(b"x")
            self.assertEqual(ios_build.find_engine_dylib_dir(Path(tmp)), lib)
            with self.assertRaises(Metal360Error):
                ios_build.find_engine_dylib_dir(Path(tmp) / "empty")


class IOSProjectTests(unittest.TestCase):
    def test_ios_project_is_a_shared_library_with_the_title_dylib_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            compile_stage.write_project(project, "nfsmw", "default.xex", project / "out" / "default", Path("/sdk"),
                                        None, True, None, ios=True)
            cmake = (project / "CMakeLists.txt").read_text()
            self.assertIn("add_library(game_nfsmw SHARED", cmake)
            self.assertIn('OUTPUT_NAME game_nfsmw', cmake)
            self.assertNotIn("@", cmake.replace("@rpath", "").replace("@loader_path", "")
                             .replace("@executable_path", ""))
            main = (project / "src" / "main.cpp").read_text()
            self.assertIn("REX_TITLE_DYLIB(ReXGameApp)", main)
            self.assertIn('__attribute__((visibility("default"))) void rex::RegisterGame(rex::GameApi& api)', main)
            self.assertNotIn("REX_GAME_APP(", main)

    def test_ios_project_applies_dylib_slimming_flags_and_o2_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            compile_stage.write_project(project, "nfsmw", "default.xex", project / "out" / "default", Path("/sdk"),
                                        None, True, None, ios=True)
            cmake = (project / "CMakeLists.txt").read_text()
            for flag in ("-fvisibility=hidden", "-fvisibility-inlines-hidden",
                         "-ffunction-sections", "-fdata-sections",
                         "-Wl,-dead_strip", "-Wl,-x", "$<$<CONFIG:Release>:-O2>"):
                self.assertIn(flag, cmake)
            self.assertIn("target_compile_options(nfsmw_recompiled PRIVATE ${M360_RECOMP_OPTIONS} ${M360_IOS_SLIM_COMPILE_FLAGS})", cmake)
            self.assertIn("target_compile_options(game_nfsmw PRIVATE ${M360_IOS_SLIM_COMPILE_FLAGS})", cmake)
            self.assertIn("target_link_options(game_nfsmw PRIVATE ${M360_IOS_SLIM_LINK_FLAGS})", cmake)

    def test_ios_project_propagates_thinlto_to_compile_and_link_options(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            analysis = root / "analysis"
            analysis.mkdir()
            (analysis / "lto.json").write_text(json.dumps({"status": "derived"}), encoding="utf-8")
            project = root / "project"
            compile_stage.write_project(project, "nfsmw", "default.xex", project / "out" / "default", Path("/sdk"),
                                        analysis, False, None, ios=True)
            cmake = (project / "CMakeLists.txt").read_text()
            self.assertIn("target_compile_options(nfsmw_recompiled PRIVATE ${M360_RECOMP_OPTIONS} ${M360_IOS_SLIM_COMPILE_FLAGS};-flto=thin)", cmake)
            self.assertIn("target_link_options(game_nfsmw PRIVATE ${M360_IOS_SLIM_LINK_FLAGS};-flto=thin)", cmake)

    def test_ios_configure_args_target_iphoneos_arm64(self):
        args = compile_stage.ios_configure_args(Path("p"), Path("b"), "/sdk/iPhoneOS.sdk")
        self.assertIn("-DCMAKE_SYSTEM_NAME=iOS", args)
        self.assertIn("-DCMAKE_OSX_SYSROOT=/sdk/iPhoneOS.sdk", args)
        self.assertIn("-DCMAKE_OSX_ARCHITECTURES=arm64", args)


if __name__ == "__main__":
    unittest.main()
