# SPDX-License-Identifier: 0BSD
"""Tests for tools/safety/appstore_audit.py (synthetic IPAs only)."""

from __future__ import annotations

import importlib.util
import plistlib
import sys
import tempfile
import unittest
import zipfile
from unittest import mock
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("appstore_audit", REPO / "tools" / "safety" / "appstore_audit.py")
audit = importlib.util.module_from_spec(_spec)
sys.modules["appstore_audit"] = audit
_spec.loader.exec_module(audit)

GOOD_INFO = {
    "CFBundleDisplayName": "Metal360",
    "LSSupportsOpeningDocumentsInPlace": True,
    "UIFileSharingEnabled": True,
    "CFBundleDocumentTypes": [{"LSItemContentTypes": [audit.UTI]}],
    "UTExportedTypeDeclarations": [{
        "UTTypeIdentifier": audit.UTI,
        "UTTypeConformsTo": ["public.data", "public.archive"],
        "UTTypeTagSpecification": {"public.filename-extension": ["m360"]},
    }],
}
GOOD_PRIVACY = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": [{"NSPrivacyAccessedAPIType": "x"}]}
ENTS = {k: True for k in audit.REQUIRED_ENTITLEMENTS}


def make_ipa(path: Path, extra: dict[str, bytes] | None = None, info=GOOD_INFO, privacy=GOOD_PRIVACY, ents=ENTS) -> Path:
    base = "Payload/A.app/"
    files = {base + "Info.plist": plistlib.dumps(info), base + "A.xcent": plistlib.dumps(ents)}
    if privacy is not None:
        files[base + "PrivacyInfo.xcprivacy"] = plistlib.dumps(privacy)
    files.update({base + k: v for k, v in (extra or {}).items()})
    with zipfile.ZipFile(path, "w") as z:
        for n, d in files.items():
            z.writestr(n, d)
    return path


