# SPDX-License-Identifier: 0BSD
"""Content catalog schema, Swift copy parity, TU/DLC audit and mocked online lookup."""

import io
import json
import re
import tomllib
import unittest
from pathlib import Path

from metal360 import catalog, m360
from metal360.errors import Metal360Error

ROOT = Path(__file__).resolve().parents[2]
SWIFT_COPY = ROOT / "apps/launcher/Sources/Metal360LauncherCore/Resources/content-catalog.json"
CATEGORIES = {"expansion", "map_pack", "content_pack", "bonus"}
PEGGLE_NIGHTS = "6AE5772224F8D86683B03E3A1B7509A48D1D4AAE58"


def fake_info(tid, label="", mounts=("game",), packages=()):
    entries = [m360.M360Entry("content", f"0000000000000000/{tid}/00000002/{p}/f.bin", 0, 10) for p in packages]
    toc = m360.M360Toc(1, "x", tid, "X", 1, list(mounts), len(packages), entries, update_label=label)
    return m360.M360Info(m360.M360Header(1, 0, 0, 0, 0, 4096, 0), toc, 0)


class Resp(io.BytesIO):
    def __enter__(self): return self
    def __exit__(self, *a): return False


class CatalogTests(unittest.TestCase):
    def setUp(self):
        self.cat = catalog.load_catalog()

    def test_schema_and_coverage(self):
        compat = tomllib.loads((ROOT / "compat/compat.toml").read_text())
        ids = {t["title_id"].upper() for t in compat["title"]}
        self.assertEqual(set(self.cat), ids)
        for tid, e in self.cat.items():
            self.assertRegex(tid, r"^[0-9A-F]{8}$")
            self.assertEqual(e["titleId"], tid)
            self.assertEqual(set(e["titleUpdate"]), {"latestVersion", "recommendedVersion", "notes"})
            for d in e["dlcs"]:
                self.assertIn(d["category"], CATEGORIES)
                self.assertIsInstance(d["contentIds"], list)
                self.assertIn("requiresTU", d)
        self.assertEqual(self.cat["555307D4"]["dlcs"], [])
        self.assertEqual(len(self.cat["415608C3"]["dlcs"]), 8)

    def test_no_urls_or_internal_strings(self):
        text = (ROOT / "catalog/content-catalog.json").read_text()
        for bad in ("http", "/Users/", "/tmp/", "@gmail"):
            self.assertNotIn(bad, text)

    def test_swift_copy_is_byte_identical(self):
        self.assertEqual((ROOT / "catalog/content-catalog.json").read_bytes(), SWIFT_COPY.read_bytes())

    def test_missing_tu_with_dlc_warns(self):
        r = catalog.compare_m360_against_catalog(fake_info("58410889", packages=[PEGGLE_NIGHTS]), self.cat)
        self.assertEqual(r["tu_status"], "missing")
        self.assertIn("Peggle Nights installed, but Title Update v2 is missing!", r["warnings"])
        self.assertEqual(len(r["installed_dlcs"]), 1)

    def test_tu_current_and_outdated(self):
        ok = catalog.compare_m360_against_catalog(fake_info("58410889", "TU2", ("update",), [PEGGLE_NIGHTS]), self.cat)
        self.assertEqual((ok["tu_status"], ok["warnings"]), ("up_to_date", []))
        old = catalog.compare_m360_against_catalog(fake_info("58410889", "TU1", ("update",), [PEGGLE_NIGHTS]), self.cat)
        self.assertEqual(old["tu_status"], "outdated")
        self.assertTrue(old["warnings"])

    def test_missing_dlcs_and_unknown(self):
        r = catalog.compare_m360_against_catalog(fake_info("4D5307E6"), self.cat)
        self.assertEqual(r["tu_status"], "unknown")
        self.assertEqual(len(r["missing_dlcs"]), 3)
        self.assertEqual(catalog.compare_m360_against_catalog(fake_info("DEADBEEF"), self.cat)["tu_status"], "unknown")

    def test_name_match_and_not_needed(self):
        cat = {"AAAAAAAA": {"name": "A", "titleUpdate": {"latestVersion": 0, "recommendedVersion": None, "notes": ""},
                            "dlcs": [{"id": "m", "name": "Map Pack", "contentIds": [], "requiresTU": None, "category": "map_pack"}]}}
        r = catalog.compare_m360_against_catalog(fake_info("AAAAAAAA", packages=["map pack"]), cat)
        self.assertEqual((r["tu_status"], len(r["installed_dlcs"])), ("not_needed", 1))

    def test_online_parsing_and_failure(self):
        body = json.dumps({"Updates": [{"Version": "2"}, {"Version": "18", "Name": "TU18"}, {"Version": "x"}, 5]}).encode()
        seen = []
        def ok(url, timeout):
            seen.append((url, timeout))
            return Resp(body)
        ups = catalog.fetch_online_updates("58410889", ok)
        self.assertEqual([u["version"] for u in ups], [2, 18])
        self.assertEqual(seen[0][1], 5)
        def bad(url, timeout): raise OSError("offline")
        with self.assertRaises(Metal360Error):
            catalog.fetch_online_updates("58410889", bad)
        self.assertIn("v18", catalog.check_target("58410889", online=True, urlopen=ok))


if __name__ == "__main__":
    unittest.main()
