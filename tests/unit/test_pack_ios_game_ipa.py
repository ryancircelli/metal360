# SPDX-License-Identifier: 0BSD
"""Offline tests for apps/launcher/scripts/pack_ios_game_ipa.py.

Most tests drive the packer through a fake Mach-O toolchain (fixture "dylibs" are small JSON
files), so they run anywhere. One test compiles real arm64-iphoneos dylibs with Xcode when the
iPhoneOS SDK is available and checks the rewritten load commands with otool.
"""

from __future__ import annotations

import importlib.util
import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SCRIPT = REPO / "apps" / "launcher" / "scripts" / "pack_ios_game_ipa.py"

_spec = importlib.util.spec_from_file_location("pack_ios_game_ipa", SCRIPT)
pack = importlib.util.module_from_spec(_spec)
sys.modules["pack_ios_game_ipa"] = pack
_spec.loader.exec_module(pack)

BUILD_DIR = "/build/out/ios-arm64/Release"


class FakeTools(pack.MachOTools):
    """Mach-O facts live as JSON inside fixture files; rewrites mutate that JSON."""

    def __init__(self):
        self.rewrites: list[tuple[str, dict]] = []

    @staticmethod
    def _load(path: Path) -> dict:
        try:
            return json.loads(Path(path).read_text())
        except (OSError, ValueError):
            return {}

    @staticmethod
    def _save(path: Path, data: dict) -> None:
        Path(path).write_text(json.dumps(data, sort_keys=True))

    def is_macho(self, path):
        return bool(self._load(path).get("macho"))

    def archs(self, path):
        return list(self._load(path).get("archs", []))

    def platform(self, path):
        return self._load(path).get("platform")

    def rpaths(self, path):
        return list(self._load(path).get("rpaths", []))

    def install_name(self, path):
        return self._load(path).get("id")

    def deps(self, path):
        return list(self._load(path).get("deps", []))

    def rewrite(self, path, *, new_id, changes, delete_rpaths, add_rpaths):
        data = self._load(path)
        if new_id:
            data["id"] = new_id
        data["deps"] = [changes.get(d, d) for d in data.get("deps", [])]
        data["rpaths"] = [r for r in data.get("rpaths", []) if r not in delete_rpaths] + list(add_rpaths)
        self._save(path, data)
        self.rewrites.append((Path(path).name, {"id": new_id, "changes": changes,
                                                "delete": delete_rpaths, "add": add_rpaths}))

    def remove_signature(self, path):
        data = self._load(path)
        data["signed"] = False
        self._save(path, data)

    def plutil_lint(self, path):
        with open(path, "rb") as fh:
            plistlib.load(fh)


def macho(path: Path, **facts) -> Path:
    data = {"macho": True, "archs": ["arm64"], "platform": 2, "signed": True}
    data.update(facts)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, sort_keys=True))
    path.chmod(0o755)
    return path


