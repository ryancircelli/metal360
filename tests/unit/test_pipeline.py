# SPDX-License-Identifier: 0BSD
"""Stage 6a/7/8 helpers on synthetic input: barrier rewrite, manifest, project templates, plist."""

import os
import tempfile
import unittest
from pathlib import Path

from metal360 import bundle
from metal360.analysis import run as analysis_run
from metal360.pipeline import apply, codegen, compile as compile_stage
from tests.fixtures import codegen_synth as synth


class Pipeline(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.tmp = Path(t.name)

    def test_rewrite_text_activates_only_listed_labels(self):
        text = ("DEFINE_REX_FUNC(sub_82000100) {\nloc_A:\nREX_GUEST_BARRIER();\nloc_B:\nREX_GUEST_BARRIER();\n}\n"
                "DEFINE_REX_FUNC(sub_82000200) {\nREX_GUEST_BARRIER();\n}\n")
        new, n = apply.rewrite_text(text, {0x82000100: {"loc_B"}})
        self.assertEqual(n, 1)
        self.assertEqual(new.count("REX_GUEST_BARRIER_ACTIVE();"), 1)
        self.assertEqual(new.count("loc_B:\n\tREX_GUEST_BARRIER_ACTIVE();"), 1)

    def test_apply_is_idempotent(self):
        d = synth.write_tree(self.tmp / "cg")
        analysis_run.analyse(d, self.tmp / "an", jobs=1)
        first = apply.apply(d, self.tmp / "an")
        self.assertGreaterEqual(first, 1)
        src = d / "game_recomp.0.cpp"
        once = src.read_text()
        self.assertEqual(apply.apply(d, self.tmp / "an"), first)
        self.assertEqual(src.read_text(), once)
        # the code generator rewriting the sources after an apply must not leave them without barriers
        src.write_text(once.replace("\tREX_GUEST_BARRIER_ACTIVE();\n", ""))
        self.assertEqual(apply.apply(d, self.tmp / "an"), first)
        self.assertEqual(src.read_text(), once)

    def test_setjmp_toml_from_derivation(self):
        from metal360.pipeline import stages
        an = self.tmp / "an"; an.mkdir()
        (an / "setjmp.json").write_text('{"status": "derived", "data": {"setjmp": "0x82918CA0", "longjmp": "0x82919E50"}}')
        import tomllib
        self.assertEqual(tomllib.loads(stages._setjmp_toml(an)), {"setjmp_address": 0x82918CA0, "longjmp_address": 0x82919E50})
        (an / "setjmp.json").write_text('{"status": "derived", "data": {"setjmp": null, "longjmp": null}}')
        self.assertIsNone(stages._setjmp_toml(an))

    def test_physalias_toml_from_derivation(self):
        from metal360.pipeline import stages
        an = self.tmp / "an"; an.mkdir()
        import tomllib
        (an / "physalias.json").write_text('{"status": "derived", "data": {"compares": 4, "needed": true}}')
        self.assertEqual(tomllib.loads(stages._physalias_toml(an)), {"no_phys_alias": False})
        (an / "physalias.json").write_text('{"status": "derived", "data": {"compares": 0, "needed": false}}')
        self.assertIsNone(stages._physalias_toml(an))

    def test_barrier_step_follows_the_build_codegen(self):
        step = compile_stage.barrier_step(Path("/g"), Path("/a"), False)
        self.assertIn('out/default/codegen.build.stamp" APPEND', step)
        self.assertIn('-m metal360.pipeline.apply "/g" "/a"', step)
        self.assertEqual(compile_stage.barrier_step(Path("/g"), Path("/a"), True), "")

    def test_check_names_lost_module_barriers_and_unrouted_setjmp(self):
        from metal360.pipeline import apply
        gen = self.tmp / "codegen" / "out" / "default"
        mod = gen / "Facade_dll"
        mod.mkdir(parents=True)
        src = "DEFINE_REX_FUNC(sub_82000000) {\nloc_82000010:\n\tREX_GUEST_BARRIER();\n}\n"
        (gen / "g_recomp.0.cpp").write_text(src)
        (mod / "g_recomp.0.cpp").write_text(src)
        an = self.tmp / "analysis"
        barriers = '{"status": "derived", "data": {"sites": [{"function": "0x82000000", "label": "loc_82000010"}]}}'
        none = '{"status": "derived", "data": {"setjmp": null}}'
        for d in (an, an / "modules" / "Facade_dll"):
            d.mkdir(parents=True, exist_ok=True)
            (d / "barriers.json").write_text(barriers)
            (d / "setjmp.json").write_text(none)
        apply.apply(gen, an)
        self.assertEqual(apply.check(gen, an), ["module Facade_dll: 1 of 1 derived compiler barriers are not active"])
        apply.apply(mod, an / "modules" / "Facade_dll")
        self.assertEqual(apply.check(gen, an), [])
        (an / "modules" / "Facade_dll" / "setjmp.json").write_text('{"status": "derived", "data": {"setjmp": "0x82000100"}}')
        self.assertEqual(apply.check(gen, an), ["module Facade_dll: derived setjmp 0x82000100 is not routed"])
        (self.tmp / "codegen" / "Facade_dll-setjmp.toml").write_text("setjmp_address = 0x82000100\n")
        self.assertEqual(apply.check(gen, an), [])
        self.assertIn(f'apply "{mod}" "{an / "modules" / "Facade_dll"}"', compile_stage.barrier_step(gen, an, False))

    def test_module_setjmp_is_included(self):
        work = self.tmp / "w"
        (work / "data" / "game").mkdir(parents=True)
        (work / "data" / "game" / "f.xex").write_bytes(b"x")
        (work / "codegen").mkdir()
        (work / "codegen" / "f_xex-setjmp.toml").write_text("")
        import hashlib
        from unittest import mock
        seen = {}
        def fake_render(*a, modules=None, **k):
            seen["modules"] = modules
            return ""
        with mock.patch.object(codegen, "render_manifest", fake_render), \
             mock.patch.object(codegen.subprocess, "run", side_effect=RuntimeError("stop")):
            with self.assertRaises(RuntimeError):
                codegen.run(work, "g", "default.xex", None, Path("/r"), self.tmp / "log",
                            modules=[{"file": "f.xex", "sha256": hashlib.sha256(b"x").hexdigest()}])
        self.assertEqual(seen["modules"][0]["includes"], ["f_xex-setjmp.toml"])

    def test_dll_setjmp_regeneration_keeps_patches(self):
        from types import SimpleNamespace
        from unittest.mock import patch
        from metal360.pipeline import stages

        work = self.tmp
        gen = work / "codegen" / "out"
        dll = gen / "Title_dll"
        dll.mkdir(parents=True)
        patches = [work / "patches"]
        binary = work / "game"

        def analyse(source, destination, **kwargs):
            destination.mkdir(parents=True, exist_ok=True)
            (destination / "gaps.json").write_text('{"status": "missing"}')
            if source == dll:
                (destination / "setjmp.json").write_text(
                    '{"status": "derived", "data": {"setjmp": "0x82000000", "longjmp": "0x82001000"}}'
                )

        with patch.object(codegen, "run", return_value=gen) as generate, \
             patch.object(stages.analysis_run, "analyse", side_effect=analyse), \
             patch.object(apply, "module_dirs", return_value=[dll]), \
             patch.object(compile_stage, "write_project"), \
             patch.object(compile_stage, "build", return_value=binary):
            self.assertEqual(stages._build_binary(
                SimpleNamespace(patches=patches), work, "game", "default.xex", None, [{}],
                work / "rexglue", work / "sdk", work / "log", "Game", True, None, "", 2, 1,
            ), binary)
        self.assertEqual(generate.call_count, 2)
        self.assertTrue(generate.call_args.kwargs["ignore_stamp"])
        self.assertEqual([call.kwargs.get("patches") for call in generate.call_args_list],
                         [patches, patches])

    def test_game_manifest_uses_gpu_driver_cvar(self):
        m = compile_stage.game_manifest("nfsmw", "default.xex", None, {"gpu_plugin": "metal"})
        self.assertIn('"gpu.driver" = "metal"', m)
        m_default = compile_stage.game_manifest("halo3", "default.xex", None, None)
        self.assertIn('"gpu.driver" = "metal"', m_default)

    def test_game_manifest_gives_every_game_the_general_defaults_and_guide_page(self):
        import tomllib
        m = tomllib.loads(compile_stage.game_manifest("halo3", "default.xex", None, None))
        self.assertEqual((m["defaults"]["fullscreen"], m["defaults"]["input_remember_slots"]), (False, True))
        page, = m["guide"]["pages"]
        self.assertEqual([r["cvar"] for r in page["settings"]],
                         ["ui.show_fps", "gpu.frame_limit", "gpu.metal.resolve_read_watch", "hid.remember_slots"])

    def test_game_manifest_general_page_skips_rows_a_package_already_shows(self):
        import tomllib
        g = {"pages": [{"title": "T", "settings": [{"label": "AE", "cvar": "gpu.metal.resolve_read_watch", "type": "toggle"}]}]}
        m = tomllib.loads(compile_stage.game_manifest("nfsmw", "default.xex", None, {"cvars": {"fullscreen": True}}, None, g))
        self.assertEqual([p["title"] for p in m["guide"]["pages"]], ["T", "General"])
        self.assertNotIn("gpu.metal.resolve_read_watch", [r["cvar"] for r in m["guide"]["pages"][1]["settings"]])
        self.assertTrue(m["defaults"]["fullscreen"])

    def test_game_manifest_lists_launch_modules(self):
        t = compile_stage.game_manifest("bo1", "default.xex", ["41560855"], None, [("default_mp.xex", "bo1_mp")])
        self.assertIn('[[launch_modules]]\nfile = "default_mp.xex"\nbinary = "bo1_mp"', t)
        self.assertNotIn("launch_modules", compile_stage.game_manifest("bo1", "default.xex", None, None))
        g = {"pages": [{"title": "T", "settings": [{"label": "L", "cvar": "a.b", "type": "choice",
                                                     "choices": ["x 1", "x 0"], "labels": ["On", "Off"]}]}]}
        self.assertIn('labels = ["On", "Off"]', compile_stage.game_manifest("fh1", "default.xex", None, None, None, g))
        guest = {"variables": [{"name": "fov", "type": "f32", "pointer": 16, "address": 24, "module_hash": "0123456789ABCDEF"}]}
        text = compile_stage.game_manifest("bo2", "default.xex", None, None, None, None, guest)
        self.assertIn('[[guest.variables]]\nname = "fov"\ntype = "f32"\naddress = 24\npointer = 16\nmodule_hash = "0123456789ABCDEF"', text)
        import tomllib
        self.assertEqual(tomllib.loads(t)["launch_modules"], [{"file": "default_mp.xex", "binary": "bo1_mp"}])

    def test_manifest(self):
        t = codegen.render_manifest("game", "/data/default.xex", "out", ["overrides.toml"],
                                    modules=[{"file": "/data/facade.xex", "guest_path": "facade.xex",
                                              "sha256": "a" * 64}])
        self.assertIn('name = "game"', t)
        self.assertIn('includes = ["overrides.toml"]', t)
        self.assertIn('[[modules]]\nguest_path = "facade.xex"\nfile_path = "/data/facade.xex"', t)
        self.assertIn('out_directory_path = "out/facade"', t)
        # DLL/extra modules must NOT inherit the main executable's overrides.toml unless explicitly listed.
        import tomllib
        parsed = tomllib.loads(t)
        self.assertEqual(parsed["entrypoint"]["includes"], ["overrides.toml"])
        self.assertEqual(parsed["modules"][0]["includes"], [])

    def test_manifest_patches_dir_and_patch_files(self):
        t = codegen.render_manifest("game", "d.xex", "out", [], patches_dir="patches")
        self.assertIn('[entrypoint]\nfile_path = "d.xex"\nout_directory_path = "out"\npatches_dir = "patches"\n', t)
        self.assertNotIn("patches_dir", codegen.render_manifest("game", "d.xex", "out", []))
        with tempfile.TemporaryDirectory() as d:
            for n in ("415608C3 - Cheats.patch.toml", "readme.md", "x.patch.toml"):
                (Path(d) / n).write_text("")
            self.assertEqual([f.name for f in codegen.patch_files([Path(d)])], ["415608C3 - Cheats.patch.toml"])

    def test_project_templates(self):
        cg = self.tmp / "cg"
        proj = self.tmp / "proj"
        compile_stage.write_project(proj, "game", "default.xex", cg, Path("/sdk"), None, False, None)
        cm = (proj / "CMakeLists.txt").read_text()
        self.assertIn("rexglue_setup_target(game)", cm)
        self.assertNotIn("@", cm)
        self.assertIn('set(REXSDK_DIR "/sdk" CACHE PATH "Path to the rexglue-sdk source tree" FORCE)', cm)  # reused build dirs follow the pin
        self.assertIn('_type STREQUAL "SHARED_LIBRARY"', cm)  # DLL module targets get the barrier header too (FH1, MW2012)
        self.assertIn("game_pch.h", (proj / "game_guest_memory.h").read_text())
        main = (proj / "src/main.cpp").read_text()
        self.assertNotIn("@", main)
        self.assertIn("void rex::RegisterGame(rex::GameApi& api)", main)
        self.assertIn("rex::UseGameManifest(api, kGameManifest", main)
        self.assertNotIn("RegisterPackage", main)
        native = self.tmp / "native"
        (native / "src").mkdir(parents=True)
        (native / "CMakeLists.txt").write_text("")
        proj2 = self.tmp / "proj2"
        compile_stage.write_project(proj2, "game", "default.xex", cg, Path("/sdk"), None, False, native)
        main2 = (proj2 / "src/main.cpp").read_text()
        self.assertIn("void RegisterPackage(rex::GameApi& api);", main2)
        self.assertIn("  metal360::RegisterPackage(api);", main2)
        self.assertEqual(main2.count("void rex::RegisterGame"), 1)
        cwd = os.getcwd()
        os.chdir(self.tmp)   # a relative package dir must still reach CMake as an absolute path
        try:
            compile_stage.write_project(self.tmp / "proj3", "game", "default.xex", cg, Path("/sdk"), None, False, Path("native"))
        finally:
            os.chdir(cwd)
        self.assertIn(f'add_subdirectory("{native.resolve()}" native)', (self.tmp / "proj3/CMakeLists.txt").read_text())

    def test_lto_flag_only_when_optimised(self):
        d = synth.write_tree(self.tmp / "cg")
        analysis_run.analyse(d, self.tmp / "an", jobs=1)
        self.assertEqual(compile_stage.derived_flags(self.tmp / "an", False), ";-flto=thin")
        self.assertEqual(compile_stage.derived_flags(self.tmp / "an", True), "")

    def test_info_plist(self):
        spec = bundle.PackSpec(out=self.tmp / "A.app", name="A Game", game_id="agame", build_dir=self.tmp,
                               bundle_id="io.example.agame", microphone="mic")
        p = bundle.info_plist(spec, True)
        self.assertEqual(p["Metal360Game"], "agame")
        self.assertEqual(p["Metal360DataEnv"], "AGAME_DATA")
        self.assertEqual(p["CFBundleIconFile"], "AppIcon")
        self.assertEqual(p["NSMicrophoneUsageDescription"], "mic")
        self.assertEqual(p["Metal360SupportName"], "agame")
        spec.support_name = "agame-360"
        self.assertEqual(bundle.info_plist(spec, False)["Metal360SupportName"], "agame-360")

    def test_strip_appledouble(self):
        app = self.tmp / "A.app" / "Contents" / "MacOS"
        app.mkdir(parents=True)
        for n in ("._agame", "agame", ".hidden"):
            (app / n).write_text("x")
        bundle.strip_appledouble(self.tmp / "A.app")
        self.assertEqual(sorted(p.name for p in app.iterdir()), [".hidden", "agame"])

    def test_ccache_cmake_args_auto_inject_and_opt_out(self):
        from metal360.pipeline import hostbuild

        want = ["-DCMAKE_C_COMPILER_LAUNCHER=ccache", "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"]
        self.assertEqual(hostbuild.ccache_cmake_args([], env={}, which=lambda _: "/opt/homebrew/bin/ccache"), want)
        self.assertEqual(hostbuild.ccache_cmake_args([], env={"METAL360_NO_CCACHE": "1"}, which=lambda _: "/usr/bin/ccache"), [])
        self.assertEqual(hostbuild.ccache_cmake_args([], env={"CMAKE_C_COMPILER_LAUNCHER": "sccache"}, which=lambda _: "/usr/bin/ccache"), [])
        self.assertEqual(hostbuild.ccache_cmake_args([], env={"CMAKE_CXX_COMPILER_LAUNCHER": "sccache"}, which=lambda _: "/usr/bin/ccache"), [])
        self.assertEqual(
            hostbuild.ccache_cmake_args(["-DCMAKE_C_COMPILER_LAUNCHER=sccache"], env={}, which=lambda _: "/usr/bin/ccache"),
            [],
        )
        self.assertEqual(
            hostbuild.ccache_cmake_args(["-DCMAKE_CXX_COMPILER_LAUNCHER=sccache"], env={}, which=lambda _: "/usr/bin/ccache"),
            [],
        )
        self.assertEqual(hostbuild.ccache_cmake_args([], env={}, which=lambda _: None), [])

    def test_compile_and_hostbuild_pass_ccache_to_cmake(self):
        from types import SimpleNamespace
        from unittest import mock
        from metal360.pipeline import hostbuild

        proj = self.tmp / "proj"
        proj.mkdir()
        bdir = self.tmp / "build"
        bdir.mkdir()
        (bdir / "bo2").write_bytes(b"exe")
        seen_compile = []

        def fake_compile_run(cmd, **kw):
            seen_compile.append(cmd)
            return SimpleNamespace(returncode=0)

        with mock.patch.dict(os.environ, {}, clear=False), \
             mock.patch.object(hostbuild, "buildq_path", return_value=None), \
             mock.patch.object(hostbuild.shutil, "which", return_value="/opt/homebrew/bin/ccache"), \
             mock.patch.object(compile_stage.subprocess, "run", side_effect=fake_compile_run):
            os.environ.pop("METAL360_NO_CCACHE", None)
            os.environ.pop("CMAKE_C_COMPILER_LAUNCHER", None)
            os.environ.pop("CMAKE_CXX_COMPILER_LAUNCHER", None)
            compile_stage.build(proj, bdir, "bo2", None, self.tmp / "build.log")

        self.assertIn("-DCMAKE_C_COMPILER_LAUNCHER=ccache", seen_compile[0])
        self.assertIn("-DCMAKE_CXX_COMPILER_LAUNCHER=ccache", seen_compile[0])

        sdk = self.tmp / "sdk"
        sdk.mkdir()
        cache = self.tmp / "cache"
        seen_host = []

        def fake_host_run(cmd, **kw):
            seen_host.append(cmd)
            if "--target" in cmd:
                exe = cache / "codegen" / "deadbeef" / "build" / "rexglue"
                exe.parent.mkdir(parents=True, exist_ok=True)
                exe.write_bytes(b"#!/bin/sh\n")
                exe.chmod(0o755)
            return SimpleNamespace(returncode=0)

        with mock.patch.object(hostbuild, "buildq_path", return_value=None), \
             mock.patch.object(hostbuild.shutil, "which", return_value="/opt/homebrew/bin/ccache"):
            hostbuild.build(sdk, "deadbeef", cache, run=fake_host_run)

        self.assertIn("-DCMAKE_C_COMPILER_LAUNCHER=ccache", seen_host[0])
        self.assertIn("-DCMAKE_CXX_COMPILER_LAUNCHER=ccache", seen_host[0])

    def test_quiet_mode_detection_and_build_wrapping(self):
        from types import SimpleNamespace
        from unittest import mock
        from metal360.pipeline import hostbuild

        flag = self.tmp / "quiet"
        self.assertFalse(hostbuild.is_quiet_mode(env={}, flag_path=flag))
        self.assertTrue(hostbuild.is_quiet_mode(env={"METAL360_QUIET": "1"}, flag_path=flag))
        flag.write_text("", encoding="utf-8")
        self.assertTrue(hostbuild.is_quiet_mode(env={}, flag_path=flag))
        # METAL360_QUIET=0 overrides the flag file.
        self.assertFalse(hostbuild.is_quiet_mode(env={"METAL360_QUIET": "0"}, flag_path=flag))

        cmd, run_env = hostbuild.quiet_build_exec(["cmake", "--build", "B"], env={}, flag_path=flag)
        self.assertEqual(cmd[:3], ["/usr/bin/taskpolicy", "-c", "background"])
        self.assertNotIn("-b", cmd)
        self.assertEqual(run_env["CMAKE_BUILD_PARALLEL_LEVEL"], "4")
        self.assertEqual(hostbuild.quiet_build_jobs(None, env={}, flag_path=flag), 4)
        self.assertEqual(hostbuild.quiet_build_jobs(16, env={}, flag_path=flag), 4)
        self.assertEqual(hostbuild.quiet_build_jobs(2, env={}, flag_path=flag), 2)

        # Explicit CMAKE_BUILD_PARALLEL_LEVEL is preserved.
        _, run_env_custom = hostbuild.quiet_build_exec(
            ["cmake", "--build", "B"], env={"CMAKE_BUILD_PARALLEL_LEVEL": "6"}, flag_path=flag
        )
        self.assertEqual(run_env_custom["CMAKE_BUILD_PARALLEL_LEVEL"], "6")
        self.assertEqual(hostbuild.quiet_build_jobs(8, env={"CMAKE_BUILD_PARALLEL_LEVEL": "6"}, flag_path=flag), 8)

        # compile.build wraps in taskpolicy -c background and caps -j 4 when quiet mode is active.
        proj = self.tmp / "proj_q"
        proj.mkdir()
        bdir = self.tmp / "build_q"
        bdir.mkdir()
        (bdir / "bo2").write_bytes(b"exe")
        seen = []

        def fake_run(c, **kw):
            seen.append((c, kw.get("env")))
            return SimpleNamespace(returncode=0)

        with mock.patch.dict(os.environ, {"METAL360_QUIET": "1"}, clear=False), \
             mock.patch.object(hostbuild, "buildq_path", return_value=None), \
             mock.patch.object(hostbuild.shutil, "which", return_value=None), \
             mock.patch.object(compile_stage.subprocess, "run", side_effect=fake_run):
            os.environ.pop("CMAKE_BUILD_PARALLEL_LEVEL", None)
            compile_stage.build(proj, bdir, "bo2", 12, self.tmp / "build_q.log")

        self.assertEqual(seen[0][0][:3], ["/usr/bin/taskpolicy", "-c", "background"])
        self.assertEqual(seen[1][0][:3], ["/usr/bin/taskpolicy", "-c", "background"])
        self.assertIn("-j", seen[1][0])
        self.assertEqual(seen[1][0][seen[1][0].index("-j") + 1], "4")
        self.assertEqual(seen[1][1]["CMAKE_BUILD_PARALLEL_LEVEL"], "4")


if __name__ == "__main__":
    unittest.main()
