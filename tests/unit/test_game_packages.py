# SPDX-License-Identifier: 0BSD
"""The in-repo game packages (packages/<title_id>): manifests validate, overrides carry data only."""

import re
import tomllib
import unittest
from pathlib import Path

from metal360 import packages, titleid

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "packages"
SPDX = re.compile(r"SPDX-License-Identifier: (0BSD|BSD-3-Clause)")

# A made-up manifest that exercises the validator: guide rows (choice, preset, action) and guest variables.
SAMPLE = """
schema = 1
[package]
id = "demo"
name = "Demo"
version = "0.1.0"
core_api = ">=2,<3"
licence = "0BSD"
[title]
title_ids = ["415608C3"]
executable = "default.xex"
accepted_executables = [
  { sha256 = "3b679d48bfee1d2fdd6fdb826bd30481607c45307fd74aaa949045182ab3b3f4", label = "retail default.xex" },
]
[codegen]
launch_modules = [
  { file = "default_mp.xex", sha256 = "f6827cbbef86b18728097114f772f48961a84e4d67f3aa754df37c0284ee74f6", binary = "demomp" },
]
[app]
bundle_name = "Demo"
bundle_id = "io.metal360.demo"
[[guide.pages]]
title = "Demo"
description = "Demo settings."
[[guide.pages.settings]]
label = "Blur Fix"
cvar = "gpu.metal.shader_constants"
type = "choice"
choices = ["on", "off"]
labels = ["On", "Off"]
description = "A choice row."
[[guide.pages.settings]]
label = "Graphics Preset"
type = "preset"
labels = ["Low", "High"]
description = "A preset row."
presets = [
  { "guest.grass" = "off", "guest.fov" = "default" },
  { "guest.grass" = "default", "guest.fov" = "90" },
]
[[guest.variables]]
name = "grass"
type = "u8"
pointer = 0x84916614
address = 0x18
module_hash = "5699D5C3866AD7DF"
[[guest.variables]]
name = "fov"
type = "f32"
pointer = 0x82BC2774
address = 0x18
module_hash = "5699D5C3866AD7DF"
"""


def sample() -> dict:
    return tomllib.loads(SAMPLE)


