# SPDX-License-Identifier: 0BSD
"""Offline unit tests for unified app identities, Info.plist migration metadata,
and safe, idempotent, non-destructive one-time support-folder migration."""

from __future__ import annotations

import json
import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

from metal360 import bundle, migrate, packages
from metal360.errors import Metal360Error

ROOT = Path(__file__).resolve().parents[2]
PKG_ROOT = ROOT / "packages"
ALL_PACKAGE_DIRS = sorted(p.parent for p in PKG_ROOT.glob("*/metal360-package.toml"))

sys.path.insert(0, str(ROOT / "harness" / "gates"))
import install_guard  # noqa: E402


class UnifiedManifestAuditTests(unittest.TestCase):
    def test_all_eleven_packages_declare_unified_identity_and_legacy_support_names(self):
        self.assertEqual(len(ALL_PACKAGE_DIRS), 11)
        for pkg_dir in ALL_PACKAGE_DIRS:
            with self.subTest(pkg_dir.name):
                manifest = packages.load_manifest(pkg_dir / "metal360-package.toml")
                unified = packages.resolve_app_identity(manifest, "unified")
                self.assertEqual(packages.effective_bundle_id(manifest, unified), f"io.metal360.{manifest.id}")
                self.assertEqual(packages.effective_support_name(manifest, unified), manifest.id)
                legacy = manifest.migrate.get("legacy_support_names")
                self.assertIsInstance(legacy, list)
                self.assertTrue(legacy, f"{manifest.id} must declare [migrate].legacy_support_names")
                self.assertNotIn(manifest.id, legacy)

    def test_fh1_has_explicit_unified_and_owner_identities(self):
        manifest = packages.load_manifest(PKG_ROOT / "fh1" / "metal360-package.toml")
        default = packages.resolve_app_identity(manifest)
        self.assertEqual(default["bundle_id"], "io.metal360.fh1")
        self.assertEqual(default["support_name"], "fh1")
        owner = packages.resolve_app_identity(manifest, "owner")
        self.assertEqual(owner["bundle_id"], "io.github.ryancircelli.fh1-360")
        self.assertEqual(owner["support_name"], "fh1-360")
        self.assertEqual(manifest.migrate.get("legacy_support_names"), ["fh1-360"])

    def test_identity_override_with_bundle_id_suffix_clears_inherited_bundle_id(self):
        manifest = packages.validate_manifest({
            "schema": 1,
            "package": {"id": "demo", "name": "Demo", "version": "1.0.0", "core_api": ">=2,<3", "licence": "0BSD"},
            "title": {"title_ids": ["12345678"], "accepted_executables": [{"sha256": "a" * 64}]},
            "app": {
                "bundle_name": "Demo",
                "bundle_id": "io.github.ryancircelli.demo-360",
                "support_name": "demo-360",
                "identities": {
                    "unified": {"bundle_id_suffix": "demo", "support_name": "demo"},
                },
            },
        })
        unified = packages.resolve_app_identity(manifest, "unified")
        self.assertNotIn("bundle_id", unified)
        self.assertEqual(packages.effective_bundle_id(manifest, unified), "io.metal360.demo")
        self.assertEqual(packages.effective_support_name(manifest, unified), "demo")

    def test_info_plist_and_install_guard_expose_legacy_support_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spec = bundle.PackSpec(
                out=root / "Forza Horizon.app",
                name="Forza Horizon",
                game_id="fh1",
                build_dir=root,
                bundle_id="io.metal360.fh1",
                support_name="fh1",
            )
            plist_no_legacy = bundle.info_plist(spec, False)
            self.assertNotIn("Metal360LegacySupportNames", plist_no_legacy)

            spec.legacy_support_names = ["fh1-360"]
            plist_with_legacy = bundle.info_plist(spec, False)
            self.assertEqual(plist_with_legacy["Metal360LegacySupportNames"], ["fh1-360"])

            app = root / "Forza Horizon.app"
            (app / "Contents").mkdir(parents=True)
            (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(plist_with_legacy))
            self.assertEqual(install_guard.legacy_support_names(str(app)), ["fh1-360"])


class SupportFolderMigrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.support_root = Path(self.tmp.name) / "Application Support"
        self.support_root.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def _write_file(self, folder: str, rel: str, data: bytes) -> Path:
        p = self.support_root / folder / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def test_fresh_install_leaves_disk_untouched(self):
        manifest = packages.load_manifest(PKG_ROOT / "nfsmw" / "metal360-package.toml")
        result = migrate.migrate_for_manifest(manifest, identity="unified", support_root=self.support_root)
        self.assertEqual(result.status, "fresh")
        self.assertEqual(result.copied_files, [])
        self.assertEqual(result.migrated_from, [])
        self.assertFalse((self.support_root / "nfsmw").exists())

    def test_legacy_to_unified_migration_carries_saves_settings_and_caches_non_destructively(self):
        manifest = packages.load_manifest(PKG_ROOT / "nfsmw" / "metal360-package.toml")
        self._write_file("nfsmw-360", "content/E0000001/454107D9/00000001/NAME/NAME", b"career-save-v1")
        self._write_file("nfsmw-360", "nfsmw.toml", b"fullscreen = true\n")
        self._write_file("nfsmw-360", "args.txt", b"--vsync=true\n")
        self._write_file("nfsmw-360", "cache/shaders/shareable/454107D9.xsh", b"shader-blob")

        result = migrate.migrate_for_manifest(manifest, identity="unified", support_root=self.support_root)
        self.assertEqual(result.status, "migrated")
        self.assertEqual(result.target_name, "nfsmw")
        self.assertEqual(result.migrated_from, ["nfsmw-360"])
        self.assertTrue(result.carried_shader_cache)
        self.assertEqual(
            sorted(result.copied_files),
            [
                "args.txt",
                "cache/shaders/shareable/454107D9.xsh",
                "content/E0000001/454107D9/00000001/NAME/NAME",
                "nfsmw.toml",
            ],
        )
        # Unified folder received exact copies.
        self.assertEqual(
            (self.support_root / "nfsmw/content/E0000001/454107D9/00000001/NAME/NAME").read_bytes(),
            b"career-save-v1",
        )
        self.assertEqual((self.support_root / "nfsmw/nfsmw.toml").read_bytes(), b"fullscreen = true\n")
        self.assertEqual(
            (self.support_root / "nfsmw/cache/shaders/shareable/454107D9.xsh").read_bytes(),
            b"shader-blob",
        )
        # Legacy folder is completely untouched (non-destructive).
        self.assertEqual(
            (self.support_root / "nfsmw-360/content/E0000001/454107D9/00000001/NAME/NAME").read_bytes(),
            b"career-save-v1",
        )
        # Marker file is written atomically and records receipt.
        marker = self.support_root / "nfsmw" / migrate.MARKER_FILENAME
        self.assertTrue(marker.is_file())
        receipt = json.loads(marker.read_text(encoding="utf-8"))
        self.assertEqual(receipt["schema"], migrate.MARKER_SCHEMA)
        self.assertEqual(receipt["package_id"], "nfsmw")
        self.assertEqual(receipt["target_support_name"], "nfsmw")
        self.assertEqual(receipt["migrated_from"], ["nfsmw-360"])
        self.assertTrue(receipt["carried_shader_cache"])

    def test_already_migrated_is_idempotent_and_preserves_subsequent_progress(self):
        manifest = packages.load_manifest(PKG_ROOT / "fh1" / "metal360-package.toml")
        self._write_file("fh1-360", "fh1.toml", b"old-setting = 1\n")
        self._write_file("fh1-360", "cache/shaders/shareable/4D5309C9.xsh", b"cached-shaders")

        first = migrate.migrate_for_manifest(manifest, identity="unified", support_root=self.support_root)
        self.assertEqual(first.status, "migrated")

        # User plays and updates unified settings, and even adds a new file to legacy later.
        (self.support_root / "fh1/fh1.toml").write_bytes(b"new-setting = 2\n")
        self._write_file("fh1-360", "late_legacy_file.bin", b"should-not-appear")

        second = migrate.migrate_for_manifest(manifest, identity="unified", support_root=self.support_root)
        self.assertEqual(second.status, "already_migrated")
        self.assertEqual(second.copied_files, [])
        self.assertEqual((self.support_root / "fh1/fh1.toml").read_bytes(), b"new-setting = 2\n")
        self.assertFalse((self.support_root / "fh1/late_legacy_file.bin").exists())

    def test_collision_safety_skip_never_clobbers_existing_unified_saves(self):
        manifest = packages.load_manifest(PKG_ROOT / "nfsmw" / "metal360-package.toml")
        self._write_file("nfsmw-360", "content/E0000001/454107D9/00000001/NAME/NAME", b"legacy-save")
        self._write_file("nfsmw-360", "nfsmw.toml", b"same-config\n")
        self._write_file("nfsmw-360", "cache/shaders/shareable/454107D9.xsh", b"legacy-cache")

        # Existing unified folder already has a different career save and an identical config.
        self._write_file("nfsmw", "content/E0000001/454107D9/00000001/NAME/NAME", b"precious-unified-save")
        self._write_file("nfsmw", "nfsmw.toml", b"same-config\n")

        result = migrate.migrate_for_manifest(
            manifest, identity="unified", support_root=self.support_root, on_conflict="skip"
        )
        self.assertEqual(result.status, "migrated")
        self.assertEqual(result.copied_files, ["cache/shaders/shareable/454107D9.xsh"])
        self.assertEqual(result.skipped_identical, ["nfsmw.toml"])
        self.assertEqual(result.skipped_collisions, ["content/E0000001/454107D9/00000001/NAME/NAME"])
        # Existing unified save is 100% preserved!
        self.assertEqual(
            (self.support_root / "nfsmw/content/E0000001/454107D9/00000001/NAME/NAME").read_bytes(),
            b"precious-unified-save",
        )
        # Legacy save is also untouched.
        self.assertEqual(
            (self.support_root / "nfsmw-360/content/E0000001/454107D9/00000001/NAME/NAME").read_bytes(),
            b"legacy-save",
        )

    def test_collision_safety_error_aborts_atomically_before_copying_anything(self):
        manifest = packages.load_manifest(PKG_ROOT / "nfsmw" / "metal360-package.toml")
        self._write_file("nfsmw-360", "content/E0000001/454107D9/00000001/NAME/NAME", b"legacy-save")
        self._write_file("nfsmw-360", "missing_in_unified.toml", b"x = 1\n")
        self._write_file("nfsmw", "content/E0000001/454107D9/00000001/NAME/NAME", b"unified-save")

        with self.assertRaisesRegex(Metal360Error, "Refusing to overwrite"):
            migrate.migrate_for_manifest(
                manifest, identity="unified", support_root=self.support_root, on_conflict="error"
            )
        # Neither missing file nor marker was written; unified save untouched.
        self.assertFalse((self.support_root / "nfsmw/missing_in_unified.toml").exists())
        self.assertFalse((self.support_root / "nfsmw" / migrate.MARKER_FILENAME).exists())
        self.assertEqual(
            (self.support_root / "nfsmw/content/E0000001/454107D9/00000001/NAME/NAME").read_bytes(),
            b"unified-save",
        )

    def test_dry_run_previews_without_modifying_disk(self):
        manifest = packages.load_manifest(PKG_ROOT / "bo2-plain" / "metal360-package.toml")
        self._write_file("bo2-360-nx", "profile/save.bin", b"owner-save")
        result = migrate.migrate_for_manifest(
            manifest, identity="unified", support_root=self.support_root, dry_run=True
        )
        self.assertEqual(result.status, "dry_run")
        self.assertTrue(result.dry_run)
        self.assertEqual(result.copied_files, ["profile/save.bin"])
        self.assertFalse((self.support_root / "bo2").exists())

    def test_multi_legacy_priority_bo2_owner_wins_over_plain(self):
        manifest = packages.load_manifest(PKG_ROOT / "bo2-plain" / "metal360-package.toml")
        self._write_file("bo2-360-nx", "profile/save.bin", b"owner-save")
        self._write_file("bo2-plain", "profile/save.bin", b"plain-save")
        self._write_file("bo2-plain", "bo2.toml", b"plain-only-setting = true\n")

        result = migrate.migrate_for_manifest(manifest, identity="unified", support_root=self.support_root)
        self.assertEqual(result.status, "migrated")
        self.assertEqual(result.migrated_from, ["bo2-360-nx", "bo2-plain"])
        self.assertEqual((self.support_root / "bo2/profile/save.bin").read_bytes(), b"owner-save")
        self.assertEqual((self.support_root / "bo2/bo2.toml").read_bytes(), b"plain-only-setting = true\n")
        # Both legacy folders remain intact.
        self.assertEqual((self.support_root / "bo2-360-nx/profile/save.bin").read_bytes(), b"owner-save")
        self.assertEqual((self.support_root / "bo2-plain/profile/save.bin").read_bytes(), b"plain-save")

    def test_symlink_safety_refuses_writing_through_destination_symlinks(self):
        outside = Path(self.tmp.name) / "outside"
        outside.mkdir()
        os.symlink(outside, self.support_root / "fh1")
        self._write_file("fh1-360", "fh1.toml", b"x = 1\n")

        with self.assertRaisesRegex(Metal360Error, "symlink"):
            migrate.migrate_support_folder("fh1", ["fh1-360"], support_root=self.support_root)
        self.assertEqual(list(outside.iterdir()), [])

    def test_migrate_from_app_plist_end_to_end(self):
        app = Path(self.tmp.name) / "Forza Horizon.app"
        (app / "Contents").mkdir(parents=True)
        plist = bundle.info_plist(
            bundle.PackSpec(
                out=app,
                name="Forza Horizon",
                game_id="fh1",
                build_dir=Path(self.tmp.name),
                bundle_id="io.metal360.fh1",
                support_name="fh1",
                legacy_support_names=["fh1-360"],
            ),
            False,
        )
        (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(plist))
        self._write_file("fh1-360", "fh1.toml", b"refresh = 60\n")

        res1 = migrate.migrate_from_app(app, support_root=self.support_root)
        self.assertEqual(res1.status, "migrated")
        self.assertEqual((self.support_root / "fh1/fh1.toml").read_bytes(), b"refresh = 60\n")

        res2 = migrate.migrate_from_app(app, support_root=self.support_root)
        self.assertEqual(res2.status, "already_migrated")


if __name__ == "__main__":
    unittest.main()
