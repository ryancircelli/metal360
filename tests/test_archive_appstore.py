# SPDX-License-Identifier: 0BSD
"""Offline tests for tools/ios/archive_appstore.py (no Xcode account, keychain identity or device needed)."""

from __future__ import annotations

import importlib.util
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from tests.unit.test_pack_ios_game_ipa import BUILD_DIR, FakeTools, macho

REPO = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("archive_appstore", REPO / "tools/ios/archive_appstore.py")
aa = importlib.util.module_from_spec(_spec)
sys.modules["archive_appstore"] = aa
_spec.loader.exec_module(aa)

IDENTITIES = '''  1) 0123456789ABCDEF0123456789ABCDEF01234567 "Apple Development: Ryan C (K7X2Q9ABCD)"
  2) 89ABCDEF0123456789ABCDEF0123456789ABCDEF "Apple Distribution: Ryan C (TEAM123456)"
     2 valid identities found
'''


class Recorder:
    """Stands in for archive_appstore.run: records commands, answers from `replies` keyed by the first argument."""

    def __init__(self, replies: dict[str, str] | None = None):
        self.calls: list[list[str]] = []
        self.replies = replies or {}

    def __call__(self, cmd, *, check=True, input=None, log=None):
        cmd = [str(c) for c in cmd]
        self.calls.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout=self.replies.get(cmd[0], ""), stderr="")


class ExportOptionsTests(unittest.TestCase):
    def test_both_methods_carry_team_automatic_signing_and_no_version_management(self):
        for method in aa.METHODS:
            opts = plistlib.loads(aa.export_options(method, "TEAM123456"))
            self.assertEqual(opts["method"], method)
            self.assertEqual(opts["teamID"], "TEAM123456")
            self.assertEqual(opts["signingStyle"], "automatic")
            self.assertIs(opts["manageAppVersionAndBuildNumber"], False)

    def test_archive_command_signed_and_unsigned(self):
        kw = dict(archive=Path("/o/a.xcarchive"), derived=Path("/o/dd"), bundle_id="io.example.app")
        signed = aa.archive_command(team_id="TEAM123456", **kw)
        unsigned = aa.archive_command(team_id=None, **kw)
        for cmd in (signed, unsigned):
            self.assertIn("archive", cmd)
            self.assertIn("generic/platform=iOS", cmd)
            self.assertNotIn("CODE_SIGN_ENTITLEMENTS=Metal360Launcher.entitlements", cmd)
            self.assertIn("PRODUCT_BUNDLE_IDENTIFIER=io.example.app", cmd)
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) METAL360_APP_STORE", cmd)
        self.assertIn("DEVELOPMENT_TEAM=TEAM123456", signed)
        self.assertIn("-allowProvisioningUpdates", signed)
        self.assertIn("CODE_SIGNING_ALLOWED=YES", signed)
        self.assertIn("CODE_SIGNING_ALLOWED=NO", unsigned)
        self.assertNotIn("-allowProvisioningUpdates", unsigned)


class TeamDetectionTests(unittest.TestCase):
    def test_parse_identities(self):
        self.assertEqual([n for _, n in aa.parse_identities(IDENTITIES)],
                         ["Apple Development: Ryan C (K7X2Q9ABCD)", "Apple Distribution: Ryan C (TEAM123456)"])

    def test_team_id_is_the_certificate_ou_not_the_name_suffix(self):
        subject = "subject=UID=K7X2Q9ABCD,CN=Apple Development: Ryan C (K7X2Q9ABCD),OU=TEAM123456,O=Ryan C,C=US"
        self.assertEqual(aa.team_from_subject(subject), "TEAM123456")
        self.assertIsNone(aa.team_from_subject("subject=CN=nothing"))

    def test_xcode_accounts_skip_free_teams(self):
        prefs = {"IDEProvisioningTeams": {"a@example.com": [{"teamID": "PAIDTEAM12"},
                                                             {"teamID": "FREETEAM12", "isFreeProvisioningTeam": True}]}}
        self.assertEqual(aa.teams_from_xcode_prefs(prefs), {"PAIDTEAM12"})

    def detect(self, keychain_subject: str, xcode_prefs: dict | None):
        replies = {"security": IDENTITIES, "openssl": keychain_subject,
                   "defaults": plistlib.dumps(xcode_prefs).decode() if xcode_prefs is not None else ""}
        with mock.patch.object(aa, "run", Recorder(replies)):
            return aa.detect_team()

    def test_detect_team_from_keychain_and_xcode_agree(self):
        prefs = {"IDEProvisioningTeams": {"a": [{"teamID": "TEAM123456"}]}}
        self.assertEqual(self.detect("subject=OU=TEAM123456,O=x", prefs), "TEAM123456")

    def test_detect_team_none_and_ambiguous_are_errors(self):
        with self.assertRaisesRegex(aa.ArchiveError, "no Apple Developer team"):
            self.detect("subject=CN=x", None)
        prefs = {"IDEProvisioningTeams": {"a": [{"teamID": "OTHERTEAM1"}]}}
        with self.assertRaisesRegex(aa.ArchiveError, "several teams.*OTHERTEAM1.*TEAM123456"):
            self.detect("subject=OU=TEAM123456,O=x", prefs)


class SigningTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.app = Path(self._tmp.name) / "Metal360Launcher.app"
        for stem in ("rexbase", "rexkernel", "SDL3.0"):
            (self.app / "Frameworks" / f"{stem}.framework").mkdir(parents=True)
            (self.app / "Frameworks" / f"{stem}.framework" / stem).write_text("x")
        (self.app / "PlugIns" / "Share.appex" / "Frameworks" / "Inner.framework").mkdir(parents=True)

    def tearDown(self):
        self._tmp.cleanup()

    def test_signing_order_is_inside_out_with_the_app_last(self):
        order = [p.relative_to(self.app).as_posix() if p != self.app else "<app>" for p in aa.signing_order(self.app)]
        self.assertEqual(order[-1], "<app>")
        self.assertLess(order.index("PlugIns/Share.appex/Frameworks/Inner.framework"), order.index("PlugIns/Share.appex"))
        self.assertEqual(set(order[:-1]) - {"PlugIns/Share.appex", "PlugIns/Share.appex/Frameworks/Inner.framework"},
                         {f"Frameworks/{s}.framework" for s in ("rexbase", "rexkernel", "SDL3.0")})

    def test_resign_signs_frameworks_without_entitlements_and_the_app_last_with_them(self):
        rec = Recorder()
        ents = plistlib.dumps({"com.apple.developer.kernel.increased-memory-limit": True})
        with mock.patch.object(aa, "run", rec):
            signed = aa.resign(self.app, "ABCDEF", ents)
        self.assertEqual(signed[-1], self.app)
        cmds = rec.calls
        self.assertEqual(len(cmds), len(signed))
        for cmd in cmds[:-1]:
            self.assertNotIn("--entitlements", cmd)
            self.assertEqual(cmd[:2], ["codesign", "--force"])
            self.assertIn("ABCDEF", cmd)
        self.assertIn("--entitlements", cmds[-1])
        self.assertEqual(cmds[-1][-1], str(self.app))

    def test_archive_signature_refuses_missing_kernel_entitlements(self):
        detail = "Authority=Apple Development: Ryan C (K7X2Q9ABCD)"
        replies = {"codesign": detail, "security": IDENTITIES}
        rec = Recorder(replies)
        with mock.patch.object(aa, "run", rec), self.assertRaisesRegex(aa.ArchiveError, "lacks .*extended-virtual-addressing"):
            aa.archive_signature(self.app)


