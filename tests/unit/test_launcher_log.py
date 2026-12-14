# SPDX-License-Identifier: 0BSD
"""The app launcher logs how the game ended and who sent a signal it passed on (cmake/launcher.c)."""

import os
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from metal360.bundle import LAUNCHER_SOURCE


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("cc"), "macOS launcher")
class LauncherLogTest(unittest.TestCase):
    def test_a_terminate_is_logged_with_its_sender_and_the_game_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            macos = root / "Fake.app/Contents/MacOS"
            macos.mkdir(parents=True)
            (root / "Fake.app/Contents/Info.plist").write_bytes(plistlib.dumps(
                {"CFBundleExecutable": "Fake", "CFBundleIdentifier": "test.fake", "Metal360Game": "fakegame"}))
            game = macos / "fakegame"
            game.write_text('#!/bin/sh\ntrap "exit 3" TERM\nsleep 30 & wait\n')
            game.chmod(0o755)
            subprocess.run(["cc", "-Wall", "-Werror", "-o", str(macos / "Fake"), str(LAUNCHER_SOURCE),
                            "-framework", "CoreFoundation", "-framework", "CoreGraphics"],
                           check=True)
            for name in ("data", "support", "logs"):
                (root / name).mkdir()
            (root / "support/data_path.txt").write_text(str(root / "data"))
            env = dict(os.environ, METAL360_SUPPORT_DIR=str(root / "support"), METAL360_LOG_DIR=str(root / "logs"))
            launcher = subprocess.Popen([str(macos / "Fake")], env=env)
            deadline = time.time() + 30  # signal only once the game runs (a new binary's first start can be slow)
            while time.time() < deadline and subprocess.run(["pgrep", "-P", str(launcher.pid)],
                                                            capture_output=True).returncode != 0:
                time.sleep(0.1)
            time.sleep(0.2)
            launcher.send_signal(signal.SIGTERM)
            self.assertEqual(launcher.wait(30), 3)
            line = (root / "logs/launcher.log").read_text()
            self.assertIn("exited with code 3", line)
            self.assertIn(f"launcher passed on signal 15 (Terminated: 15) from process {os.getpid()}", line)

    def test_no_dialog_request_skips_the_alert(self):
        # review 12-08 finding 10: a headless prep or test launch with no game data must not open (and wait on) an alert
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            macos = root / "Fake.app/Contents/MacOS"
            macos.mkdir(parents=True)
            (root / "Fake.app/Contents/Info.plist").write_bytes(plistlib.dumps(
                {"CFBundleExecutable": "Fake", "CFBundleIdentifier": "test.fake", "Metal360Game": "fakegame"}))
            subprocess.run(["cc", "-Wall", "-Werror", "-o", str(macos / "Fake"), str(LAUNCHER_SOURCE),
                            "-framework", "CoreFoundation", "-framework", "CoreGraphics"],
                           check=True)
            bin_dir, marker = root / "bin", root / "dialog-shown"
            bin_dir.mkdir()
            (bin_dir / "osascript").write_text(f"#!/bin/sh\ntouch {marker}\n")
            (bin_dir / "osascript").chmod(0o755)
            for name in ("support", "logs"):
                (root / name).mkdir()
            env = dict(os.environ, METAL360_SUPPORT_DIR=str(root / "support"), METAL360_LOG_DIR=str(root / "logs"),
                       PATH=f"{bin_dir}:{os.environ['PATH']}")
            env.pop("METAL360_NO_DIALOG", None)
            r = subprocess.run([str(macos / "Fake")], env=dict(env, METAL360_NO_DIALOG="1"), capture_output=True,
                               text=True, timeout=30)
            self.assertEqual(r.returncode, 71)
            self.assertIn("No game data folder", r.stderr)
            self.assertFalse(marker.exists())
            r = subprocess.run([str(macos / "Fake")], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(r.returncode, 71)
            self.assertTrue(marker.exists())   # a normal (Finder) launch still shows the alert

    def test_option_key_split_screen_picker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            macos = root / "Fake.app/Contents/MacOS"
            macos.mkdir(parents=True)
            (root / "Fake.app/Contents/Info.plist").write_bytes(plistlib.dumps(
                {"CFBundleExecutable": "Fake", "CFBundleName": "Fake Game",
                 "CFBundleIdentifier": "test.fake", "Metal360Game": "fakegame"}))
            out_file = root / "game-env.txt"
            game = macos / "fakegame"
            game.write_text(f'#!/bin/sh\nprintf "%s" "${{REX_SPLIT_SCREEN_COPIES:-solo}}" > "{out_file}"\n')
            game.chmod(0o755)
            subprocess.run(["cc", "-Wall", "-Werror", "-o", str(macos / "Fake"), str(LAUNCHER_SOURCE),
                            "-framework", "CoreFoundation", "-framework", "CoreGraphics"],
                           check=True)
            for name in ("data", "support", "logs", "bin"):
                (root / name).mkdir()
            (root / "support/data_path.txt").write_text(str(root / "data"))
            marker = root / "picker-shown"
            osascript = root / "bin/osascript"
            osascript.write_text(
                f'#!/bin/sh\ntouch "{marker}"\n'
                'if [ -n "$FAKE_OSASCRIPT_EXIT" ]; then exit "$FAKE_OSASCRIPT_EXIT"; fi\n'
                'printf "%s\\n" "$FAKE_OSASCRIPT_CHOICE"\n'
            )
            osascript.chmod(0o755)

            base_env = dict(os.environ, METAL360_SUPPORT_DIR=str(root / "support"),
                            METAL360_LOG_DIR=str(root / "logs"), PATH=f"{root / 'bin'}:{os.environ['PATH']}")
            for k in ("METAL360_NO_DIALOG", "METAL360_OPTION_PICKER", "REX_INSTANCE",
                      "BO2_INSTANCE", "REX_SPLIT_SCREEN_COPIES"):
                base_env.pop(k, None)

            # 1. Normal launch (Option not held): picker is skipped, game launches solo.
            r = subprocess.run([str(macos / "Fake")], env=base_env, timeout=30)
            self.assertEqual(r.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertEqual(out_file.read_text(), "solo")

            # 2. Option held -> "Solo (1 Copy)", "2 Copies", "4 Copies".
            for choice, expected in [("Solo (1 Copy)", "solo"), ("2 Copies", "2"), ("4 Copies", "4")]:
                marker.unlink(missing_ok=True)
                out_file.unlink(missing_ok=True)
                env = dict(base_env, METAL360_OPTION_PICKER="1", FAKE_OSASCRIPT_CHOICE=choice)
                r = subprocess.run([str(macos / "Fake")], env=env, timeout=30)
                self.assertEqual(r.returncode, 0)
                self.assertTrue(marker.exists(), f"picker should run for {choice}")
                self.assertEqual(out_file.read_text(), expected)

            # 3. Option held -> cancelled dialog exits 0 without starting the game.
            marker.unlink(missing_ok=True)
            out_file.unlink(missing_ok=True)
            env = dict(base_env, METAL360_OPTION_PICKER="1", FAKE_OSASCRIPT_EXIT="1")
            r = subprocess.run([str(macos / "Fake")], env=env, timeout=30)
            self.assertEqual(r.returncode, 0)
            self.assertTrue(marker.exists())
            self.assertFalse(out_file.exists())

            # 4. METAL360_NO_DIALOG or REX_INSTANCE bypasses the picker even if Option is held.
            for extra in ({"METAL360_NO_DIALOG": "1"}, {"REX_INSTANCE": "0"}):
                marker.unlink(missing_ok=True)
                out_file.unlink(missing_ok=True)
                env = dict(base_env, METAL360_OPTION_PICKER="1", FAKE_OSASCRIPT_CHOICE="4 Copies", **extra)
                r = subprocess.run([str(macos / "Fake")], env=env, timeout=30)
                self.assertEqual(r.returncode, 0)
                self.assertFalse(marker.exists())
                self.assertEqual(out_file.read_text(), "solo")


if __name__ == "__main__":
    unittest.main()