class PackerFixture(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="metal360-pack-test-")
        self.root = Path(self._tmp.name)
        self.tools = FakeTools()
        self.logs: list[str] = []
        self.packer = pack.Packer(tools=self.tools, log=self.logs.append)

    def tearDown(self):
        self._tmp.cleanup()

    def make_base_ipa(self, exe_facts: dict | None = None) -> Path:
        app = self.root / "base" / "Payload" / "Metal360Launcher.app"
        app.mkdir(parents=True)
        with (app / "Info.plist").open("wb") as fh:
            plistlib.dump({"CFBundleExecutable": "Metal360Launcher", "CFBundleIdentifier": "io.metal360.launcher"}, fh)
        macho(app / "Metal360Launcher", **(exe_facts or {
            "deps": ["/usr/lib/libSystem.B.dylib", "/usr/lib/swift/libswiftCore.dylib"],
            "rpaths": ["/usr/lib/swift", "@executable_path/Frameworks"],
        }))
        (app / "Assets.car").write_bytes(b"car")
        (app / "_CodeSignature").mkdir()
        (app / "_CodeSignature" / "CodeResources").write_text("stale")
        ipa = self.root / "Metal360Launcher.ipa"
        with zipfile.ZipFile(ipa, "w") as zf:
            for path in sorted((self.root / "base").rglob("*")):
                rel = path.relative_to(self.root / "base").as_posix()
                info = zipfile.ZipInfo(rel + ("/" if path.is_dir() else ""))
                info.external_attr = (path.stat().st_mode & 0xFFFF) << 16
                zf.writestr(info, b"" if path.is_dir() else path.read_bytes())
        return ipa

    def make_engine(self) -> Path:
        eng = self.root / "engine"
        macho(eng / "librexbase.dylib", id=f"{BUILD_DIR}/librexbase.dylib",
              deps=["/usr/lib/libc++.1.dylib", "/usr/lib/libiconv.2.dylib"], rpaths=[BUILD_DIR])
        macho(eng / "librexkernel.dylib", id="@rpath/librexkernel.dylib",
              deps=[f"{BUILD_DIR}/librexbase.dylib", "@loader_path/../lib/libSDL3.dylib",
                    "/System/Library/Frameworks/Metal.framework/Metal"],
              rpaths=["@loader_path", BUILD_DIR])
        macho(eng / "libSDL3.0.dylib", id="@rpath/libSDL3.0.dylib", deps=["/usr/lib/libobjc.A.dylib"])
        os.symlink("libSDL3.0.dylib", eng / "libSDL3.dylib")
        (eng / "librexxenos.a").write_text("static archive, ignored")
        macho(eng / "libgame_stale.dylib", id="@rpath/libgame_stale.dylib")
        return eng

    def make_module(self, game_id="nfsmw", titleId="454107D9", **overrides) -> Path:
        mod = self.root / "modules" / game_id
        mod.mkdir(parents=True, exist_ok=True)
        manifest = {"id": game_id, "displayName": "Street Racer", "titleId": titleId,
                    "dylibName": f"libgame_{game_id}.dylib", "version": "1.0.0",
                    "requiredAssetMarker": "GLOBAL/GLOBALA.BUN"}
        manifest.update(overrides)
        (mod / "GameModule.json").write_text(json.dumps(manifest))
        macho(mod / f"libgame_{game_id}.dylib", id=f"/build/games/{game_id}/libgame_{game_id}.dylib",
              deps=["@rpath/librexbase.dylib", f"{BUILD_DIR}/librexkernel.dylib", "/usr/lib/libc++.1.dylib"],
              rpaths=[BUILD_DIR])
        return mod

    def make_dir(self, name: str, files: dict[str, str]) -> Path:
        base = self.root / name
        for rel, text in files.items():
            (base / rel).parent.mkdir(parents=True, exist_ok=True)
            (base / rel).write_text(text)
        return base

    def unzip(self, ipa: Path) -> Path:
        out = self.root / ("x-" + ipa.stem)
        pack.extract_ipa(ipa, out)
        return out / "Payload" / "Metal360Launcher.app"