class EmbedTests(unittest.TestCase):
    class Tools(FakeTools):
        def exports(self, path):
            return set(self._load(path).get("exports", []))

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.app = root / "Metal360Launcher.app"
        self.app.mkdir()
        (self.app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "Metal360Launcher",
                                                              "CFBundleShortVersionString": "0.5.0", "CFBundleVersion": "7"}))
        macho(self.app / "Metal360Launcher", deps=["/usr/lib/libSystem.B.dylib", "@rpath/librexbase.dylib"],
              rpaths=["@executable_path/Frameworks"])
        catalog = self.app / "Core.bundle" / "content-catalog.json"
        catalog.parent.mkdir()
        catalog.write_text("{}")
        eng = self.engine = root / "engine"
        macho(eng / "librexbase.dylib", id=f"{BUILD_DIR}/librexbase.dylib", deps=["/usr/lib/libc++.1.dylib"],
              rpaths=[BUILD_DIR], exports=["_rex_ios_set_backgrounded"])
        macho(eng / "librexppc-vm.dylib", id="@rpath/librexppc-vm.dylib", deps=["@rpath/librexbase.dylib"],
              exports=["_rex_ios_run_title_vm"])
        macho(eng / "librexapu-coreaudio.dylib", id="@rpath/librexapu-coreaudio.dylib", deps=["@rpath/librexbase.dylib"])
        macho(eng / "librexgpu-xenos-metal.dylib", id="@rpath/librexgpu-xenos-metal.dylib",
              deps=["@rpath/librexbase.dylib", "@rpath/libSDL3.0.dylib"])
        macho(eng / "libSDL3.0.dylib", id="@rpath/libSDL3.0.dylib")
        os.symlink("libSDL3.0.dylib", eng / "libSDL3.dylib")
        macho(eng / "librexapu-sdl3.dylib", id="@rpath/librexapu-sdl3.dylib")  # fallback backend: left out

    def tearDown(self):
        self._tmp.cleanup()

    def test_engine_is_wrapped_into_frameworks_with_the_packers_rewrites(self):
        tools = self.Tools()
        stems = aa.embed_engine(self.app, self.engine, pack_packer(tools))
        self.assertEqual(stems, ["SDL3.0", "rexapu-coreaudio", "rexbase", "rexgpu-xenos-metal", "rexppc-vm"])
        frameworks = self.app / "Frameworks"
        self.assertEqual(list(frameworks.glob("*.dylib")), [])
        for stem in stems:
            self.assertEqual(tools.install_name(frameworks / f"{stem}.framework" / stem), f"@rpath/{stem}.framework/{stem}")
            self.assertTrue((frameworks / f"{stem}.framework" / "Info.plist").is_file())
        self.assertEqual(tools.deps(self.app / "Metal360Launcher"),
                         ["/usr/lib/libSystem.B.dylib", "@rpath/rexbase.framework/rexbase"])
        self.assertFalse((self.app / "Core.bundle" / "content-catalog.json").exists())
        info = plistlib.loads((self.app / "Info.plist").read_bytes())
        self.assertIs(info["Metal360AppStore"], True)
        self.assertEqual(info["Metal360EmbeddedGames"], [])

    def test_a_missing_vm_library_is_refused(self):
        (self.engine / "librexppc-vm.dylib").unlink()
        with self.assertRaisesRegex(aa.pack.PackError, "librexppc-vm.dylib"):
            aa.embed_engine(self.app, self.engine, pack_packer(self.Tools()))

    def test_verify_app_reports_missing_privacy_manifest_and_icon(self):
        aa.embed_engine(self.app, self.engine, pack_packer(self.Tools()))
        with self.assertRaisesRegex(aa.ArchiveError, "(?s)PrivacyInfo.xcprivacy: missing.*AppIcon"):
            aa.verify_app(self.app, 5)


def pack_packer(tools):
    return aa.pack.Packer(tools=tools, log=lambda *_: None)


class UploadTests(unittest.TestCase):
    def test_upload_needs_api_key_env_and_builds_the_altool_command(self):
        with self.assertRaisesRegex(aa.ArchiveError, "ASC_API_KEY_ID"):
            aa.upload_command(Path("/o/x.ipa"), {})
        cmd = aa.upload_command(Path("/o/x.ipa"), {"ASC_API_KEY_ID": "K", "ASC_API_ISSUER_ID": "I"})
        self.assertEqual(cmd[:3], ["xcrun", "altool", "--upload-app"])
        self.assertEqual(cmd[cmd.index("--apiKey") + 1], "K")

    def test_upload_refused_for_dry_run_and_development(self):
        for flags in (["--unsigned-dry-run"], ["--team-id", "TEAM123456", "--method", "development"]):
            with self.assertRaisesRegex(aa.ArchiveError, "--upload needs"):
                aa.build(aa.parse_args(["--upload", *flags]))


if __name__ == "__main__":
    unittest.main()
