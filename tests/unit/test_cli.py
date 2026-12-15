# SPDX-License-Identifier: 0BSD
"""CLI, doctor, pins and compat list."""

import contextlib
import io
import os
import tempfile
import tomllib
import unittest
from pathlib import Path

from metal360 import cli, compat, doctor, pins
from metal360.errors import Exit, Metal360Error

ROOT = Path(__file__).resolve().parents[2]


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = cli.main(list(argv))
    return code, out.getvalue(), err.getvalue()


class FakeHost(doctor.Host):
    def __init__(self, **over):
        super().__init__(system=lambda: "Darwin", machine=lambda: "arm64", mac_ver=lambda: "26.1",
                         which=lambda name: f"/opt/homebrew/bin/{name}", python=(3, 12))
        self.responses = {
            ("xcode-select", "-p"): (0, "/Applications/Xcode.app/Contents/Developer"),
            ("xcrun", "-f", "metal"): (0, "/x/metal"),
            ("xcodebuild", "-license", "check"): (0, ""),
            ("cmake", "--version"): (0, "cmake version 3.31.2"),
        }
        self.gb = 500.0
        for k, v in over.items():
            setattr(self, k, v)

    def run(self, argv):
        return self.responses.get(tuple(argv), (1, "unknown"))

    def free_gb(self, path):
        return self.gb


class DoctorTests(unittest.TestCase):
    def names_failed(self, h, **kw):
        return [c.name for c in doctor.run_checks(h, Path("/tmp"), **kw) if c.required and not c.ok]

    def test_all_ok(self):
        self.assertEqual(self.names_failed(FakeHost()), [])

    def test_not_mac(self):
        self.assertIn("macOS", self.names_failed(FakeHost(system=lambda: "Linux")))

    def test_old_macos(self):
        self.assertIn("macOS", self.names_failed(FakeHost(mac_ver=lambda: "13.6")))
        self.assertIn("macOS", self.names_failed(FakeHost(mac_ver=lambda: "14.6")))

    def test_intel(self):
        self.assertIn("Apple silicon", self.names_failed(FakeHost(machine=lambda: "x86_64")))

    def test_command_line_tools_only(self):
        h = FakeHost()
        h.responses[("xcode-select", "-p")] = (0, "/Library/Developer/CommandLineTools")
        checks = doctor.run_checks(h, Path("/tmp"))
        xcode = next(c for c in checks if c.name == "Xcode")
        self.assertFalse(xcode.ok)
        self.assertIn("xcode-select -s", xcode.fix)

    def test_old_cmake(self):
        h = FakeHost()
        h.responses[("cmake", "--version")] = (0, "cmake version 3.20.0")
        self.assertIn("CMake", self.names_failed(h))

    def test_missing_ninja(self):
        h = FakeHost(which=lambda n: None if n == "ninja" else f"/bin/{n}")
        checks = doctor.run_checks(h, Path("/tmp"))
        ninja = next(c for c in checks if c.name == "Ninja")
        self.assertEqual(ninja.fix, "Ninja is required: brew install ninja")

    def test_low_disk(self):
        h = FakeHost()
        h.gb = 5
        self.assertIn("Disk space", self.names_failed(h))

    def test_dxc_only_when_asked(self):
        h = FakeHost(which=lambda n: None if n == "dxc" else f"/bin/{n}")
        old = os.environ.pop("VULKAN_SDK", None)
        try:
            self.assertEqual(self.names_failed(h), [])
            self.assertIn("dxc", self.names_failed(h, extras=("dxc",)))
        finally:
            if old is not None:
                os.environ["VULKAN_SDK"] = old

    def test_every_failure_has_a_fix(self):
        h = FakeHost(system=lambda: "Darwin", machine=lambda: "x86_64", mac_ver=lambda: "12.0",
                     which=lambda n: None, python=(3, 9))
        h.gb = 1
        h.responses = {}
        for c in doctor.run_checks(h, Path("/tmp"), extras=("dxc",)):
            if not c.ok:
                self.assertTrue(c.fix.strip(), c)
                self.assertNotIn("\n", c.fix, c)


class PinTests(unittest.TestCase):
    def test_repo_pins_valid_and_noticed(self):
        p = pins.load(ROOT / "deps/pins.toml")
        self.assertIn("rexglue-sdk", p)
        self.assertEqual(pins.missing_notices(p, (ROOT / "NOTICE").read_text()), [])

    def test_short_sha_refused(self):
        bad = 'schema = 1\n[rexglue-sdk]\nrepo="https://x"\ncommit="c94f5ebd"\nstatus="ready"\nlicence="x"\nnotice="x"\n'
        with self.assertRaises(Metal360Error) as e:
            pins.parse(bad)
        self.assertEqual(e.exception.code, Exit.DEPENDENCY)

    def test_missing_notice_detected(self):
        p = pins.load(ROOT / "deps/pins.toml")
        self.assertEqual(pins.missing_notices(p, "== something else =="), ["rexglue-sdk"])