class PackIOSGameIPATests(PackerFixture):
    def run_full_pack(self, output_name="out.ipa"):
        return self.packer.pack(
            base_ipa=self.make_base_ipa() if not (self.root / "Metal360Launcher.ipa").exists()
            else self.root / "Metal360Launcher.ipa",
            output=self.root / output_name,
            engine_dir=self.root / "engine" if (self.root / "engine").exists() else self.make_engine(),
            game_modules=[self.root / "modules" / "nfsmw" if (self.root / "modules" / "nfsmw").exists()
                          else self.make_module()],
            shader_specs=[str(self.root / "shaders") if (self.root / "shaders").exists()
                          else str(self.make_dir("shaders", {"metal/pipelines.bin": "shader"}))],
            seed_specs=[str(self.root / "seed") if (self.root / "seed").exists()
                        else str(self.make_dir("seed", {"content/0000/career.sav": "career-41"}))],
            data_specs=[],
        )

    def test_full_pack_layout_and_rpath_rewrites(self):
        result = self.run_full_pack()
        self.assertEqual(result.games, ["nfsmw"])
        self.assertEqual(result.embedded, ["libSDL3.0.dylib", "libgame_nfsmw.dylib",
                                           "librexbase.dylib", "librexkernel.dylib"])
        self.assertEqual(result.seeded_support, ["454107D9"])

        with zipfile.ZipFile(result.output) as zf:
            names = zf.namelist()
            self.assertTrue(all(n.startswith("Payload/") for n in names))
            exe = zf.getinfo("Payload/Metal360Launcher.app/Metal360Launcher")
            self.assertEqual((exe.external_attr >> 16) & 0o777, 0o755)
            self.assertFalse(any("_CodeSignature" in n for n in names))
            self.assertFalse(any("libgame_stale" in n or n.endswith(".a") or n.endswith("libSDL3.dylib")
                                 for n in names))

        app = self.unzip(result.output)
        fw = app / "Frameworks"
        base = FakeTools._load(fw / "librexbase.dylib")
        self.assertEqual(base["id"], "@rpath/librexbase.dylib")
        self.assertEqual(base["rpaths"], ["@loader_path"])
        self.assertFalse(base["signed"])
        kernel = FakeTools._load(fw / "librexkernel.dylib")
        self.assertEqual(kernel["deps"], ["@rpath/librexbase.dylib", "@rpath/libSDL3.0.dylib",
                                          "/System/Library/Frameworks/Metal.framework/Metal"])
        self.assertEqual(kernel["rpaths"], ["@loader_path"])
        game = FakeTools._load(fw / "libgame_nfsmw.dylib")
        self.assertEqual(game["id"], "@rpath/libgame_nfsmw.dylib")
        self.assertEqual(game["deps"], ["@rpath/librexbase.dylib", "@rpath/librexkernel.dylib",
                                        "/usr/lib/libc++.1.dylib"])
        # Main executable already had @executable_path/Frameworks: untouched.
        self.assertNotIn("Metal360Launcher", [name for name, _ in self.tools.rewrites])

        manifest = json.loads((app / "GameModules/nfsmw/GameModule.json").read_text())
        self.assertEqual(manifest["dylibName"], "libgame_nfsmw.dylib")
        self.assertEqual((app / "SeedSupport/454107D9/content/0000/career.sav").read_text(), "career-41")
        self.assertEqual((app / "ShaderPrebuild/nfsmw/metal/pipelines.bin").read_text(), "shader")
        self.assertFalse((app / "Data").exists())

        packed = json.loads((app / "manifest.ios.json").read_text())
        self.assertEqual(packed["entrySymbol"], "rex_ios_run_title")
        self.assertEqual(packed["touchABI"], ["rex_touch_input_set", "rex_touch_input_clear"])
        self.assertEqual(packed["games"][0]["id"], "nfsmw")
        self.assertTrue(packed["games"][0]["seedSupport"])
        self.assertEqual(len(packed["games"][0]["sha256"]), 64)
        self.assertEqual([f["name"] for f in packed["frameworks"]], result.embedded)

        with (app / "Info.plist").open("rb") as fh:
            info = plistlib.load(fh)
        self.assertEqual(info["Metal360EmbeddedGames"], ["nfsmw"])
        self.assertEqual(info["CFBundleIdentifier"], "io.metal360.launcher")

    def test_output_is_reproducible(self):
        first = self.run_full_pack("a.ipa")
        second = self.run_full_pack("b.ipa")
        self.assertEqual(first.output.read_bytes(), second.output.read_bytes())

    def test_bundled_data_and_named_specs(self):
        self.make_module("nfsmw")
        self.make_module("arena", titleId="41000001")
        result = self.packer.pack(
            base_ipa=self.make_base_ipa(), output=self.root / "multi.ipa", engine_dir=self.make_engine(),
            game_modules=[self.root / "modules/nfsmw", self.root / "modules/arena/GameModule.json"],
            seed_specs=[f"41000001={self.make_dir('seedA', {'p.sav': 'a'})}"],
            data_specs=[f"nfsmw={self.make_dir('data', {'GLOBAL/GLOBALA.BUN': 'bun'})}"],
        )
        app = self.unzip(result.output)
        self.assertEqual((app / "Data/nfsmw/GLOBAL/GLOBALA.BUN").read_text(), "bun")
        self.assertEqual((app / "SeedSupport/41000001/p.sav").read_text(), "a")
        self.assertEqual(sorted(p.name for p in (app / "GameModules").iterdir()), ["arena", "nfsmw"])

        with self.assertRaisesRegex(pack.PackError, "NAME=DIR"):
            self.packer.pack(base_ipa=self.root / "Metal360Launcher.ipa", output=self.root / "x.ipa",
                             engine_dir=self.root / "engine",
                             game_modules=[self.root / "modules/nfsmw", self.root / "modules/arena"],
                             seed_specs=[str(self.root / "seedA")])
        with self.assertRaisesRegex(pack.PackError, "does not match"):
            self.packer.pack(base_ipa=self.root / "Metal360Launcher.ipa", output=self.root / "x.ipa",
                             engine_dir=self.root / "engine", game_modules=[self.root / "modules/nfsmw"],
                             seed_specs=[f"wrong={self.root / 'seedA'}"])

    def test_adds_executable_rpath_when_missing(self):
        ipa = self.make_base_ipa({"deps": ["/usr/lib/libSystem.B.dylib"], "rpaths": []})
        result = self.packer.pack(base_ipa=ipa, output=self.root / "o.ipa", engine_dir=self.make_engine(),
                                  game_modules=[self.make_module()])
        exe = FakeTools._load(self.unzip(result.output) / "Metal360Launcher")
        self.assertEqual(exe["rpaths"], ["@executable_path/Frameworks"])

    def test_rejects_macos_and_non_arm64_and_simulator_dylibs(self):
        ipa = self.make_base_ipa()
        eng = self.make_engine()
        mod = self.make_module()
        for facts, pattern in (({"platform": 1}, "not built for iphoneos"),
                               ({"platform": 7}, "not built for iphoneos"),
                               ({"archs": ["x86_64"]}, "not arm64")):
            macho(eng / "librexbad.dylib", id="@rpath/librexbad.dylib", **facts)
            with self.subTest(facts=facts), self.assertRaisesRegex(pack.PackError, pattern):
                self.packer.pack(base_ipa=ipa, output=self.root / "bad.ipa", engine_dir=eng, game_modules=[mod])
        (eng / "librexbad.dylib").write_text("not a mach-o")
        with self.assertRaisesRegex(pack.PackError, "not a Mach-O"):
            self.packer.pack(base_ipa=ipa, output=self.root / "bad.ipa", engine_dir=eng, game_modules=[mod])
        self.assertFalse((self.root / "bad.ipa").exists())

    def test_rejects_unbundled_dependency(self):
        mod = self.make_module()
        macho(mod / "libgame_nfsmw.dylib", id="@rpath/libgame_nfsmw.dylib",
              deps=["@rpath/librexbase.dylib", "/opt/homebrew/lib/libzstd.1.dylib"])
        with self.assertRaisesRegex(pack.PackError, "libzstd.1.dylib.*not bundled"):
            self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "o.ipa",
                             engine_dir=self.make_engine(), game_modules=[mod])

    def test_manifest_validation(self):
        cases = (
            ({"dylibName": "game.dylib"}, "libgame_nfsmw.dylib"),
            ({"displayName": ""}, "displayName"),
            ({"titleId": "../escape"}, "invalid titleId"),
        )
        for overrides, pattern in cases:
            with self.subTest(overrides=overrides), self.assertRaisesRegex(pack.PackError, pattern):
                pack.load_game_module(self.make_module(**overrides))
        with self.assertRaisesRegex(pack.PackError, "invalid game id"):
            pack.load_game_module(self.make_module(game_id="Bad ID"))
        with self.assertRaisesRegex(pack.PackError, "not found"):
            pack.load_game_module(self.root / "nowhere")
        mod = self.make_module()
        (mod / "libgame_nfsmw.dylib").unlink()
        with self.assertRaisesRegex(pack.PackError, "game dylib not found"):
            pack.load_game_module(mod)

    def test_requires_engine_dir_with_game_modules(self):
        with self.assertRaisesRegex(pack.PackError, "--engine-dylib-dir is required"):
            self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "o.ipa",
                             engine_dir=None, game_modules=[self.make_module()])

    def test_copies_module_artwork_companion_dylibs_and_shader_seed(self):
        mod = self.make_module(
            game_id="bo2",
            titleId="415608C3 [Black Ops II]",
            launchModules={
                "default.xex": "libgame_bo2.dylib",
                "default_mp.xex": "libgame_bo2mp.dylib",
            },
        )
        macho(
            mod / "libgame_bo2mp.dylib",
            id="/build/games/bo2mp/libgame_bo2mp.dylib",
            deps=["@rpath/librexbase.dylib", "/usr/lib/libc++.1.dylib"],
            rpaths=[BUILD_DIR],
        )
        (mod / "cover.png").write_bytes(b"\x89PNG\r\n\x1a\ncover")
        (mod / "banner.png").write_bytes(b"\x89PNG\r\n\x1a\nbanner")
        seed_dir = self.make_dir(
            "shader_seed_src",
            {
                "415608C3.xsh": "xsh-bytes",
                "415608C3.metal.xpso": "xpso-bytes",
                "README.txt": "ignored-file",
            },
        )

        result = self.packer.pack(
            base_ipa=self.make_base_ipa(),
            output=self.root / "bo2-unified.ipa",
            engine_dir=self.make_engine(),
            game_modules=[mod],
            shader_seed_dirs=[seed_dir],
        )
        self.assertIn("libgame_bo2.dylib", result.embedded)
        self.assertIn("libgame_bo2mp.dylib", result.embedded)
        self.assertEqual(result.shader_seeds, ["415608C3.metal.xpso", "415608C3.xsh"])

        app = self.unzip(result.output)
        self.assertEqual((app / "GameModules/bo2/cover.png").read_bytes(), b"\x89PNG\r\n\x1a\ncover")
        self.assertEqual((app / "GameModules/bo2/banner.png").read_bytes(), b"\x89PNG\r\n\x1a\nbanner")
        self.assertTrue((app / "Frameworks/libgame_bo2.dylib").is_file())
        self.assertTrue((app / "Frameworks/libgame_bo2mp.dylib").is_file())
        self.assertEqual(FakeTools._load(app / "Frameworks/libgame_bo2mp.dylib")["id"], "@rpath/libgame_bo2mp.dylib")
        self.assertEqual((app / "shader_seed/415608C3.xsh").read_text(), "xsh-bytes")
        self.assertEqual((app / "shader_seed/415608C3.metal.xpso").read_text(), "xpso-bytes")
        self.assertFalse((app / "shader_seed/README.txt").exists())

    def test_embeds_extra_companion_dylibs_in_game_dir(self):
        mod = self.make_module(game_id="halo3", titleId="4D5307E6")
        companion_names = [
            "libhalo3_bink.dylib",
            "libhalo3_havok.dylib",
            "libhalo3_live.dylib",
            "libhalo3_net.dylib",
        ]
        for cname in companion_names:
            macho(
                mod / cname,
                id=f"/build/games/halo3/{cname}",
                deps=["@rpath/librexbase.dylib", "/usr/lib/libc++.1.dylib"],
                rpaths=[BUILD_DIR],
            )
        # Ensure main game dylib can link against a companion dylib and get rewritten to @rpath.
        macho(
            mod / "libgame_halo3.dylib",
            id="/build/games/halo3/libgame_halo3.dylib",
            deps=[
                "@rpath/librexbase.dylib",
                "/build/games/halo3/libhalo3_bink.dylib",
                "/usr/lib/libc++.1.dylib",
            ],
            rpaths=[BUILD_DIR],
        )

        result = self.packer.pack(
            base_ipa=self.make_base_ipa(),
            output=self.root / "halo3.ipa",
            engine_dir=self.make_engine(),
            game_modules=[mod],
        )
        for cname in companion_names:
            self.assertIn(cname, result.embedded)

        app = self.unzip(result.output)
        for cname in companion_names:
            fw_path = app / "Frameworks" / cname
            self.assertTrue(fw_path.is_file())
            self.assertEqual(FakeTools._load(fw_path)["id"], f"@rpath/{cname}")
        game_facts = FakeTools._load(app / "Frameworks/libgame_halo3.dylib")
        self.assertIn("@rpath/libhalo3_bink.dylib", game_facts["deps"])

        packed = json.loads((app / "manifest.ios.json").read_text())
        self.assertEqual(packed["games"][0]["companionDylibs"], sorted(companion_names))

    def test_cli_reports_errors_without_traceback(self):
        code = pack.main(["--base-ipa", str(self.root / "missing.ipa"), "--output", str(self.root / "o.ipa")])
        self.assertEqual(code, 1)


