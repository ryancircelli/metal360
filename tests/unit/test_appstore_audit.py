# SPDX-License-Identifier: 0BSD
"""Tests for tools/safety/appstore_audit.py (synthetic IPAs only)."""

from __future__ import annotations

import importlib.util
import plistlib
import sys
import tempfile
import unittest
import zipfile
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


if __name__ == "__main__":
    unittest.main()
