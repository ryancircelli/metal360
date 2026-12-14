# SPDX-License-Identifier: 0BSD
"""CLI, doctor, pins, packages and compat list."""

import contextlib
import io
import os
import tempfile
import tomllib
import unittest
from pathlib import Path

from metal360 import PACKAGE_API, cli, compat, doctor, packages, pins
from metal360.errors import Exit, Metal360Error

ROOT = Path(__file__).resolve().parents[2]
SHA = "a" * 64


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


def manifest(**over):
    m = {
        "schema": 1,
        "package": {"id": "demo", "name": "Demo", "version": "1.0.0", "core_api": ">=2,<3", "licence": "0BSD"},
        "title": {"title_ids": ["ABCD1234"], "accepted_executables": [{"sha256": SHA, "label": "disc"}]},
    }
    for k, v in over.items():
        m[k] = v
    return m


class PackageTests(unittest.TestCase):
    def test_minimal_ok(self):
        m = packages.validate_manifest(manifest())
        self.assertEqual(m.title_ids, ["ABCD1234"])
        self.assertEqual(m.accepted_sha256, {SHA: "disc"})

    def test_bad_title_id(self):
        bad = manifest(title={"title_ids": ["abcd1234"], "accepted_executables": [{"sha256": SHA}]})
        with self.assertRaises(Metal360Error):
            packages.validate_manifest(bad)

    def test_needs_executable_hash(self):
        with self.assertRaises(Metal360Error):
            packages.validate_manifest(manifest(title={"title_ids": ["ABCD1234"]}))

    def test_per_game_tuning_refused(self):
        for extra in ({"codegen": {"passes": ["direct_calls"]}},
                      {"runtime": {"cvars": {"lto": True}}},
                      {"codegen": {"overrides": "o.toml", "barrier_set": []}}):
            with self.subTest(extra=extra), self.assertRaises(Metal360Error) as e:
                packages.validate_manifest(manifest(**extra))
            self.assertIn("not allowed", e.exception.message) if "passes" in str(extra) else None

    def test_overrides_allowed(self):
        self.assertEqual(packages.validate_manifest(manifest(codegen={"overrides": "overrides.toml"})).overrides,
                         "overrides.toml")

    def test_native_needs_debt_and_api(self):
        with self.assertRaises(Metal360Error):
            packages.validate_manifest(manifest(native={"game_api": 1}))
        m = packages.validate_manifest(manifest(native={"game_api": 1, "debt": ["audio race: core fix"]}))
        packages.check_compatible(m, 1)
        with self.assertRaises(Metal360Error):
            packages.check_compatible(m, 2)

    def test_core_api_range(self):
        self.assertTrue(packages.api_in_range(">=1,<2", 1))
        self.assertFalse(packages.api_in_range(">=2", 1))
        m = packages.validate_manifest(manifest(package={**manifest()["package"], "core_api": f">{PACKAGE_API}"}))
        with self.assertRaises(Metal360Error):
            packages.check_compatible(m, 1)

    def test_unknown_section(self):
        with self.assertRaises(Metal360Error):
            packages.validate_manifest(manifest(extras={}))

    def test_guest_variables(self):
        ok = {"variables": [{"name": "fov", "type": "f32", "pointer": 0x82000000, "address": 0x18,
                             "module_hash": "0123456789ABCDEF"}]}
        packages.validate_manifest(manifest(guest=ok))
        for bad in ({"variables": [{"name": "Fov", "type": "f32", "address": 1}]},
                    {"variables": [{"name": "fov", "type": "f64", "address": 1}]},
                    {"variables": [{"name": "fov", "type": "f32"}]},
                    {"variables": [{"name": "fov", "type": "f32", "address": 2**32}]},
                    {"other": []}):
            with self.assertRaises(Metal360Error):
                packages.validate_manifest(manifest(guest=bad))

    def test_repo_index(self):
        entries = packages.load_index(ROOT / "packages/index.toml")
        self.assertEqual(packages.match_title(entries, "454107d9").id, "nfsmw")
        self.assertIsNone(packages.match_title(entries, "00000000"))

    def test_schema_matches_validator_sections(self):
        import json
        schema = json.loads((ROOT / "schema/game-package.schema.json").read_text())
        self.assertEqual(set(schema["properties"]) - {"schema"}, packages.MANIFEST_SECTIONS)
        self.assertEqual(set(schema["properties"]["codegen"]["properties"]), {"overrides", "modules", "launch_modules"})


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
        self.assertIn("package API 2", out)

    def test_compat_markdown(self):
        code, out, _ = run("compat", "--markdown")
        self.assertEqual(code, 0)
        self.assertIn("| Title | Title ID |", out)

    def test_packages_list(self):
        code, out, _ = run("packages", "list")
        self.assertEqual(code, 0)
        self.assertIn("nfsmw", out)

    def test_unknown_package(self):
        code, _, err = run("packages", "info", "nope")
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