def make_png(path: Path, width: int, height: int) -> Path:
    """A solid-color RGB PNG of the given size (no image libraries needed)."""
    import struct
    import zlib

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    raw = b"".join(b"\x00" + b"\x20\x80\xd0" * width for _ in range(height))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
    return path


class StandalonePackTests(PackerFixture):
    def pack_standalone(self, **kw):
        eng = self.make_engine()
        return self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "solo.ipa", engine_dir=eng,
                                game_modules=[self.make_module()], standalone=True, **kw)

    def info(self, result) -> dict:
        with (self.unzip(result.output) / "Info.plist").open("rb") as fh:
            return plistlib.load(fh)

    def test_standalone_rewrites_info_plist_with_defaults(self):
        result = self.pack_standalone()
        info = self.info(result)
        self.assertEqual(info["CFBundleIdentifier"], "io.metal360.game.454107d9")
        self.assertEqual(info["CFBundleDisplayName"], "Street Racer")
        self.assertEqual(info["CFBundleName"], "Street Racer")
        self.assertEqual(info["Metal360StandaloneTitleID"], "454107D9")
        self.assertEqual(info["CFBundleExecutable"], "Metal360Launcher")
        self.assertEqual(result.display_name, "Street Racer")
        # Engine + the one game only.
        self.assertEqual(result.embedded, ["libSDL3.0.dylib", "libgame_nfsmw.dylib", "librexbase.dylib", "librexkernel.dylib"])

    def test_standalone_custom_bundle_id_and_name(self):
        result = self.pack_standalone(bundle_id="com.example.racer", display_name="My Racer")
        info = self.info(result)
        self.assertEqual(info["CFBundleIdentifier"], "com.example.racer")
        self.assertEqual(info["CFBundleDisplayName"], "My Racer")
        self.assertEqual(info["Metal360StandaloneTitleID"], "454107D9")

    def test_multi_game_pack_has_no_standalone_keys(self):
        result = self.packer.pack(base_ipa=self.make_base_ipa(), output=self.root / "multi.ipa",
                                  engine_dir=self.make_engine(), game_modules=[self.make_module()])
        info = self.info(result)
        self.assertNotIn("Metal360StandaloneTitleID", info)
        self.assertEqual(info["CFBundleIdentifier"], "io.metal360.launcher")

    def test_standalone_needs_exactly_one_game_module(self):
        eng = self.make_engine()
        base = self.make_base_ipa()
        for modules in ([], [self.make_module("nfsmw"), self.make_module("bo2", "415608C3")]):
            with self.assertRaisesRegex(pack.PackError, "exactly one --game-module"):
                self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=eng,
                                 game_modules=modules, standalone=True)
        with self.assertRaisesRegex(pack.PackError, "need --standalone"):
            self.packer.pack(base_ipa=base, output=self.root / "x.ipa", engine_dir=eng,
                             game_modules=[self.make_module()], bundle_id="a.b")
        code = pack.main(["--standalone", "--base-ipa", str(base), "--engine-dylib-dir", str(eng),
                          "--output", str(self.root / "y.ipa")])
        self.assertEqual(code, 1)

    def test_embed_m360_is_stored_uncompressed(self):
        m360 = self.root / "454107D9.m360"
        payload = b"M360" + bytes(range(256)) * 4096   # compressible, so DEFLATE would shrink it
        m360.write_bytes(payload)
        result = self.pack_standalone(embed_m360=m360)
        with zipfile.ZipFile(result.output) as zf:
            entry = zf.getinfo("Payload/Metal360Launcher.app/GameData/454107D9.m360")
            self.assertEqual(entry.compress_type, zipfile.ZIP_STORED)
            self.assertEqual(entry.file_size, len(payload))
            self.assertEqual(zf.read(entry), payload)
            self.assertEqual(zf.getinfo("Payload/Metal360Launcher.app/Info.plist").compress_type, zipfile.ZIP_DEFLATED)

    def test_embed_m360_for_another_title_is_refused(self):
        other = self.root / "415608C3.m360"
        other.write_bytes(b"x")
        with self.assertRaisesRegex(pack.PackError, "is for title 415608C3"):
            self.pack_standalone(embed_m360=other)

    @unittest.skipUnless(shutil.which("sips"), "requires macOS sips")
    def test_icon_is_center_cropped_and_wired_into_info_plist(self):
        icon = make_png(self.root / "wide.png", 300, 200)
        result = self.pack_standalone(icon=icon)
        app = self.unzip(result.output)
        info = self.info(result)
        for key in ("CFBundleIcons", "CFBundleIcons~ipad"):
            files = info[key]["CFBundlePrimaryIcon"]["CFBundleIconFiles"]
            self.assertIn("GameIcon60x60", files)
            self.assertNotIn("CFBundleIconName", info[key]["CFBundlePrimaryIcon"])
        for name, pixels in (("GameIcon60x60@2x.png", 120), ("GameIcon60x60@3x.png", 180), ("GameIcon76x76.png", 76),
                             ("GameIcon76x76@2x.png", 152), ("GameIcon83.5x83.5@2x.png", 167)):
            out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(app / name)],
                                 capture_output=True, text=True).stdout
            self.assertIn(f"pixelWidth: {pixels}", out, name)
            self.assertIn(f"pixelHeight: {pixels}", out, name)
        subprocess.run(["plutil", "-lint", str(app / "Info.plist")], check=True, capture_output=True)

    @unittest.skipUnless(shutil.which("sips"), "requires macOS sips")
    def test_embed_m360_cover_becomes_the_icon_when_no_icon_is_given(self):
        from metal360 import m360
        game = self.make_dir("gamedir", {"default.xex": "XEX2"})
        cover = make_png(self.root / "cover.png", 64, 64)
        archive = self.root / "454107D9.m360"
        m360.pack_m360(archive, game_dir=game, cover=cover, title_id="454107D9", game_id="nfsmw",
                       display_name="Street Racer")
        info = self.info(self.pack_standalone(embed_m360=archive))
        self.assertIn("GameIcon60x60", info["CFBundleIcons"]["CFBundlePrimaryIcon"]["CFBundleIconFiles"])

    def test_unreadable_embedded_m360_still_packs_without_an_icon(self):
        junk = self.root / "x" / "454107D9.m360"
        junk.parent.mkdir()
        junk.write_bytes(b"not an m360")
        self.assertNotIn("CFBundleIcons", self.info(self.pack_standalone(embed_m360=junk)))

    def test_default_names(self):
        self.assertEqual(pack.safe_filename("Need/for: Speed?"), "Needfor Speed")
        self.assertEqual(pack.safe_filename("???"), "Metal360Game")
        self.assertEqual(pack.default_bundle_id("454107D9"), "io.metal360.game.454107d9")

