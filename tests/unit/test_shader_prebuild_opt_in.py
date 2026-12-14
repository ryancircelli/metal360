# SPDX-License-Identifier: 0BSD
"""Stage 8b is opt-in: a default build never launches the app or reads the player's support folder, and run-time
shader caches resolve outside the signed bundle."""

import argparse
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from metal360 import cache_paths, cli, prebuild
from metal360.errors import Metal360Error
from metal360.pipeline import stages


def build_args(*extra):
    return cli.build_parser().parse_args(["build", "/nonexistent/game.iso", *extra])


class ShaderPrebuildFlagTest(unittest.TestCase):
    def test_default_build_does_not_request_prebuild(self):
        self.assertFalse(build_args().shader_prebuild)

    def test_opt_in_and_legacy_opt_out_flags(self):
        self.assertTrue(build_args("--shader-prebuild").shader_prebuild)
        self.assertFalse(build_args("--no-shader-prebuild").shader_prebuild)

    def test_opt_in_and_opt_out_together_are_refused(self):
        with self.assertRaises(Metal360Error):
            build_args("--shader-prebuild", "--no-shader-prebuild")


class ShaderPrebuildStageTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.d = Path(self.tmp.name)
        self.app = self.d / "Game.app"

    def stage(self, args):
        return stages.shader_prebuild_stage(args, self.app, self.d / "work", "game-support", "-", "Game")

    def test_default_never_launches_the_app_or_reads_the_support_folder(self):
        with patch.object(prebuild, "run") as run, \
                patch.object(prebuild, "default_shader_set") as stored, \
                patch.object(prebuild, "_run_prep") as prep, \
                patch("subprocess.Popen") as popen, \
                patch("subprocess.run") as subrun:
            self.assertEqual(self.stage(build_args()), "skipped")
            self.assertEqual(self.stage(argparse.Namespace()), "skipped")   # callers without the attribute
            self.assertEqual(self.stage(build_args("--shader-set", str(self.d))), "skipped")
        for m in (run, stored, prep, popen, subrun):
            m.assert_not_called()

    def test_opt_in_with_a_shader_set_prebuilds_without_reading_the_support_folder(self):
        args = build_args("--shader-prebuild", "--shader-set", str(self.d / "set"))
        with patch.object(prebuild, "run", return_value=True) as run, \
                patch.object(prebuild, "default_shader_set") as stored:
            self.assertTrue(self.stage(args))
        stored.assert_not_called()
        run.assert_called_once_with(self.app, self.d / "work", [self.d / "set"], "-", "Game")

    def test_opt_in_without_a_shader_set_uses_the_stored_one(self):
        with patch.object(prebuild, "run", return_value=True) as run, \
                patch.object(prebuild, "default_shader_set", return_value=self.d / "stored") as stored:
            self.assertTrue(self.stage(build_args("--shader-prebuild")))
        stored.assert_called_once_with("game-support")
        run.assert_called_once_with(self.app, self.d / "work", [self.d / "stored"], "-", "Game")

    def test_opt_in_with_nothing_stored_skips_cleanly(self):
        with patch.object(prebuild, "run") as run, patch.object(prebuild, "default_shader_set", return_value=None):
            self.assertFalse(self.stage(build_args("--shader-prebuild")))
        run.assert_not_called()


class RuntimeCachePathTest(unittest.TestCase):
    def test_default_location_is_outside_the_bundle(self):
        home = Path("/Users/someone")
        got = cache_paths.runtime_cache_dir("415608c3", "rtv-bindless.ns1", home=home, env={})
        self.assertEqual(got, home / "Library" / "Caches" / "metal360" / "415608C3" / "rtv-bindless.ns1")
        self.assertFalse(cache_paths.inside_app_bundle(got))

    def test_env_override(self):
        got = cache_paths.runtime_cache_dir("4D5307E6", "abi1", env={cache_paths.ENV_ROOT: "/tmp/caches"})
        self.assertEqual(got, Path("/tmp/caches/4D5307E6/abi1"))

    def test_root_inside_an_app_is_refused(self):
        with self.assertRaises(Metal360Error):
            cache_paths.runtime_cache_root(env={cache_paths.ENV_ROOT: "/Applications/Game.app/Contents/cache"})

    def test_bad_components_are_refused(self):
        for title, abi in (("415608C", "abi"), ("41560 C3", "abi"), ("415608C3", ".."), ("415608C3", "a/b"),
                           ("415608C3", ""), ("../../x", "abi")):
            with self.subTest(title=title, abi=abi), self.assertRaises(Metal360Error):
                cache_paths.runtime_cache_dir(title, abi, home=Path("/h"), env={})


if __name__ == "__main__":
    unittest.main()
