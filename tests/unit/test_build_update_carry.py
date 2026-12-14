# SPDX-License-Identifier: 0BSD
"""Owner identity builds carry existing update assets without dropping or overwriting them."""

import tempfile
import unittest
from pathlib import Path

from metal360 import packages
from metal360.build import check_preserve_update_allowed, preserve_update_assets
from metal360.errors import Metal360Error


def _manifest(pkg_id: str, migrate: dict | None = None, identities: dict | None = None) -> packages.Manifest:
    data = {
        "schema": 1,
        "package": {"id": pkg_id, "name": "Test", "version": "0.1.0", "core_api": ">=2,<3", "licence": "0BSD"},
        "title": {
            "title_ids": ["12345678"],
            "accepted_executables": [{"sha256": "a" * 64}],
        },
    }
    if identities is not None:
        data["app"] = {"identities": identities}
    if migrate is not None:
        data["migrate"] = migrate
    return packages.validate_manifest(data)


class PreserveUpdateCapability(unittest.TestCase):
    def test_any_package_declaring_migrate_is_allowed(self):
        m = _manifest("my-game", migrate={"allow_preserve_update": True, "legacy_support_names": ["old-my-game"]})
        check_preserve_update_allowed(m, None)
        check_preserve_update_allowed(m, "anything")
        self.assertEqual(m.migrate["legacy_support_names"], ["old-my-game"])

    def test_identity_restriction_is_enforced_generically(self):
        m = _manifest(
            "other-game",
            identities={"owner": {"support_name": "legacy-other"}},
            migrate={"allow_preserve_update": True, "preserve_update_identities": ["owner"]},
        )
        check_preserve_update_allowed(m, "owner")
        with self.assertRaisesRegex(Metal360Error, "requires --identity"):
            check_preserve_update_allowed(m, None)

    def test_refuses_without_manifest_or_opt_in(self):
        with self.assertRaises(Metal360Error):
            check_preserve_update_allowed(None, "owner")
        m = _manifest("plain-game")
        with self.assertRaisesRegex(Metal360Error, "allow_preserve_update"):
            check_preserve_update_allowed(m, "owner")

    def test_migrate_schema_rejects_bad_fields(self):
        with self.assertRaises(Metal360Error):
            _manifest("bad1", migrate={"allow_preserve_update": "yes"})
        with self.assertRaises(Metal360Error):
            _manifest("bad2", migrate={"allow_preserve_update": True, "preserve_update_identities": ["missing"]})
        with self.assertRaises(Metal360Error):
            _manifest("bad3", migrate={"legacy_support_names": ["../escape"]})
        with self.assertRaises(Metal360Error):
            _manifest("bad4", migrate={"unknown_key": True})


class PreserveUpdateAssets(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.app = root / "Owner.app"
        self.source = self.app / "Contents/Resources/data/update"
        self.source.mkdir(parents=True)
        (self.source / "patch.ff").write_bytes(b"existing patch")
        (self.source / "localized").mkdir()
        (self.source / "localized/en.ff").write_bytes(b"localized update")
        self.dest = root / "work/data/update"

    def tearDown(self):
        self.tmp.cleanup()

    def test_carries_missing_files_and_is_idempotent(self):
        self.dest.mkdir(parents=True)
        (self.dest / "patch.ff").write_bytes(b"existing patch")
        self.assertEqual(preserve_update_assets(self.app, self.dest), 1)
        self.assertEqual((self.dest / "localized/en.ff").read_bytes(), b"localized update")
        self.assertEqual(preserve_update_assets(self.app, self.dest), 0)

    def test_refuses_conflicting_update_instead_of_overwriting_either(self):
        self.dest.mkdir(parents=True)
        (self.dest / "patch.ff").write_bytes(b"different selected update")
        with self.assertRaisesRegex(Metal360Error, "refusing to discard either version"):
            preserve_update_assets(self.app, self.dest)
        self.assertEqual((self.dest / "patch.ff").read_bytes(), b"different selected update")


if __name__ == "__main__":
    unittest.main()