def _iphoneos_sdk_available() -> bool:
    if sys.platform != "darwin" or not shutil.which("xcrun"):
        return False
    proc = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True, text=True)
    return proc.returncode == 0


@unittest.skipUnless(_iphoneos_sdk_available(), "requires Xcode with the iPhoneOS SDK")
class RealToolchainPackTests(PackerFixture):
    """Compiles tiny arm64-iphoneos Mach-Os (offline) and packs them with the real tools."""

    def clang(self, *args: str) -> None:
        subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios17.0", *args],
                       check=True, capture_output=True)

    def otool_L(self, path: Path) -> str:
        return subprocess.run(["xcrun", "otool", "-L", str(path)], check=True, capture_output=True, text=True).stdout

    def test_real_arm64_iphoneos_pack(self):
        src = self.root / "src"
        src.mkdir()
        (src / "base.c").write_text(
            "#include <stdint.h>\n"
            "void rex_touch_input_set(float a,float b,float c,float d,float e,float f,uint16_t g,uint8_t h){}\n"
            "void rex_touch_input_clear(void){}\n")
        (src / "game.c").write_text(
            "void rex_touch_input_clear(void);\n"
            "int rex_ios_run_title(int argc, char** argv){ rex_touch_input_clear(); return argc; }\n")
        (src / "main.c").write_text("int main(void){ return 0; }\n")

        build = self.root / "build" / "out"
        build.mkdir(parents=True)
        self.clang("-dynamiclib", str(src / "base.c"), "-o", str(build / "librexbase.dylib"),
                   "-install_name", str(build / "librexbase.dylib"), f"-Wl,-rpath,{build}")
        mod = self.root / "modules" / "nfsmw"
        mod.mkdir(parents=True)
        self.clang("-dynamiclib", str(src / "game.c"), "-o", str(mod / "libgame_nfsmw.dylib"),
                   "-install_name", str(mod / "libgame_nfsmw.dylib"), f"-L{build}", "-lrexbase")
        (mod / "GameModule.json").write_text(json.dumps({
            "id": "nfsmw", "displayName": "Street Racer", "titleId": "454107D9",
            "dylibName": "libgame_nfsmw.dylib"}))

        app = self.root / "base" / "Payload" / "Metal360Launcher.app"
        app.mkdir(parents=True)
        self.clang(str(src / "main.c"), "-o", str(app / "Metal360Launcher"), "-Wl,-rpath,@executable_path/Frameworks")
        with (app / "Info.plist").open("wb") as fh:
            plistlib.dump({"CFBundleExecutable": "Metal360Launcher"}, fh)
        ipa = self.root / "base.ipa"
        with zipfile.ZipFile(ipa, "w") as zf:
            for path in sorted((self.root / "base").rglob("*")):
                if path.is_file():
                    info = zipfile.ZipInfo(path.relative_to(self.root / "base").as_posix())
                    info.external_attr = (path.stat().st_mode & 0xFFFF) << 16
                    zf.writestr(info, path.read_bytes())

        packer = pack.Packer(log=lambda *_: None)
        result = packer.pack(base_ipa=ipa, output=self.root / "real.ipa", engine_dir=build,
                             game_modules=[mod])
        out = self.unzip(result.output)
        fw = out / "Frameworks"
        tools = pack.MachOTools()
        self.assertEqual(tools.install_name(fw / "librexbase.dylib"), "@rpath/librexbase.dylib")
        self.assertEqual(tools.deps(fw / "libgame_nfsmw.dylib")[0], "@rpath/librexbase.dylib")
        load_lines = self.otool_L(fw / "libgame_nfsmw.dylib").splitlines()[1:]  # line 0 echoes the path
        self.assertFalse([ln for ln in load_lines if str(self.root) in ln], load_lines)
        self.assertEqual(tools.rpaths(fw / "librexbase.dylib"), ["@loader_path"])
        self.assertEqual(tools.platform(fw / "libgame_nfsmw.dylib"), 2)
        self.assertIn("arm64", tools.archs(fw / "libgame_nfsmw.dylib"))

        # A macOS dylib is refused.
        mac = self.root / "mac"
        mac.mkdir()
        subprocess.run(["xcrun", "clang", "-target", "arm64-apple-macos14.0", "-dynamiclib", str(src / "base.c"),
                        "-o", str(mac / "librexbase.dylib")], check=True, capture_output=True)
        with self.assertRaisesRegex(pack.PackError, "not built for iphoneos"):
            packer.pack(base_ipa=ipa, output=self.root / "mac.ipa", engine_dir=mac, game_modules=[mod])


if __name__ == "__main__":
    unittest.main()
