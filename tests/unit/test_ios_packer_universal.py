# SPDX-License-Identifier: 0BSD
"""Universal zero-JIT VM IPA mode and the default skip of backends iOS never loads (pack_ios_game_ipa.py)."""

from __future__ import annotations

import json
import plistlib
import zipfile
from pathlib import Path

from tests.unit.test_pack_ios_game_ipa import BUILD_DIR, FakeTools, PackerFixture, macho, pack


class ExportingFakeTools(FakeTools):
    def exports(self, path):
        return set(self._load(path).get("exports", []))


class UniversalPackerTests(PackerFixture):
    def setUp(self):
        super().setUp()
        self.tools = ExportingFakeTools()
        self.packer = pack.Packer(tools=self.tools, log=self.logs.append)

    def make_full_engine(self, *, vm_exports=("_rex_ios_run_title_vm",)) -> Path:
        eng = self.make_engine()
        macho(eng / "librexbase.dylib", id=f"{BUILD_DIR}/librexbase.dylib", exports=["_rex_ios_set_backgrounded"])
        macho(eng / "librexppc-vm.dylib", id="@rpath/librexppc-vm.dylib",
              deps=["@rpath/librexbase.dylib", "@rpath/librexkernel.dylib"], exports=list(vm_exports))
        macho(eng / "librexapu-coreaudio.dylib", id="@rpath/librexapu-coreaudio.dylib", deps=["@rpath/librexbase.dylib"])
        macho(eng / "librexgpu-xenos-metal.dylib", id="@rpath/librexgpu-xenos-metal.dylib",
              deps=["@rpath/librexbase.dylib", "@rpath/libSDL3.0.dylib"])
        macho(eng / "librexgpu-xenos-null.dylib", id="@rpath/librexgpu-xenos-null.dylib", deps=["@rpath/librexbase.dylib"])
        macho(eng / "librexapu-sdl3.dylib", id="@rpath/librexapu-sdl3.dylib",
              deps=["@rpath/librexbase.dylib", "@rpath/libSDL3.0.dylib"])
        return eng

    def frameworks(self, ipa: Path) -> list[str]:
        with zipfile.ZipFile(ipa) as zf:
            return sorted(Path(n).name for n in zf.namelist() if "/Frameworks/" in n and n.endswith(".dylib"))

    def test_universal_ipa_has_engine_and_vm_but_no_games_or_fallback_backends(self):
        result = self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / pack.UNIVERSAL_IPA_NAME,
                                  engine_dir=self.make_full_engine(), game_modules=[], universal_vm=True)
        names = self.frameworks(result.output)
        for lib in ("librexppc-vm.dylib", "librexapu-coreaudio.dylib", "librexgpu-xenos-metal.dylib", "librexbase.dylib"):
            self.assertIn(lib, names)
        self.assertFalse([n for n in names if n.startswith("libgame_")])
        self.assertNotIn("librexgpu-xenos-null.dylib", names)
        self.assertNotIn("librexapu-sdl3.dylib", names)

        app = self.unzip(result.output)
        manifest = json.loads((app / "manifest.ios.json").read_text())
        self.assertTrue(manifest["universalVM"])
        self.assertEqual(manifest["entrySymbol"], "rex_ios_run_title_vm")
        self.assertEqual(manifest["games"], [])
        self.assertFalse((app / "GameModules").exists())
        with (app / "Info.plist").open("rb") as fh:
            self.assertEqual(plistlib.load(fh)["Metal360EmbeddedGames"], [])

    def test_keep_fallback_backends_embeds_them(self):
        result = self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "keep.ipa",
                                  engine_dir=self.make_full_engine(), game_modules=[], keep_fallback_backends=True)
        names = self.frameworks(result.output)
        self.assertIn("librexgpu-xenos-null.dylib", names)
        self.assertIn("librexapu-sdl3.dylib", names)

    def test_game_linking_a_skipped_backend_fails_with_a_hint(self):
        eng = self.make_full_engine()
        mod = self.make_module()
        macho(mod / "libgame_nfsmw.dylib", id="@rpath/libgame_nfsmw.dylib",
              deps=["@rpath/librexbase.dylib", "@rpath/librexapu-sdl3.dylib"])
        with self.assertRaisesRegex(pack.PackError, "librexapu-sdl3.dylib.*--keep-fallback-backends"):
            self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "x.ipa", engine_dir=eng, game_modules=[mod])

    def test_universal_rejects_game_modules_standalone_and_missing_engine(self):
        base = self.make_base_ipa()
        eng = self.make_full_engine()
        with self.assertRaisesRegex(pack.PackError, "no game modules"):
            self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=eng,
                             game_modules=[self.make_module()], universal_vm=True)
        with self.assertRaisesRegex(pack.PackError, "needs --engine-dylib-dir"):
            self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=None, game_modules=[],
                             universal_vm=True)
        (eng / "librexppc-vm.dylib").unlink()
        with self.assertRaisesRegex(pack.PackError, "lacks librexppc-vm.dylib"):
            self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=eng, game_modules=[],
                             universal_vm=True)

    def test_universal_requires_vm_entry_export(self):
        with self.assertRaisesRegex(pack.PackError, "librexppc-vm.dylib does not export _rex_ios_run_title_vm"):
            self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "x.ipa",
                             engine_dir=self.make_full_engine(vm_exports=()), game_modules=[], universal_vm=True)

    def test_cli_defaults_universal_output_name(self):
        args = pack.parse_args(["--universal-vm", "--base-ipa", "/x/Metal360Launcher.ipa", "--engine-dylib-dir", "/e"])
        self.assertTrue(args.universal_vm)
        self.assertFalse(args.keep_fallback_backends)
        self.assertEqual(pack.UNIVERSAL_IPA_NAME, "Metal360-Universal.ipa")

    def base_with(self, *extra: str) -> Path:
        base = self.make_base_ipa()
        with zipfile.ZipFile(base, "a") as zf:
            for rel in extra:
                zf.writestr(f"Payload/Metal360Launcher.app/{rel}", b"{}")
        return base

    def test_app_store_drops_catalog_and_marks_info_plist(self):
        catalog = "Metal360Launcher_Metal360LauncherCore.bundle/content-catalog.json"
        result = self.packer.pack(base_ipa=self.base_with(catalog), output=self.root / pack.APP_STORE_IPA_NAME,
                                  engine_dir=self.make_full_engine(), game_modules=[], universal_vm=True, app_store=True)
        app = self.unzip(result.output)
        self.assertFalse((app / catalog).exists())
        self.assertEqual(pack.app_store_violations(app), [])
        with (app / "Info.plist").open("rb") as fh:
            self.assertIs(plistlib.load(fh)[pack.APP_STORE_INFO_KEY], True)

    def test_app_store_refuses_content_and_needs_universal(self):
        eng = self.make_full_engine()
        base = self.base_with("SeedSupport/415608C3/save", "cover.png", "AppIcon60x60@2x.png")
        with self.assertRaisesRegex(pack.PackError, "--app-store needs --universal-vm"):
            self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=eng, game_modules=[], app_store=True)
        with self.assertRaisesRegex(pack.PackError, "engine only"):
            self.packer.pack(base_ipa=base, output=self.root / "y.ipa", engine_dir=eng, game_modules=[],
                             universal_vm=True, app_store=True, seed_specs=["415608C3=/s"])
        with self.assertRaisesRegex(pack.PackError, "2 disallowed file.*SeedSupport/415608C3/save.*cover.png"):
            self.packer.pack(base_ipa=base, output=self.root / "z.ipa", engine_dir=eng, game_modules=[],
                             universal_vm=True, app_store=True)
        self.assertTrue(pack.parse_args(["--universal-vm", "--app-store"]).app_store)


