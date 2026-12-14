# SPDX-License-Identifier: 0BSD
"""Unit tests for metal360.ios bundle manifest and entitlements helpers."""

from __future__ import annotations

from pathlib import Path
import plistlib
import tempfile
import unittest

from metal360.ios import (
    DEFAULT_LGPL_FRAMEWORKS,
    IOSBundleManifest,
    IOSManifestError,
    IOSModuleEntry,
    dylib_name_for_game,
    load_manifest,
    save_manifest,
    validate_entitlements,
    validate_game_id,
)

REPO_ROOT = Path(__file__).resolve().parents[2]


class IOSPipelineTests(unittest.TestCase):
    def test_dylib_name_and_game_id_validation(self) -> None:
        self.assertEqual(validate_game_id("bo2-plain"), "bo2-plain")
        self.assertEqual(dylib_name_for_game("bo2-plain"), "libgame_bo2_plain.dylib")
        self.assertEqual(dylib_name_for_game("halo3"), "libgame_halo3.dylib")

        with self.assertRaises(IOSManifestError):
            validate_game_id("Bad_Upper")
        with self.assertRaises(IOSManifestError):
            validate_game_id("../escape")

    def test_manifest_roundtrip_and_defaults(self) -> None:
        entry = IOSModuleEntry(
            game_id="bo2-plain",
            display_name="Black Ops II",
            title_id="415608c3",
            sha256="a" * 64,
        )
        self.assertEqual(entry.dylib_name, "libgame_bo2_plain.dylib")
        self.assertEqual(entry.framework_relpath, "Frameworks/libgame_bo2_plain.dylib")
        self.assertEqual(entry.assets_subdir, "Games/bo2-plain")

        manifest = IOSBundleManifest(
            bundle_id="com.metal360.player",
            modules=(entry,),
        )
        with tempfile.TemporaryDirectory() as tmp:
            out = save_manifest(manifest, Path(tmp) / "manifest.ios.json")
            loaded = load_manifest(out)

        self.assertEqual(loaded.bundle_id, "com.metal360.player")
        self.assertEqual(loaded.min_ios_version, "17.0")
        self.assertEqual(loaded.arch, "arm64")
        self.assertEqual(loaded.lgpl_frameworks, DEFAULT_LGPL_FRAMEWORKS)
        self.assertEqual(len(loaded.modules), 1)
        self.assertEqual(loaded.modules[0].title_id, "415608C3")
        self.assertFalse(loaded.to_dict()["jit_required"])

    def test_manifest_rejects_duplicates_and_bad_fields(self) -> None:
        e1 = IOSModuleEntry(game_id="halo3", display_name="Halo 3", title_id="4D5307E6")
        e2 = IOSModuleEntry(game_id="halo3", display_name="Halo 3 Dup", title_id="4D5307E6")
        with self.assertRaisesRegex(IOSManifestError, "duplicate game_id"):
            IOSBundleManifest(bundle_id="com.metal360.player", modules=(e1, e2))

        with self.assertRaisesRegex(IOSManifestError, "invalid title_id"):
            IOSModuleEntry(game_id="halo3", display_name="Halo 3", title_id="ZZZZ")

        with self.assertRaisesRegex(IOSManifestError, "unsupported iOS arch"):
            IOSBundleManifest(bundle_id="com.metal360.player", arch="x86_64")

    def test_shipped_ios_entitlements_template_is_valid(self) -> None:
        template = REPO_ROOT / "templates" / "ios" / "Metal360.entitlements"
        self.assertTrue(template.is_file())
        parsed = validate_entitlements(template)
        self.assertIs(parsed["com.apple.developer.kernel.increased-memory-limit"], True)
        self.assertIs(parsed["com.apple.developer.kernel.extended-virtual-addressing"], True)

    def test_validate_entitlements_rejects_missing_keys(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            incomplete = Path(tmp) / "bad.entitlements"
            with incomplete.open("wb") as fh:
                plistlib.dump({"com.apple.developer.kernel.increased-memory-limit": True}, fh)
            with self.assertRaisesRegex(IOSManifestError, "extended-virtual-addressing"):
                validate_entitlements(incomplete)


if __name__ == "__main__":
    unittest.main()