class AuditTests(unittest.TestCase):
    def run_ipa(self, **kw) -> dict[str, str]:
        with tempfile.TemporaryDirectory() as d:
            return {c.name: c.status for c in audit.ipa_checks(make_ipa(Path(d) / "a.ipa", **kw))}

    def test_clean_ipa_passes_everything(self):
        self.assertEqual(set(self.run_ipa().values()), {audit.PASS})

    def test_forbidden_payloads_fail(self):
        for extra in ({"Frameworks/libgame_x.dylib": b"x"}, {"GameData/T.m360": b"x"}, {"SeedSupport/T/s": b"x"}):
            self.assertEqual(self.run_ipa(extra=extra)["No game modules / .m360 / SeedSupport (IPA)"], audit.FAIL)

    def test_cover_art_and_catalog_fail_but_app_icon_passes(self):
        self.assertEqual(self.run_ipa(extra={"AppIcon60x60@2x.png": b"x"})["No cover art / title catalog (IPA)"], audit.PASS)
        self.assertEqual(self.run_ipa(extra={"Covers/c.png": b"x"})["No cover art / title catalog (IPA)"], audit.FAIL)
        self.assertEqual(self.run_ipa(extra={"B.bundle/content-catalog.json": b"{}"})["No cover art / title catalog (IPA)"], audit.FAIL)

    def test_missing_privacy_and_entitlements_fail(self):
        r = self.run_ipa(privacy=None, ents={})
        self.assertEqual(r["PrivacyInfo.xcprivacy (IPA)"], audit.FAIL)
        self.assertEqual(r["Entitlements (IPA)"], audit.FAIL)

    def test_unsigned_ipa_skips_entitlements_but_signed_one_needs_them(self):
        with tempfile.TemporaryDirectory() as d:
            ipa = Path(d) / "u.ipa"
            with zipfile.ZipFile(ipa, "w") as z:
                z.writestr("Payload/A.app/Info.plist", plistlib.dumps(GOOD_INFO))
            r = {c.name: c.status for c in audit.ipa_checks(ipa)}
            self.assertEqual(r["Entitlements (IPA)"], audit.SKIP)
            with zipfile.ZipFile(ipa, "a") as z:
                z.writestr("Payload/A.app/_CodeSignature/CodeResources", b"x")
            r = {c.name: c.status for c in audit.ipa_checks(ipa)}
            self.assertEqual(r["Entitlements (IPA)"], audit.FAIL)
        self.assertEqual(self.run_ipa(ents={k: False for k in audit.REQUIRED_ENTITLEMENTS})["Entitlements (IPA)"], audit.FAIL)

    def test_icloud_entitlements_are_accepted_alongside_the_kernel_ones(self):
        icloud = {"com.apple.developer.icloud-container-identifiers": ["iCloud.io.metal360.launcher"],
                  "com.apple.developer.icloud-services": ["CloudDocuments"],
                  "com.apple.developer.ubiquity-container-identifiers": ["iCloud.io.metal360.launcher"]}
        self.assertEqual(set(self.run_ipa(ents={**ENTS, **icloud}).values()), {audit.PASS})

    def test_shipped_repo_passes_every_check(self):
        self.assertEqual({c.name: c.status for c in audit.repo_checks(REPO) if c.status != audit.PASS}, {})

    def test_arbitrary_loads_fail_and_local_networking_passes(self):
        ats = {"NSAllowsArbitraryLoads": True, "NSAllowsLocalNetworking": True}
        self.assertEqual(self.run_ipa(info={**GOOD_INFO, "NSAppTransportSecurity": ats})["App Transport Security (IPA)"], audit.FAIL)
        ats = {"NSAllowsLocalNetworking": True}
        self.assertEqual(self.run_ipa(info={**GOOD_INFO, "NSAppTransportSecurity": ats})["App Transport Security (IPA)"], audit.PASS)

    def test_loose_dylibs_in_frameworks_fail(self):
        key = "Frameworks are .framework bundles (IPA)"
        self.assertEqual(self.run_ipa(extra={"Frameworks/librexbase.dylib": b"x"})[key], audit.FAIL)
        self.assertEqual(self.run_ipa(extra={"Frameworks/rexbase.framework/rexbase": b"x"})[key], audit.PASS)

    def test_tracking_true_fails(self):
        self.assertEqual(self.run_ipa(privacy={**GOOD_PRIVACY, "NSPrivacyTracking": True})["PrivacyInfo.xcprivacy (IPA)"], audit.FAIL)

    def test_uti_must_conform_to_archive(self):
        bad = {**GOOD_INFO, "UTExportedTypeDeclarations": [{**GOOD_INFO["UTExportedTypeDeclarations"][0], "UTTypeConformsTo": ["public.data"]}]}
        self.assertIn("UTI does not conform to public.archive", audit.info_has_m360(bad))
        self.assertEqual(audit.info_has_m360(GOOD_INFO), [])

    def test_trademark_in_display_name_fails(self):
        self.assertEqual(self.run_ipa(info={**GOOD_INFO, "CFBundleDisplayName": "Xbox Play"})["Clean-room Info.plist strings (IPA)"], audit.FAIL)

    def test_trademark_hits_are_case_insensitive(self):
        self.assertEqual(audit.trademark_hits("MICROSOFT Xbox"), ["xbox", "microsoft"])

    def test_shipped_repo_files_pass_privacy_and_uti(self):
        r = {c.name: c.status for c in audit.repo_checks(REPO)}
        self.assertEqual(r["PrivacyInfo.xcprivacy (repo)"], audit.PASS)
        self.assertEqual(r[".m360 UTI + document type (repo)"], audit.PASS)


MAGIC = b"\xcf\xfa\xed\xfe"
FW_INFO = {"CFBundleExecutable": "rexbase", "CFBundleIdentifier": "io.metal360.framework.rexbase", "CFBundlePackageType": "FMWK",
           "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0.0", "MinimumOSVersion": "17.0"}


def framework(stem="rexbase", info=None, binary=MAGIC + b"x") -> dict[str, bytes]:
    """Frameworks/<stem>.framework files as {path inside the .app: bytes}."""
    info = {**FW_INFO, "CFBundleExecutable": stem, **(info or {})}
    return {f"Frameworks/{stem}.framework/Info.plist": plistlib.dumps(info), f"Frameworks/{stem}.framework/{stem}": binary}