if __name__ == "__main__":
    import unittest

    unittest.main()


class AppStoreFrameworkWrapTests(UniversalPackerTests):
    """--app-store turns every Frameworks/lib<stem>.dylib into Frameworks/<stem>.framework/<stem> (ITMS-90171)."""

    EXE = {"deps": ["/usr/lib/libSystem.B.dylib", "@rpath/librexbase.dylib"], "rpaths": ["@executable_path/Frameworks"]}

    def app_store_pack(self, **kw):
        self.result = self.packer.pack(
            base_ipa=self.make_base_ipa(self.EXE), output=self.root / pack.APP_STORE_IPA_NAME,
            engine_dir=self.make_full_engine(), game_modules=[], universal_vm=True, app_store=True, **kw)
        return self.unzip(self.result.output)

    def facts(self, path: Path) -> dict:
        return json.loads(path.read_text())

    def test_every_dylib_becomes_a_framework_with_rewritten_load_commands(self):
        app = self.app_store_pack()
        frameworks = app / "Frameworks"
        self.assertEqual(sorted(p.name for p in frameworks.glob("*.dylib")), [])
        stems = sorted(p.name.removesuffix(".framework") for p in frameworks.glob("*.framework"))
        self.assertEqual(stems, ["SDL3.0", "rexapu-coreaudio", "rexbase", "rexgpu-xenos-metal", "rexkernel", "rexppc-vm"])
        for stem in stems:
            binary = frameworks / f"{stem}.framework" / stem
            facts = self.facts(binary)
            self.assertEqual(facts["id"], f"@rpath/{stem}.framework/{stem}")
            self.assertEqual([d for d in facts.get("deps", []) if d.startswith("@rpath/lib")], [])
            self.assertIn("@executable_path/Frameworks", facts["rpaths"])
            self.assertIn("@loader_path/..", facts["rpaths"])
            self.assertNotIn("@loader_path", facts["rpaths"])
        self.assertEqual(self.facts(frameworks / "rexppc-vm.framework" / "rexppc-vm")["deps"],
                         ["@rpath/rexbase.framework/rexbase", "@rpath/rexkernel.framework/rexkernel"])
        self.assertEqual(self.facts(app / "Metal360Launcher")["deps"],
                         ["/usr/lib/libSystem.B.dylib", "@rpath/rexbase.framework/rexbase"])

    def test_framework_info_plist_is_minimal_and_matches_the_executable(self):
        app = self.app_store_pack()
        with (app / "Info.plist").open("rb") as fh:
            app_info = plistlib.load(fh)
        with (app / "Frameworks" / "rexgpu-xenos-metal.framework" / "Info.plist").open("rb") as fh:
            info = plistlib.load(fh)
        self.assertEqual(info, {
            "CFBundleDevelopmentRegion": "en", "CFBundleExecutable": "rexgpu-xenos-metal",
            "CFBundleIdentifier": "io.metal360.framework.rexgpu-xenos-metal", "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "rexgpu-xenos-metal", "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": app_info.get("CFBundleShortVersionString", "1.0"),
            "CFBundleVersion": app_info.get("CFBundleVersion", "1"),
            "MinimumOSVersion": "17.0", "CFBundleSupportedPlatforms": ["iPhoneOS"]})
        self.assertTrue((app / "Frameworks" / "rexgpu-xenos-metal.framework" / info["CFBundleExecutable"]).is_file())

    def test_manifest_lists_framework_binaries(self):
        manifest = json.loads((self.app_store_pack() / "manifest.ios.json").read_text())
        names = [f["name"] for f in manifest["frameworks"]]
        self.assertIn("rexbase.framework/rexbase", names)
        self.assertFalse([n for n in names if n.endswith(".dylib")])

    def test_bundle_id_replaces_underscores_and_other_characters(self):
        self.assertEqual(pack.framework_bundle_id("rex_a+b"), "io.metal360.framework.rex-a-b")
        self.assertEqual(pack.framework_stem("librexppc-vm.dylib"), "rexppc-vm")
        self.assertEqual(pack.framework_info("x", {})["CFBundleVersion"], "1")

    def test_colliding_bundle_ids_are_refused(self):
        frameworks = self.root / "Frameworks"
        macho(frameworks / "libfoo_bar.dylib")
        macho(frameworks / "libfoo-bar.dylib")
        with self.assertRaisesRegex(pack.PackError, "collide"):
            self.packer.wrap_frameworks(frameworks, macho(self.root / "exe"), {})

    def test_verify_wrapped_rejects_dangling_loose_and_missing_rpath(self):
        frameworks = self.root / "Frameworks"
        exe = macho(self.root / "exe", rpaths=["@executable_path/Frameworks"])
        macho(frameworks / "rexbase.framework" / "rexbase", id="@rpath/rexbase.framework/rexbase",
              rpaths=["@executable_path/Frameworks"])
        self.packer.verify_wrapped(frameworks, exe)
        macho(frameworks / "rexbase.framework" / "rexbase", id="@rpath/rexbase.framework/rexbase",
              deps=["@rpath/libx.dylib"], rpaths=["@executable_path/Frameworks"])
        with self.assertRaisesRegex(pack.PackError, "still loads @rpath/libx.dylib"):
            self.packer.verify_wrapped(frameworks, exe)
        macho(frameworks / "rexbase.framework" / "rexbase", id="@rpath/rexbase.framework/rexbase", rpaths=[])
        with self.assertRaisesRegex(pack.PackError, "lacks LC_RPATH"):
            self.packer.verify_wrapped(frameworks, exe)
        macho(frameworks / "libloose.dylib")
        with self.assertRaisesRegex(pack.PackError, "loose dylib"):
            self.packer.verify_wrapped(frameworks, exe)

    def test_sideloaded_universal_ipa_keeps_loose_dylibs(self):
        result = self.packer.pack(base_ipa=self.make_base_ipa(self.EXE), output=self.root / "u.ipa",
                                  engine_dir=self.make_full_engine(), game_modules=[], universal_vm=True)
        self.assertIn("librexbase.dylib", self.frameworks(result.output))
        self.assertFalse(list(self.unzip(result.output).glob("Frameworks/*.framework")))
