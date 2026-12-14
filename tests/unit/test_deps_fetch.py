# SPDX-License-Identifier: 0BSD
"""deps fetch against a local fake git remote, and the code generator build stage with a fake cmake."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

from metal360 import doctor, pins
from metal360.errors import Exit, Metal360Error
from metal360.pipeline import hostbuild, stages


def git(cwd, *a):
    return subprocess.run(["git", *a], cwd=cwd, check=True, capture_output=True, text=True,
                          env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                                "GIT_COMMITTER_EMAIL": "t@t"}).stdout.strip()


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        t = Path(self.tmp.name)
        self.remote, self.cache = t / "remote", t / "cache"
        self.remote.mkdir()
        git(self.remote, "init", "-q")
        git(self.remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        (self.remote / "a.txt").write_text("one")
        git(self.remote, "add", "."); git(self.remote, "commit", "-qm", "one")
        self.commit = git(self.remote, "rev-parse", "HEAD")
        (self.remote / "a.txt").write_text("two")
        git(self.remote, "commit", "-qam", "two")
        self.pin = pins.Pin("rexglue-sdk", str(self.remote), self.commit, "ready", "BSD-3-Clause", "rexglue-sdk")


class FetchTests(Fixture):
    def test_fetches_exact_commit_then_reuses_offline(self):
        self.assertEqual(pins.fetch(self.pin, self.cache), "fetched")
        d = self.pin.cache_dir(self.cache)
        self.assertEqual((d / "a.txt").read_text(), "one")   # the pin, not the remote's newer head
        self.assertTrue(self.pin.is_fetched(self.cache))
        self.pin = pins.Pin(**{**self.pin.__dict__, "repo": str(self.remote / "gone")})
        self.assertEqual(pins.fetch(self.pin, self.cache), "cached")  # remote unreachable, cache reused

    def test_reverify_refetches_wrong_checkout(self):
        pins.fetch(self.pin, self.cache)
        d = self.pin.cache_dir(self.cache)
        git(d, "commit", "-q", "--allow-empty", "-m", "drift")
        self.assertEqual(pins.fetch(self.pin, self.cache, reverify=True), "fetched")
        self.assertEqual(pins._head(d, "git"), self.commit)

    def test_unreachable_repo_is_a_clear_exit_5(self):
        bad = pins.Pin(**{**self.pin.__dict__, "repo": str(self.remote / "gone")})
        with self.assertRaises(Metal360Error) as c:
            pins.fetch(bad, self.cache)
        self.assertEqual(c.exception.code, Exit.DEPENDENCY)
        self.assertIn("could not be fetched", c.exception.message)
        self.assertIn("git ls-remote", c.exception.message)
        self.assertFalse(list((self.cache / "deps" / "rexglue-sdk").glob("*")))  # no half-fetched leftovers

    def test_unknown_commit_fails(self):
        bad = pins.Pin(**{**self.pin.__dict__, "commit": "f" * 40})
        with self.assertRaises(Metal360Error):
            pins.fetch(bad, self.cache)

    def test_refuses_credentials_in_url(self):
        bad = pins.Pin(**{**self.pin.__dict__, "repo": "https://user:tok@example.com/x.git"})
        with self.assertRaises(Metal360Error) as c:
            pins.fetch(bad, self.cache)
        self.assertNotIn("tok", c.exception.message)

    def test_unstamped_dir_is_not_overwritten(self):
        self.pin.cache_dir(self.cache).mkdir(parents=True)
        with self.assertRaises(Metal360Error):
            pins.fetch(self.pin, self.cache)


class HostBuildTests(Fixture):
    def fake_run(self, calls, fail=False):
        def run(cmd, **kw):
            calls.append(cmd)
            if "--build" in cmd and not fail:
                b = Path(cmd[cmd.index("--build") + 1]) / "src" / "rexglue"
                b.mkdir(parents=True, exist_ok=True)
                (b / "rexglue").write_text("#!/bin/sh\n"); (b / "rexglue").chmod(0o755)
            return SimpleNamespace(returncode=1 if fail and "--build" in cmd else 0)
        return run

    def test_builds_once_through_cmake_and_caches_by_pin(self):
        calls = []
        with mock.patch.dict(os.environ, {}, clear=False), mock.patch.object(hostbuild, "buildq_path", lambda: None):
            exe = hostbuild.build(self.cache, self.commit, self.cache, run=self.fake_run(calls))
        self.assertEqual(exe, hostbuild.out_dir(self.cache, self.commit) / "bin" / "rexglue")
        self.assertEqual(hostbuild.built_path(self.cache, self.commit), exe)
        self.assertIsNone(hostbuild.built_path(self.cache, "0" * 40))   # a different pin does not match
        self.assertEqual(calls[1][:2], ["cmake", "--build"])

    def test_goes_through_buildq_when_present(self):
        calls = []
        with mock.patch.object(hostbuild, "buildq_path", lambda: "/q/buildq"):
            hostbuild.build(self.cache, self.commit, self.cache, run=self.fake_run(calls))
        self.assertEqual(calls[1][:4], ["/q/buildq", "-t", "1", "--"])

    def test_build_failure_is_exit_5_and_not_cached(self):
        with mock.patch.object(hostbuild, "buildq_path", lambda: None), self.assertRaises(Metal360Error) as c:
            hostbuild.build(self.cache, self.commit, self.cache, run=self.fake_run([], fail=True))
        self.assertEqual(c.exception.code, Exit.DEPENDENCY)
        self.assertIsNone(hostbuild.built_path(self.cache, self.commit))

    def test_ensure_tools_fetches_then_builds_and_second_call_does_neither(self):
        root = Path(self.tmp.name) / "root"
        (root / "deps").mkdir(parents=True)
        (root / "deps" / "pins.toml").write_text(
            f'schema = 1\n[rexglue-sdk]\nrepo = "https://example.invalid/x.git"\ncommit = "{self.commit}"\n'
            'status = "ready"\nlicence = "BSD-3-Clause"\nnotice = "rexglue-sdk"\n')
        pin = pins.load(root / "deps" / "pins.toml")["rexglue-sdk"]
        sdk = pin.cache_dir(self.cache)
        sdk.mkdir(parents=True); (sdk / pins.STAMP).write_text("x")   # already fetched: no network needed
        args = SimpleNamespace(sdk_dir=None, jobs=None)
        calls = []
        with mock.patch.dict(os.environ, {"METAL360_REXGLUE": "", "METAL360_SDK_DIR": ""}), \
                mock.patch.object(hostbuild, "buildq_path", lambda: None), \
                mock.patch("subprocess.run", self.fake_run(calls)):
            got = stages.ensure_tools(args, root, self.cache, Path(self.tmp.name) / "work")
            n = len(calls)
            again = stages.ensure_tools(args, root, self.cache, Path(self.tmp.name) / "work")
        self.assertEqual(got, again)
        self.assertEqual(got[0], sdk)
        self.assertEqual(len(calls), n)   # second call reused the cached build
        checks = {c.name: c for c in doctor.dep_checks(root, self.cache)}
        self.assertTrue(checks["rexglue-sdk"].ok and checks["code generator"].ok)

    def test_explicit_sdk_dir_without_generator_is_an_error_not_a_build(self):
        root = Path(self.tmp.name) / "root"
        (root / "deps").mkdir(parents=True)
        (root / "deps" / "pins.toml").write_text(
            f'schema = 1\n[rexglue-sdk]\nrepo = "https://example.invalid/x.git"\ncommit = "{self.commit}"\n'
            'status = "ready"\nlicence = "BSD-3-Clause"\nnotice = "rexglue-sdk"\n')
        args = SimpleNamespace(sdk_dir=Path(self.tmp.name), jobs=None)
        with mock.patch.dict(os.environ, {"METAL360_REXGLUE": ""}), self.assertRaises(Metal360Error) as c:
            stages.ensure_tools(args, root, self.cache, Path(self.tmp.name) / "work")
        self.assertEqual(c.exception.code, Exit.DEPENDENCY)


if __name__ == "__main__":
    unittest.main()


class ExternalPackageTests(Fixture):
    def test_external_package_folder_is_the_pinned_subdir(self):
        from metal360 import packages
        (self.remote / "games/x").mkdir(parents=True)
        (self.remote / "games/x/metal360-package.toml").write_text("pinned")
        git(self.remote, "add", "."); git(self.remote, "commit", "-qm", "pkg")
        commit = git(self.remote, "rev-parse", "HEAD")
        (self.remote / "games/x/metal360-package.toml").write_text("newer")
        git(self.remote, "commit", "-qam", "newer")
        e = packages.IndexEntry("x", ["41560855"], "planned", repo=str(self.remote), commit=commit, subdir="games/x")
        d = packages.fetch_external(e, self.cache)
        self.assertEqual((d / "metal360-package.toml").read_text(), "pinned")
        self.assertEqual(d.parent.parent.name, commit)