class GamePackageTests(unittest.TestCase):
    def test_index_paths_exist_and_match_manifests(self):
        for e in packages.load_index(PKG / "index.toml"):
            if not e.path:
                continue
            m = packages.load_manifest(ROOT / e.path / "metal360-package.toml")
            self.assertEqual(m.id, e.id)
            self.assertEqual(m.title_ids, e.title_ids)
            self.assertEqual(m.licence, e.licence)

    def test_sample_manifest_validates(self):
        m = packages.validate_manifest(sample())
        self.assertEqual(m.id, "demo")
        self.assertIsNone(m.native_game_api)

    def test_guide_page_rejects_choice_without_values(self):
        base = sample()
        base["guide"]["pages"][0]["settings"][0]["choices"] = []
        with self.assertRaises(Exception):
            packages.validate_manifest(base)

    def test_guide_choice_labels_match_choices(self):
        base = sample()
        self.assertEqual(base["guide"]["pages"][0]["settings"][0]["labels"], ["On", "Off"])
        base["guide"]["pages"][0]["settings"][0]["labels"] = ["On"]
        with self.assertRaises(Exception):
            packages.validate_manifest(base)

    def test_guide_preset_row_validates_and_reaches_the_engine_manifest(self):
        from metal360.pipeline import compile as compile_stage
        m = packages.validate_manifest(sample())
        text = compile_stage.game_manifest("demo", "default.xex", ["415608C3"], None, [], m.raw["guide"], m.raw["guest"])
        row, = [r for r in tomllib.loads(text)["guide"]["pages"][0]["settings"] if r["type"] == "preset"]
        self.assertEqual(row["labels"][0], "Low")
        self.assertEqual(row["presets"][0]["guest.grass"], "off")
        self.assertNotIn("cvar", row)
        bad = sample()
        preset, = [r for r in bad["guide"]["pages"][0]["settings"] if r["type"] == "preset"]
        preset["presets"][1] = {"guest.grass": "off"}  # names other settings than the first preset
        with self.assertRaises(Exception):
            packages.validate_manifest(bad)

    def test_guide_action_row_validates_and_reaches_the_engine_manifest(self):
        from metal360.pipeline import compile as compile_stage
        data = sample()
        data["guide"]["pages"][0]["settings"].append({
            "label": "Restart", "type": "action", "command": "runtime.relaunch",
            "description": "Restart the current executable.",
        })
        m = packages.validate_manifest(data)
        text = compile_stage.game_manifest("demo", "default.xex", ["415608C3"], None, [], m.raw["guide"], m.raw["guest"])
        row, = [r for r in tomllib.loads(text)["guide"]["pages"][0]["settings"] if r["type"] == "action"]
        self.assertEqual((row["label"], row["command"]), ("Restart", "runtime.relaunch"))
        self.assertNotIn("cvar", row)
        data["guide"]["pages"][0]["settings"][-1].pop("command")
        with self.assertRaises(Exception):
            packages.validate_manifest(data)

    def test_app_identity_from_manifest(self):
        manifest = packages.validate_manifest(sample())
        self.assertEqual(packages.resolve_app_identity(manifest)["bundle_id_suffix"], "demo")
        self.assertEqual(packages.resolve_app_identity(manifest)["bundle_id"], "io.metal360.demo")
        self.assertEqual(packages.support_dir_name(manifest), "415608C3")

    def test_launch_module_validation(self):
        import copy
        base = sample()
        for key, bad in (("binary", "demo"), ("binary", "Bo2 MP"), ("sha256", "xyz"), ("file", "a/b.xex")):
            data = copy.deepcopy(base)
            data["codegen"]["launch_modules"][0][key] = bad
            with self.subTest(key, bad=bad), self.assertRaises(Exception):
                packages.validate_manifest(data)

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

    def test_manifest_defaults(self):
        manifest = packages.validate_manifest(sample())
        self.assertEqual(manifest.gpu_plugin, "metal")
        self.assertEqual(packages.resolve_app_identity(manifest)["microphone"],
                         "Demo uses the microphone if requested by the game.")

    def test_no_game_keeps_a_package(self):
        # Every title builds from its own files (discover.py); a folder here would be debt owed to the core.
        self.assertEqual(sorted(p.name for p in PKG.iterdir() if p.is_dir()), [])
        self.assertEqual(packages.load_index(PKG / "index.toml"), [])

    def test_optional_zombies_cheats_pack_is_a_plain_patch_folder(self):
        pack = ROOT / "patches" / "415608C3"
        files = sorted(pack.glob("*.patch.toml"))
        self.assertEqual([f.name for f in files], ["415608C3 - Black Ops II Zombies Cheats.patch.toml"])
        data = tomllib.loads(files[0].read_text(encoding="utf-8"))
        self.assertEqual((data["title_id"], data["hash"]), ("415608C3", "5699D5C3866AD7DF"))
        self.assertRegex(files[0].read_text(encoding="utf-8").splitlines()[0], SPDX)

    def test_overrides_have_no_functions_or_shims(self):
        for path in sorted(PKG.rglob("*overrides*.toml")):
            with self.subTest(str(path.relative_to(PKG))):
                text = path.read_text(encoding="utf-8")
                self.assertRegex(text.splitlines()[0], SPDX)
                data = tomllib.loads(text)
                self.assertLessEqual(set(data), {"midasm_hook"})
                self.assertNotIn("functions", data)
                self.assertNotIn("shim", data)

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
            if t.get("package"):
                self.assertIn(t["package"], ids)


if __name__ == "__main__":
    unittest.main()