class CompatTests(unittest.TestCase):
    def test_repo_list_valid(self):
        entries = compat.load(ROOT / "compat/compat.toml")
        self.assertGreaterEqual(len(entries), 4)

    def test_generated_doc_current(self):
        entries = compat.load(ROOT / "compat/compat.toml")
        self.assertEqual((ROOT / "docs/compat.md").read_text(), compat.render_markdown(entries),
                         "docs/compat.md is stale: python3 -m metal360 compat --markdown > docs/compat.md")

    def test_evidence_required(self):
        bad = 'schema = 1\n[[title]]\ntitle_id = "ABCD1234"\nname = "X"\nlevel = "menu"\ntested = "2026-11-15"\n'
        with self.assertRaises(Metal360Error) as e:
            compat.parse(bad)
        self.assertIn("boot", e.exception.message)

    def test_playable_with_dlc_needs_dlc_evidence(self):
        text = ('schema = 1\n[[title]]\ntitle_id = "ABCD1234"\nname = "X"\nlevel = "playable"\n'
                'tested = "2026-11-15"\nhas_dlc = true\n[title.evidence]\nboot = "a"\ngameplay = "b"\nreplay = "c"\n')
        with self.assertRaises(Metal360Error) as e:
            compat.parse(text)
        self.assertIn("dlc", e.exception.message)

    def test_levels_match_schema(self):
        import json
        schema = json.loads((ROOT / "schema/compat.schema.json").read_text())
        self.assertEqual(tuple(schema["properties"]["title"]["items"]["properties"]["level"]["enum"]), compat.LEVELS)


class CliTests(unittest.TestCase):
    def test_usage_error_exit_2(self):
        code, _, err = run("build")
        self.assertEqual(code, Exit.USAGE)
        self.assertTrue(err.startswith("metal360: "))

    def test_missing_input_refused(self):
        code, _, err = run("build", "/nonexistent/game.iso")
        self.assertEqual(code, Exit.INPUT_REFUSED)
        self.assertIn("does not exist", err)

    def test_generic_and_package_conflict(self):
        with tempfile.TemporaryDirectory() as d:
            code, _, _ = run("build", d, "--generic", "--package", "x")
        self.assertEqual(code, Exit.USAGE)

    def test_version(self):
        code, out, _ = run("version")
        self.assertEqual(code, 0)
        self.assertIn("rexglue-sdk", out)

    def test_compat_markdown(self):
        code, out, _ = run("compat", "--markdown")
        self.assertEqual(code, 0)
        self.assertIn("| Title | Title ID |", out)

    def test_packages_command_is_gone(self):
        code, _, _ = run("packages", "list")
        self.assertEqual(code, Exit.USAGE)

    def test_deps_status(self):
        with tempfile.TemporaryDirectory() as d:
            os.environ["METAL360_CACHE"] = d
            try:
                code, out, _ = run("deps", "status")
            finally:
                del os.environ["METAL360_CACHE"]
        self.assertEqual(code, 0)
        self.assertIn("not fetched", out)

    def test_exit_codes_are_distinct(self):
        values = [e.value for e in Exit]
        self.assertEqual(len(values), len(set(values)))
        self.assertEqual(Exit.ANALYSIS, 9)


if __name__ == "__main__":
    unittest.main()


class GateCommandTests(unittest.TestCase):
    def argv(self, *args):
        from unittest.mock import patch
        with patch("subprocess.run") as run:
            run.return_value.returncode = 0
            self.assertEqual(cli.main(["gate", *args]), 0)
        cmd = run.call_args.args[0]
        self.assertTrue(cmd[2].endswith("harness/gates/gate.py"))
        return cmd[3:]

    def test_default_is_check_through_gate_py(self):
        self.assertEqual(self.argv("nfsmw", "--app", "A.app"), ["check", "nfsmw", "--app", "A.app"])

    def test_named_gate_and_replay(self):
        self.assertEqual(self.argv("nfsmw", "drive", "--ff", "2"), ["drive", "nfsmw", "--ff", "2"])
        self.assertEqual(self.argv("replay", "/w"), ["replay", "/w"])
