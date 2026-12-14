# SPDX-License-Identifier: 0BSD
import plistlib
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from metal360.cli import build_parser
from metal360.errors import Metal360Error
from metal360.split_screen import app_executable, create_launcher, instance_environment


def make_game(path: Path) -> Path:
    macos = path / "Contents/MacOS"
    macos.mkdir(parents=True)
    exe = macos / "game-launcher"
    exe.write_text("#!/bin/sh\nexit 0\n")
    exe.chmod(0o755)
    (path / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleExecutable": "game-launcher", "CFBundleName": "Test Game",
        "Metal360Game": "test", "Metal360SupportName": "Test Game",
    }))
    return path


class SplitScreenTest(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.tmp = Path(d.name)

    def test_instance_environment_sets_copy_identity_claims_ports_and_mute(self):
        claims = Path("/tmp/pad-claims.txt")
        first = instance_environment(0, 2, claims)
        second = instance_environment(1, 2, claims)
        assert first["REX_INSTANCE"] == "0"
        assert second["REX_INSTANCE"] == "1"
        assert first["REX_INSTANCE_COUNT"] == second["REX_INSTANCE_COUNT"] == "2"
        assert first["REX_PAD_CLAIMS_FILE"] == second["REX_PAD_CLAIMS_FILE"] == str(claims)
        assert first["REX_NET_SYSTEM_PORT_OFFSET"] == second["REX_NET_SYSTEM_PORT_OFFSET"] == "30000"
        assert "REX_APU_MUTE" not in first
        assert second["REX_APU_MUTE"] == "true"
        assert "REX_UI_SDL_START_MINIMIZED" not in first
        assert "REX_UI_SDL_START_MINIMIZED" not in second
        assert second["REX_UI_FULLSCREEN"] == "false"


    def test_instance_environment_rejects_invalid_range(self):
        for index, count in [(-1, 2), (0, 1), (8, 8), (0, 9)]:
            with self.subTest(index=index, count=count), self.assertRaises(ValueError):
                instance_environment(index, count, Path("claims"))


    def test_cli_parses_fixed_and_interactive_copy_counts(self):
        tmp_path = self.tmp
        app = tmp_path / "Game.app"
        out = tmp_path / "Split Screen.app"
        assert build_parser().parse_args(["split-screen", str(app), "--out", str(out), "--copies", "2"]).copies == 2
        assert build_parser().parse_args(["split-screen", str(app), "--out", str(out), "--ask"]).ask


    def test_launcher_is_self_contained_bundle_with_embedded_game(self):
        tmp_path = self.tmp
        game = make_game(tmp_path / "Game.app")
        with patch("metal360.split_screen.subprocess.run") as signer:
            out = create_launcher(game, tmp_path / "Split Screen.app", 2)
        signer.assert_called_once()
        self.assertEqual(signer.call_args.args[0][1:5], ["--force", "--deep", "--sign", "-"])
        info = plistlib.loads((out / "Contents/Info.plist").read_bytes())
        executable = out / "Contents/MacOS/Split Screen"
        script = executable.read_text()
        assert script.startswith("#!/usr/bin/env python3\n")
        assert info["CFBundleExecutable"] == "Split Screen"
        assert str(game.resolve()) in script
        assert "'default_game':" in script
        assert "REX_INSTANCE_COUNT" in script
        assert "METAL360_SPLIT_SCREEN_NONINTERACTIVE" in script
        assert "REX_UI_SDL_START_MINIMIZED" not in script
        assert "items 3 thru -1" in script
        assert "__METAL360_CONFIG__" not in script
        assert executable.stat().st_mode & 0o111


    def test_app_validation_rejects_non_metal360_bundle(self):
        tmp_path = self.tmp
        app = make_game(tmp_path / "Legacy.app")
        path = app / "Contents/Info.plist"
        info = plistlib.loads(path.read_bytes())
        del info["Metal360Game"]
        path.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(Metal360Error, "Not a metal360 game app"):
            app_executable(app)


    @unittest.skipUnless(sys.platform == "darwin", "signs a real app bundle with /usr/bin/codesign")
    def test_noninteractive_launcher_reports_invalid_selection_without_dialog(self):
        tmp_path = self.tmp
        game = make_game(tmp_path / "Game.app")
        out = create_launcher(game, tmp_path / "Split Screen.app", 2)
        script = out / "Contents/MacOS/Split Screen"
        env = os.environ.copy()
        env["METAL360_SPLIT_SCREEN_NONINTERACTIVE"] = "1"
        env["METAL360_SPLIT_SCREEN_GAME"] = str(tmp_path / "different.app")
        result = subprocess.run([sys.executable, str(script)], env=env, capture_output=True, text=True)
        assert result.returncode == 1
        assert "selected app is not in the generated metal360 game list" in result.stderr
