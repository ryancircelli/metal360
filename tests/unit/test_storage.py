# SPDX-License-Identifier: 0BSD
import contextlib
import io
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from metal360 import cli, layout
from metal360.pipeline import storage


def _fill(p: Path, n: int = 1000) -> None:
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(b"x" * n)


class CloneTests(unittest.TestCase):
    def test_clone_or_copy_file_and_tree(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            _fill(t / "src" / "a" / "f.bin", 4096)
            _fill(t / "one.bin", 10)
            layout.clone_or_copy(t / "src", t / "dst")
            layout.clone_or_copy(t / "one.bin", t / "d2" / "one.bin")
            self.assertEqual((t / "dst" / "a" / "f.bin").read_bytes(), b"x" * 4096)
            self.assertEqual((t / "d2" / "one.bin").read_bytes(), b"x" * 10)

    def test_falls_back_to_copy_when_clone_fails(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            _fill(t / "src" / "f.bin", 100)
            with mock.patch.object(layout, "_clonefile", lambda *a: -1):
                self.assertFalse(layout.clone_or_copy(t / "src", t / "dst"))
            self.assertEqual((t / "dst" / "f.bin").read_bytes(), b"x" * 100)

    def test_falls_back_when_clonefile_unavailable(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            _fill(t / "f", 5)
            with mock.patch.object(layout, "_clonefile", None):
                self.assertFalse(layout.clone(t / "f", t / "g"))
                self.assertFalse(layout.clone_or_copy(t / "f", t / "h"))
            self.assertTrue((t / "h").is_file())


class ScrubTests(unittest.TestCase):
    def _work(self, t: Path) -> Path:
        w = t / "work"
        for rel in ("build/o.o", "build-ios/o.o", "codegen/out/default/a.cpp", "mod-x/build/m.o", "mod-x/codegen/out/b.h"):
            _fill(w / rel, 100)
        for rel in ("logs/build.log", "codegen/game_manifest.toml", "data/game/default.xex", "analysis/summary.json",
                    "identity.json", "metal360-build.json"):
            _fill(w / rel, 10)
        return w

    def test_scrub_removes_only_intermediates(self):
        with tempfile.TemporaryDirectory() as t:
            w = self._work(Path(t))
            self.assertEqual(storage.scrub_intermediates(w), 500)
            for rel in ("build", "build-ios", "codegen/out", "mod-x/build", "mod-x/codegen/out"):
                self.assertFalse((w / rel).exists(), rel)
            for rel in ("logs/build.log", "codegen/game_manifest.toml", "data/game/default.xex", "analysis/summary.json"):
                self.assertTrue((w / rel).is_file(), rel)

    def test_scrub_empty_work(self):
        with tempfile.TemporaryDirectory() as t:
            self.assertEqual(storage.scrub_intermediates(Path(t)), 0)


class BuildCleanupTests(unittest.TestCase):
    """build.run scrubs after success, not with --keep-work, not after a failed stage."""

    def _run(self, work: Path, keep: bool, fail: bool):
        from metal360 import build
        args = mock.Mock(keep_work=keep, work=work, dry_run=False, generic=False, package=None, jobs=None,
                         input=work, dlc=[], title_update=[], strict=False, disc=[], preserve_update_from=None, identity=None)
        ident = mock.Mock(title_id="ABCD1234", **{"to_json.return_value": {}})
        from metal360.pipeline import stages
        with contextlib.ExitStack() as s:
            for name in ("check_build_options",):
                s.enter_context(mock.patch.object(build.ios_build, name))
            s.enter_context(mock.patch.object(build.identify, "annotate", return_value=ident))
            s.enter_context(mock.patch.object(build.identify, "read_identity"))
            s.enter_context(mock.patch.object(build.identify, "format_identity", return_value=""))
            s.enter_context(mock.patch.object(build.discs, "plan", return_value=mock.Mock(games=[], content=[])))
            s.enter_context(mock.patch.object(build, "choose_package", return_value={"id": "generic"}))
            s.enter_context(mock.patch.object(build.layout, "select_packages",
                                              return_value=mock.Mock(notes=[], dlc=[], title_update=None)))
            s.enter_context(mock.patch.object(build.doctor, "run_checks", return_value=[]))
            s.enter_context(mock.patch.object(build.layout, "lay_out", return_value={"cloned": True}))
            s.enter_context(mock.patch.object(stages, "ensure_tools"))
            s.enter_context(mock.patch.object(stages, "run", side_effect=RuntimeError("boom") if fail else None,
                                              return_value=work / "x.app"))
            s.enter_context(contextlib.redirect_stdout(io.StringIO()))
            return build.run(args, Path("."))

    def test_scrub_after_success_only(self):
        for keep, fail, expect_build in ((False, False, False), (True, False, True), (False, True, True)):
            with self.subTest(keep=keep, fail=fail), tempfile.TemporaryDirectory() as t:
                w = Path(t) / "w"
                _fill(w / "build" / "o.o")
                _fill(w / "logs" / "build.log")
                try:
                    self._run(w, keep, fail)
                except RuntimeError:
                    self.assertTrue(fail)
                self.assertEqual((w / "build").exists(), expect_build)
                self.assertTrue((w / "logs" / "build.log").exists())


class CleanTests(unittest.TestCase):
    def test_dry_run_reports_and_keeps(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            _fill(t / "cache" / "work" / "g" / "a", 300)
            _fill(t / "cache" / "sdk" / "b", 200)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                n = storage.clean(t / "cache" / "work", t / "cache", True, True, True)
            self.assertEqual(n, 500)
            self.assertIn("Reclaimable: 500 bytes", out.getvalue())
            self.assertTrue((t / "cache" / "work" / "g" / "a").exists())
            self.assertTrue((t / "cache" / "sdk" / "b").exists())

    def test_clean_work_only_deletes(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            _fill(t / "cache" / "work" / "g" / "a", 300)
            _fill(t / "cache" / "sdk" / "b", 200)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(storage.clean(t / "cache" / "work", t / "cache", True, False, False), 300)
            self.assertFalse((t / "cache" / "work").exists())
            self.assertTrue((t / "cache" / "sdk" / "b").exists())

    def test_cli_requires_a_target(self):
        from metal360.errors import Metal360Error
        with self.assertRaises(Metal360Error):
            cli.cmd_clean(mock.Mock(work=False, cache=False, dry_run=True))


if __name__ == "__main__":
    unittest.main()
