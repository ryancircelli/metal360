# SPDX-License-Identifier: 0BSD
"""The in-repo game packages (packages/<title_id>): manifests validate, overrides carry data only."""

import re
import tomllib
import unittest
from pathlib import Path

from metal360 import packages, titleid

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "packages"
IN_REPO = {"nfsmw": "454107D9", "fh1": "4D5309C9", "bo1": "41560855"}
ENTRY = re.compile(r'^"0x[0-9A-F]{8}" = \{( size = (0x[0-9A-F]+|\d+) )?\}$')
SPDX = re.compile(r"SPDX-License-Identifier: (0BSD|BSD-3-Clause)")


class GamePackageTests(unittest.TestCase):
    def test_index_paths_exist_and_match_manifests(self):
        for e in packages.load_index(PKG / "index.toml"):
            if not e.path:
                continue
            m = packages.load_manifest(ROOT / e.path / "metal360-package.toml")
            self.assertEqual(m.id, e.id)
            self.assertEqual(m.title_ids, e.title_ids)
            self.assertEqual(m.licence, e.licence)

    def test_every_package_validates(self):
        for name, tid in IN_REPO.items():
            with self.subTest(name):
                d = PKG / tid
                m = packages.load_manifest(d / "metal360-package.toml")
                self.assertEqual(m.id, name)
                self.assertEqual((d / "native").is_dir(), m.native_game_api is not None)
                if m.native_game_api is not None:
                    self.assertTrue((d / "LICENSE").is_file())
                    self.assertTrue(m.debt)
                if m.overrides:
                    self.assertTrue((d / m.overrides).is_file())
                for module in m.modules:
                    if module.get("overrides"):
                        self.assertTrue((d / module["overrides"]).is_file())

    def test_fh1_guide_page_is_manifest_driven(self):
        manifest = packages.load_manifest(PKG / "4D5309C9" / "metal360-package.toml")
        page, = manifest.raw["guide"]["pages"]
        self.assertEqual(page["title"], "Forza Horizon")
        self.assertEqual([row["label"] for row in page["settings"]], [
            "Speed Blur Fix", "Draw All Geometry", "Remember Controllers", "Auto Exposure", "Refresh Rate",
        ])
        self.assertIsNone(manifest.native_game_api)

    def test_nfsmw_guide_page_uses_its_resolve_setting(self):
        manifest = packages.load_manifest(PKG / "454107D9" / "metal360-package.toml")
        row, = manifest.raw["guide"]["pages"][0]["settings"]
        self.assertEqual((row["label"], row["cvar"], row["type"]),
                         ("Auto Exposure", "gpu.metal.resolve_read_watch", "toggle"))

    def test_guide_page_rejects_choice_without_values(self):
        import tomllib
        base = tomllib.loads((PKG / "4D5309C9" / "metal360-package.toml").read_text())
        base["guide"]["pages"][0]["settings"][0]["choices"] = []
        with self.assertRaises(Exception):
            packages.validate_manifest(base)

    def test_guide_choice_labels_match_choices(self):
        import tomllib
        base = tomllib.loads((PKG / "4D5309C9" / "metal360-package.toml").read_text())
        self.assertEqual(base["guide"]["pages"][0]["settings"][0]["labels"], ["On", "Off"])
        base["guide"]["pages"][0]["settings"][0]["labels"] = ["On"]
        with self.assertRaises(Exception):
            packages.validate_manifest(base)

    def test_guide_preset_row_validates_and_reaches_the_engine_manifest(self):
        import tomllib
        from metal360.pipeline import compile as compile_stage
        m = packages.load_manifest(PKG / "415608C3" / "metal360-package.toml")
        text = compile_stage.game_manifest("bo2", "default.xex", ["415608C3"], None, [], m.raw["guide"], m.raw["guest"])
        row, = [r for r in tomllib.loads(text)["guide"]["pages"][0]["settings"] if r["type"] == "preset"]
        self.assertEqual(row["labels"][0], "Lowest")
        self.assertEqual(row["presets"][0]["guest.sun_shadows"], "off")
        self.assertNotIn("cvar", row)
        bad = tomllib.loads((PKG / "415608C3" / "metal360-package.toml").read_text())
        preset, = [r for r in bad["guide"]["pages"][0]["settings"] if r["type"] == "preset"]
        preset["presets"][1] = {"guest.grass": "off"}  # names other settings than the first preset
        with self.assertRaises(Exception):
            packages.validate_manifest(bad)

    def test_guide_action_row_validates_and_reaches_the_engine_manifest(self):
        import tomllib
        from metal360.pipeline import compile as compile_stage
        data = tomllib.loads((PKG / "415608C3" / "metal360-package.toml").read_text())
        data["guide"]["pages"][0]["settings"].append({
            "label": "Restart", "type": "action", "command": "runtime.relaunch",
            "description": "Restart the current executable.",
        })
        m = packages.validate_manifest(data)
        text = compile_stage.game_manifest("bo2", "default.xex", ["415608C3"], None, [], m.raw["guide"], m.raw["guest"])
        row, = [r for r in tomllib.loads(text)["guide"]["pages"][0]["settings"] if r["type"] == "action"]
        self.assertEqual((row["label"], row["command"]), ("Restart", "runtime.relaunch"))
        self.assertNotIn("cvar", row)
        data["guide"]["pages"][0]["settings"][-1].pop("command")
        with self.assertRaises(Exception):
            packages.validate_manifest(data)

    def test_bo2_identity_and_zero_native(self):
        manifest = packages.load_manifest(PKG / "415608C3" / "metal360-package.toml")
        self.assertEqual(packages.resolve_app_identity(manifest), {
            "bundle_name": "Call of Duty Black Ops II", "bundle_id": "io.metal360.bo2", "bundle_id_suffix": "bo2",
            "microphone": "Black Ops II uses the microphone for in-game voice chat.",
        })
        self.assertEqual(packages.support_dir_name(manifest), "415608C3")
        self.assertTrue(manifest.migrate.get("allow_preserve_update"))
        self.assertEqual(manifest.launch_modules[0]["overrides"], "bo2mp-overrides.toml")
        self.assertNotIn("Bo2LocalFieldOfView", (PKG / "415608C3" / "bo2mp-overrides.toml").read_text())
        self.assertTrue((PKG / "415608C3" / "patches" / "415608C3 - Black Ops II Zombies Cheats.patch.toml").is_file())

    def test_bo1_declares_its_multiplayer_executable(self):
        m = packages.load_manifest(PKG / "41560855" / "metal360-package.toml")
        self.assertEqual([(x["file"], x["binary"]) for x in m.launch_modules], [("default_mp.xex", "bo1_mp")])

    def test_launch_module_validation(self):
        import tomllib
        base = (PKG / "41560855" / "metal360-package.toml").read_text()
        for bad in ('binary = "bo1"', 'binary = "Bo1 MP"', 'sha256 = "xyz"', 'file = "a/b.xex"'):
            key = bad.split(" =")[0]
            text = "\n".join(bad if l.startswith(key + " =") and i > 15 else l for i, l in enumerate(base.splitlines()))
            with self.subTest(bad), self.assertRaises(Exception):
                packages.validate_manifest(tomllib.loads(text))

    def test_module_paths(self):
        for ok in ("Alaska.xex.DLL", "HAWAII.XEX.DLL", "waves/L360.dll", "a.xex", "WavesLibDLL.dll"):
            self.assertTrue(packages._module_path_ok(ok), ok)
        for bad in ("../a.dll", "a//b.dll", "/a.dll", "a/./b.dll", "a\\b.dll", "a.txt", "", "dir/"):
            self.assertFalse(packages._module_path_ok(bad), bad)

    def test_module_slug_is_flat_and_unique(self):
        from metal360.pipeline.codegen import module_slug
        slugs = {module_slug(f) for f in ("Alaska.xex.DLL", "waves/L360.dll", "L360.dll", "waves/Q10.dll")}
        self.assertEqual(len(slugs), 4)
        self.assertTrue(all("/" not in x and "." not in x for x in slugs))

    def test_new_game_packages_validate(self):
        for name, tid in {"nfshp": "45410903", "nfsmw2012": "45410961", "gears": "4D5307D5", "ac1": "555307D4",
                          "halo3": "4D5307E6"}.items():
            with self.subTest(name):
                self.assertEqual(packages.load_manifest(PKG / tid / "metal360-package.toml").id, name)

    def test_manifest_defaults(self):
        manifest = packages.load_manifest(PKG / "4D5307E6" / "metal360-package.toml")
        self.assertEqual(manifest.gpu_plugin, "metal")
        identity = packages.resolve_app_identity(manifest)
        self.assertEqual(identity["bundle_id_suffix"], "halo3")
        self.assertEqual(identity["microphone"], "Halo 3 uses the microphone if requested by the game.")
        self.assertFalse((PKG / "4D5307E6" / "module-overrides.toml").exists())
        for mod in manifest.modules:
            self.assertNotIn("overrides", mod)

    def test_overrides_are_bounds_only(self):
        for name, tid in IN_REPO.items():
            with self.subTest(name):
                path = PKG / tid / "overrides.toml"
                text = path.read_text(encoding="utf-8")
                self.assertRegex(text.splitlines()[0], SPDX)
                data = tomllib.loads(text)
                self.assertLessEqual(set(data), {"functions", "shim", "no_phys_alias", "midasm_hook"})
                section = None
                for line in text.splitlines():
                    if not line.strip() or line.startswith("#"):
                        continue
                    if line.startswith("["):
                        section = line
                    elif section == "[functions]":
                        self.assertRegex(line, ENTRY)
                for key, val in data["functions"].items():
                    self.assertTrue(0x82000000 <= int(key, 16) < 0x90000000, key)
                    self.assertLessEqual(set(val), {"size"})

    def test_fh1_modules_do_not_overlap_main_executable(self):
        keys = [int(k, 16) for k in tomllib.loads((PKG / "4D5309C9" / "overrides.toml").read_text())["functions"]]
        self.assertEqual(len(keys), len(set(keys)))
        self.assertTrue(all(k < 0x84000000 for k in keys if k < 0x88000000))

    def test_no_per_game_native_code(self):
        found = [str(f.relative_to(PKG)) for f in PKG.rglob("*") if f.suffix in (".c", ".cpp", ".cc", ".h", ".hpp")]
        self.assertEqual(found, [])

    def test_package_dirs_are_title_ids(self):
        for e in packages.load_index(PKG / "index.toml"):
            self.assertEqual(titleid.parse(Path(e.path).name), e.title_ids[0])

    def test_compat_rows_reference_indexed_packages(self):
        ids = {e.id for e in packages.load_index(PKG / "index.toml")}
        data = tomllib.loads((ROOT / "compat" / "compat.toml").read_text())
        for t in data["title"]:
            self.assertIn(t["package"], ids)


if __name__ == "__main__":
    unittest.main()
