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