class FrameworkAuditTests(unittest.TestCase):
    def fake_otool(self, ident=None, deps=()):
        return mock.patch.object(audit, "macho_info", lambda data: (ident, list(deps)))

    def test_valid_framework_passes(self):
        with self.fake_otool("@rpath/rexbase.framework/rexbase"):
            self.assertEqual(audit.framework_problems(framework()), [])

    def test_missing_or_broken_info_plist_fails(self):
        files = framework()
        del files["Frameworks/rexbase.framework/Info.plist"]
        self.assertIn("rexbase.framework: no Info.plist", audit.framework_problems(files))
        files["Frameworks/rexbase.framework/Info.plist"] = b"not a plist"
        self.assertRegex(audit.framework_problems(files)[0], "Info.plist")

    def test_executable_must_exist_and_be_macho_and_named_like_the_bundle(self):
        files = framework(info={"CFBundleExecutable": "other"})
        files["Frameworks/rexbase.framework/Info.plist"] = plistlib.dumps({**FW_INFO, "CFBundleExecutable": "other"})
        self.assertRegex(audit.framework_problems(files)[0], "CFBundleExecutable 'other' is not in the bundle")
        self.assertRegex(audit.framework_problems(framework(binary=b"text"))[0], "not a Mach-O")
        with self.fake_otool("@rpath/rexbase.framework/other"):
            files = framework("rexbase")
            files["Frameworks/rexbase.framework/Info.plist"] = plistlib.dumps({**FW_INFO, "CFBundleExecutable": "rexbase"})
            self.assertRegex(audit.framework_problems(files)[0], "LC_ID_DYLIB")

    def test_wrong_install_name_and_missing_keys_fail(self):
        with self.fake_otool("@rpath/librexbase.dylib"):
            self.assertRegex(audit.framework_problems(framework())[0], "LC_ID_DYLIB is '@rpath/librexbase.dylib'")
        with self.fake_otool("@rpath/rexbase.framework/rexbase"):
            bad = audit.framework_problems(framework(info={"MinimumOSVersion": "", "CFBundlePackageType": "APPL"}))
            self.assertEqual(len(bad), 2)

    def test_dangling_rpath_dylib_refs_are_found_in_frameworks_and_the_app_executable(self):
        files = {**framework(), "App": MAGIC}
        deps = ["/usr/lib/libc++.1.dylib", "@rpath/librexkernel.dylib", "@rpath/rexbase.framework/rexbase"]
        with self.fake_otool("@rpath/rexbase.framework/rexbase", deps):
            found = audit.dangling_rpath_libs(files, "App")
        self.assertEqual(found, ["App: @rpath/librexkernel.dylib",
                                 "Frameworks/rexbase.framework/rexbase: @rpath/librexkernel.dylib"])
        with self.fake_otool("@rpath/rexbase.framework/rexbase", deps[:1] + deps[2:]):
            self.assertEqual(audit.dangling_rpath_libs(files, "App"), [])

    def test_ipa_level_checks_report_framework_and_dangling_failures(self):
        with tempfile.TemporaryDirectory() as d:
            def run(extra):
                return {c.name: c.status for c in audit.ipa_checks(make_ipa(Path(d) / "a.ipa", extra=extra))}
            with self.fake_otool("@rpath/rexbase.framework/rexbase"):
                good = run({f: v for f, v in framework().items()})
            self.assertEqual(set(good.values()), {audit.PASS})
            with self.fake_otool("@rpath/rexbase.framework/rexbase", ["@rpath/libx.dylib"]):
                self.assertEqual(run(framework())["No @rpath/lib*.dylib load commands (IPA)"], audit.FAIL)
            self.assertEqual(run({"Frameworks/rexbase.framework/rexbase": MAGIC})["Framework bundles valid (IPA)"], audit.FAIL)
            self.assertEqual(run({"Frameworks/librexbase.dylib": MAGIC})["Frameworks are .framework bundles (IPA)"], audit.FAIL)


if __name__ == "__main__":
    unittest.main()
