# SPDX-License-Identifier: 0BSD
"""Stage 8b finds a stored shader set (shader list + pipeline list of one title) and skips cleanly without one."""

import tempfile
import os
import sys
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from metal360 import prebuild



XSH = b"XESH" + (0x20201219).to_bytes(4, "big")          # the engine's set headers: magic, format version big endian
XPSO = b"XEPSXMTL" + (0x20260530).to_bytes(4, "big")


def rec(i):
    """One 120-byte record, whole in both formats (.xsh head with 27 ucode dwords; one .metal.xpso record)."""
    return i.to_bytes(8, "little") + (27).to_bytes(4, "little") + bytes(108)

class ShaderSetTest(unittest.TestCase):
    def test_timeout_terminates_the_entire_prep_process_group(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            marker = d / "orphan-ran"
            child = "import time; from pathlib import Path; time.sleep(.5); Path(%r).write_text('alive')" % str(marker)
            script = d / "launcher.py"
            script.write_text("#!/usr/bin/env python3\nimport subprocess, sys, time\n"
                              f"subprocess.Popen([sys.executable, '-c', {child!r}])\n"
                              "time.sleep(2)\n")
            script.chmod(0o755)
            with patch.object(prebuild, "PREP_TIMEOUT_S", 0.05):
                # Run a tiny launcher that starts a child in the same process group.
                result = prebuild._run_prep(script, os.environ | {"PATH": os.environ["PATH"]})
            self.assertIsNone(result)
            time.sleep(0.6)
            self.assertFalse(marker.exists())

    def test_prep_queues_as_a_solo_runq_job_with_only_its_own_settings(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            runq, seen, out = d / "runq", d / "args.txt", d / "out"
            runq.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > " + str(seen) + "\n"
                            "while [ \"$1\" != --out ]; do shift; done; mkdir -p \"$2\"; echo 0 > \"$2/.runq_exit\"\n")
            runq.chmod(0o755)
            env = dict(os.environ, REX_METAL_SHADER_PREP="/x/status.json")
            with patch.dict(os.environ, {"RUNQ": str(runq)}), patch.dict(os.environ, {}, clear=False):
                os.environ.pop("RUNQ_JOB", None)
                self.assertEqual(prebuild._run_prep(Path("/app/Game"), env, out), 0)
            args = seen.read_text().split("\n")
            self.assertIn("--solo", args)
            self.assertEqual(args[args.index("--timeout") + 1], str(prebuild.RUNQ_PREP_TIMEOUT_S))
            self.assertIn("REX_METAL_SHADER_PREP=/x/status.json", args)
            self.assertEqual(sum(a.startswith("PATH=") for a in args), 0)
            self.assertEqual(args[args.index("--") + 1], "/app/Game")

    def fake_runq(self, d: Path, exit_file: int, verdict: int) -> tuple[Path, Path]:
        runq, seen = d / "runq", d / "args.txt"
        runq.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" > " + str(seen) + "\n"
                        f"while [ \"$1\" != --out ]; do shift; done; mkdir -p \"$2\"; echo {exit_file} > \"$2/.runq_exit\"\n"
                        f"exit {verdict}\n")
        runq.chmod(0o755)
        return runq, seen

    def test_queued_prep_sends_its_settings_and_the_callers_data_override(self):
        # review 12-08 finding 11: the daemon starts jobs from its own environment, so a value equal to the caller's
        # (the exported <GAME>_DATA, or a REX_ setting the caller happens to share) must still be sent
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            runq, seen = self.fake_runq(d, 1, 1)
            app = d / "Game.app"
            (app / "Contents" / "MacOS").mkdir(parents=True)
            (app / "Contents" / "Info.plist").write_bytes(prebuild.bundle.plistlib.dumps(
                {"CFBundleExecutable": "Game", "Metal360DataEnv": "FAKEGAME_DATA"}))
            sset = d / "set"
            sset.mkdir()
            (sset / "T.xsh").write_bytes(XSH); (sset / "T.metal.xpso").write_bytes(XPSO)
            with patch.dict(os.environ, {"RUNQ": str(runq), "FAKEGAME_DATA": "/games/fake", "REX_HEADLESS": "true"}):
                os.environ.pop("RUNQ_JOB", None)
                self.assertFalse(prebuild.run(app, d / "work", [sset], "-", "Game"))
            args = seen.read_text().split("\n")
            self.assertIn("FAKEGAME_DATA=/games/fake", args)
            self.assertIn("REX_HEADLESS=true", args)
            self.assertIn("METAL360_NO_DIALOG=1", args)
            self.assertEqual(sum(a.startswith("PATH=") for a in args), 0)

    def test_an_invalid_queue_verdict_fails_the_prep(self):
        # runq marks the job invalid (wait exits 2) although the wrapped launcher itself exited 0
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            runq, _ = self.fake_runq(d, 0, 2)
            with patch.dict(os.environ, {"RUNQ": str(runq)}):
                os.environ.pop("RUNQ_JOB", None)
                self.assertEqual(prebuild._run_prep(Path("/app/Game"), dict(os.environ), d / "out", {}), 2)
            runq, _ = self.fake_runq(d, 0, 0)
            with patch.dict(os.environ, {"RUNQ": str(runq)}):
                os.environ.pop("RUNQ_JOB", None)
                self.assertEqual(prebuild._run_prep(Path("/app/Game"), dict(os.environ), d / "out2", {}), 0)

    def test_staged_app_swap_keeps_the_new_signed_copy_and_discards_backup(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            app, staged = root / "Game.app", root / ".Game.prebuild-1.app"
            app.mkdir(); staged.mkdir()
            (app / "payload").write_text("old")
            (staged / "payload").write_text("signed-new")
            prebuild._pack_staged(app, staged)
            self.assertEqual((app / "payload").read_text(), "signed-new")
            self.assertFalse(staged.exists())
            self.assertFalse(any("prebuild-backup" in p.name for p in root.iterdir()))

    def test_set_needs_both_files(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            (d / "415608C3.xsh").write_bytes(b"x")
            self.assertIsNone(prebuild._set_files(d))
            (d / "415608C3.metal.xpso").write_bytes(b"x")
            self.assertEqual(prebuild._set_files(d), (d / "415608C3.xsh", d / "415608C3.metal.xpso"))

    def test_missing_set_skips_and_leaves_app(self):
        with tempfile.TemporaryDirectory() as d:
            app = Path(d) / "Game.app"
            self.assertFalse(prebuild.run(app, Path(d), [Path(d) / "none"], "-", "Game"))
            self.assertFalse(app.exists())

    def test_union_keeps_one_header_and_every_record(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            owner, app = d / "owner", d / "Old.app" / prebuild.APP_SET_DIRS[1]
            for folder, i in ((owner, 1), (app, 2)):
                folder.mkdir(parents=True)
                (folder / "415608C3.xsh").write_bytes(XSH + rec(i))
                (folder / "415608C3.metal.xpso").write_bytes(XPSO + rec(i))
            other = d / "other"
            other.mkdir()
            (other / "415608C3.xsh").write_bytes(XSH[:-1] + b"\x20" + rec(3))  # another format version
            (other / "415608C3.metal.xpso").write_bytes(XPSO + rec(3))
            xsh, xpso = prebuild.merge_sets([owner, d / "Old.app", other], d / "out")
            self.assertEqual(xsh.read_bytes(), XSH + rec(1) + rec(2))
            self.assertEqual(xpso.read_bytes(), XPSO + rec(1) + rec(2))

    def test_union_writes_each_record_once(self):
        # review 12-08b finding 4: every build packs the owner's list and every install merged the old app's list back
        # in, so repeated records doubled the files each cycle
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            owner, app = d / "owner", d / "app"
            for folder, body in ((owner, rec(1) + rec(1) + rec(2)), (app, rec(2) + rec(3))):
                folder.mkdir()
                (folder / "415608C3.xsh").write_bytes(XSH + body)
                (folder / "415608C3.metal.xpso").write_bytes(XPSO + body)
            xsh, xpso = prebuild.merge_sets([owner, app], d / "out")
            self.assertEqual(xsh.read_bytes(), XSH + rec(1) + rec(2) + rec(3))
            self.assertEqual(xpso.read_bytes(), XPSO + rec(1) + rec(2) + rec(3))
            again = prebuild.merge_sets([d / "out", app], d / "again")
            self.assertEqual(again[0].read_bytes(), xsh.read_bytes())
            self.assertTrue(prebuild.contains(again, prebuild._set_files(app)))
            self.assertFalse(prebuild.contains(prebuild._set_files(app), again))

    def test_records_split_shader_entries_by_their_length(self):
        xsh = XSH + (7).to_bytes(8, "little") + (2).to_bytes(4, "little") + b"u" * 8 + (9).to_bytes(8, "little") + bytes(4)
        self.assertEqual(len(prebuild.records(xsh, ".xsh")), 2)
        with self.assertRaises(ValueError):   # torn tail: never one chunk that swallows what is appended after it
            prebuild.records(xsh[:-1], ".xsh")
        self.assertEqual(prebuild.records(xsh[:-1], ".xsh", partial_ok=True), [xsh[8:28]])
        with self.assertRaises(ValueError):
            prebuild.records(b"XESH\0\0\0\1" + xsh[8:], ".xsh")   # unknown format version

    def test_truncated_first_set_keeps_appended_records_whole(self):
        # review 12-08d finding 8: the union appended whole records behind a cut-short one; the engine read the start
        # of the first appended record as the rest of the cut one, failed its hash and stopped before the others
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            owner, app = d / "owner", d / "app"
            for folder, body in ((owner, rec(1) + rec(2)[:50]), (app, rec(3) + rec(4))):
                folder.mkdir()
                (folder / "415608C3.xsh").write_bytes(XSH + body)
                (folder / "415608C3.metal.xpso").write_bytes(XPSO + body)
            self.assertIn("cut short", prebuild.check_set(prebuild._set_files(owner)))
            self.assertEqual(prebuild.check_set(prebuild._set_files(app)), "")
            xsh, xpso = prebuild.merge_sets([owner, app], d / "out")
            self.assertEqual(xsh.read_bytes(), XSH + rec(1) + rec(3) + rec(4))
            self.assertEqual(xpso.read_bytes(), XPSO + rec(1) + rec(3) + rec(4))
            self.assertTrue(prebuild.contains((xsh, xpso), prebuild._set_files(app)))


if __name__ == "__main__":
    unittest.main()
