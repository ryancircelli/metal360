# SPDX-License-Identifier: 0BSD
"""Stage 7: render the CMake project from cmake/ templates, configure and build with the derived settings."""

from __future__ import annotations

import sys
import json
import subprocess
from pathlib import Path

from ..errors import Exit, Metal360Error

CORE_INCLUDE = Path(__file__).resolve().parents[3] / "include"
TEMPLATES = Path(__file__).resolve().parents[3] / "cmake"
ACTIVE_BARRIER = '#define REX_GUEST_BARRIER_ACTIVE() __asm__ volatile("" ::: "memory")'


def render(template: str, values: dict[str, str]) -> str:
    for k, v in values.items():
        template = template.replace(f"@{k}@", v)
    return template


def derived_flags(analysis_dir: Path | None, unoptimised: bool) -> str:
    """Compiler flags earned by derivations (none when unoptimised or the LTO partition is missing)."""
    if unoptimised or analysis_dir is None:
        return ""
    p = analysis_dir / "lto.json"
    if p.is_file() and json.loads(p.read_text(encoding="utf-8"))["status"] == "derived":
        return ";-flto=thin"
    return ""


def _toml_value(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    return json.dumps(str(v))


# Every game starts windowed and keeps a pad's player slot when it reconnects; a package's [runtime.cvars] and the
# player's own settings win over these.
DEFAULT_CVARS = {"fullscreen": False, "input_remember_slots": True}

# Guide rows every game gets (the engine's own Display page already has Full Screen and Vertical Sync). A package
# row on the same cvar replaces the row here.
GENERIC_GUIDE_ROWS = [
    {"label": "FPS Counter", "cvar": "ui.show_fps", "type": "toggle", "description": "Frame rate in the top-left corner."},
    {"label": "FPS Cap", "cvar": "gpu.frame_limit", "type": "choice", "choices": ["0", "30", "60"],
     "labels": ["None", "30 FPS", "60 FPS"], "description": "Most frames per second the game presents."},
    {"label": "Auto Exposure", "cvar": "gpu.metal.resolve_read_watch", "type": "toggle",
     "description": "Reads GPU resolve data when the game asks for it, keeping exposure and thumbnails current."},
    {"label": "Remember Controllers", "cvar": "hid.remember_slots", "type": "toggle",
     "description": "A controller that drops out gets its player back when it comes back on."},
]


def with_generic_guide(guide: dict | None) -> dict:
    """The package's Guide pages, then a General page with the rows above that the package does not already show."""
    pages = list((guide or {}).get("pages", []))
    used = {row.get("cvar") for page in pages for row in page.get("settings", [])}
    rows = [r for r in GENERIC_GUIDE_ROWS if r["cvar"] not in used]
    if rows:
        pages.append({"title": "General", "description": "Frame rate, exposure and controller options.", "settings": rows})
    return {**(guide or {}), "pages": pages}


def game_manifest(game_id: str, executable: str, title_ids, runtime: dict | None,
                  launch_modules: list[tuple[str, str]] | None = None,
                  guide: dict | None = None, guest: dict | None = None) -> str:
    """The SDK title manifest (rex/game_info.h) from a package's [runtime]: gpu_plugin and [runtime.cvars]
    become [defaults], [runtime.renderer] becomes [renderer.settings]."""
    runtime = runtime or {}
    lines = ["[game]", f"name = {json.dumps(game_id)}"]
    if title_ids:
        lines.append("title_ids = [" + ", ".join(json.dumps(t) for t in title_ids) + "]")
    executable_path = json.dumps('game:\\' + executable)
    lines.append(f"executable = {executable_path}")
    for file, binary in launch_modules or []:
        lines += ["", "[[launch_modules]]", f"file = {json.dumps(file)}", f"binary = {json.dumps(binary)}"]
    defaults = {"gpu.driver": runtime.get("gpu_plugin") or "metal", **DEFAULT_CVARS}  # v0.11 cvar name
    defaults.update(runtime.get("cvars", {}))
    if defaults:
        lines += ["", "[defaults]"] + [f"{json.dumps(k) if '.' in k else k} = {_toml_value(v)}" for k, v in sorted(defaults.items())]
    renderer = runtime.get("renderer", {})
    if renderer:
        lines += ["", "[renderer.settings]"] + [f"{k} = {_toml_value(v)}" for k, v in sorted(renderer.items())]
    for page in with_generic_guide(guide)["pages"]:
        lines += ["", "[[guide.pages]]", f"title = {json.dumps(page['title'])}"]
        if page.get("description"):
            lines.append(f"description = {json.dumps(page['description'])}")
        if page.get("type"):
            lines.append(f"type = {json.dumps(page['type'])}")
        if page.get("source"):
            lines.append(f"source = {json.dumps(page['source'])}")
        for row in page.get("settings", []):
            lines += ["", "[[guide.pages.settings]]", f"label = {json.dumps(row['label'])}",
                      f"type = {json.dumps(row['type'])}"]
            if row.get("cvar"):
                lines.append(f"cvar = {json.dumps(row['cvar'])}")
            if row.get("command"):
                lines.append(f"command = {json.dumps(row['command'])}")
            if row.get("presets"):
                lines.append("presets = [" + ", ".join(
                    "{ " + ", ".join(f"{json.dumps(k)} = {json.dumps(v)}" for k, v in p.items()) + " }"
                    for p in row["presets"]) + "]")
            if row.get("choices"):
                lines.append("choices = [" + ", ".join(json.dumps(v) for v in row["choices"]) + "]")
            if row.get("labels"):
                lines.append("labels = [" + ", ".join(json.dumps(v) for v in row["labels"]) + "]")
            if row.get("description"):
                lines.append(f"description = {json.dumps(row['description'])}")
    for var in (guest or {}).get("variables", []):
        lines += ["", "[[guest.variables]]", f"name = {json.dumps(var['name'])}", f"type = {json.dumps(var['type'])}",
                  f"address = {var['address']}"]
        if "pointer" in var:
            lines.append(f"pointer = {var['pointer']}")
        if var.get("module_hash"):
            lines.append(f"module_hash = {json.dumps(var['module_hash'])}")
        if var.get("description"):
            lines.append(f"description = {json.dumps(var['description'])}")
    return "\n".join(lines) + "\n"


def barrier_step(codegen_dir: Path, analysis_dir: Path | None, unoptimised: bool) -> str:
    """CMake lines re-applying the derived barriers every time the build's own codegen step rewrites the sources
    (it runs again inside the build, after stage 6b applied them, and every metal360 app shipped with none)."""
    if unoptimised or analysis_dir is None:
        return ""
    from .apply import module_dirs
    src = Path(__file__).resolve().parents[2]
    pairs = [(codegen_dir, analysis_dir)] + [(m, analysis_dir / "modules" / m.name) for m in module_dirs(codegen_dir)]
    return (f'add_custom_command(OUTPUT "${{CMAKE_CURRENT_SOURCE_DIR}}/out/default/codegen.build.stamp" APPEND\n'
            + "".join(f'    COMMAND "${{CMAKE_COMMAND}}" -E env "PYTHONPATH={src}" "{sys.executable}" -m metal360.pipeline.apply '
                      f'"{gen}" "{an}"\n' for gen, an in pairs)
            + ')\n')


def write_project(project: Path, game_id: str, executable: str, codegen_dir: Path, sdk_dir: Path,
                  analysis_dir: Path | None, unoptimised: bool, native_dir: Path | None,
                  templates: Path = TEMPLATES, manifest_text: str | None = None, game_api: int = 2,
                  ios: bool = False) -> None:
    """Renders the CMake project. `ios`: libgame_<id>.dylib (REX_TITLE_DYLIB entry) instead of the Mac executable."""
    (project / "src").mkdir(parents=True, exist_ok=True)
    native = ""
    target = f"game_{game_id}" if ios else game_id
    if native_dir is not None and (native_dir / "CMakeLists.txt").is_file():
        native = (f'set(METAL360_GAME_TARGET {target})\n'
                  f'target_compile_definitions({target} PRIVATE METAL360_SDK_GAME_API={game_api})\n'
                  f'target_include_directories({target} PRIVATE "{CORE_INCLUDE}")\n'
                  f'add_subdirectory("{native_dir.resolve()}" native)\n')
    values = {
        "GAME_ID": game_id, "SDK_DIR": str(sdk_dir), "CODEGEN_DIR": str(codegen_dir),
        "BARRIER_STEP": barrier_step(codegen_dir, analysis_dir, unoptimised),
        "NATIVE_BLOCK": native, "DERIVED_FLAGS": derived_flags(analysis_dir, unoptimised),
        "ACTIVE_BARRIER": ACTIVE_BARRIER, "EXECUTABLE": executable, "INIT_HEADER": f"{game_id}_init.h",
        "GAME_MANIFEST": manifest_text or game_manifest(game_id, executable, None, None),
        "PACKAGE_DECL": "\nnamespace metal360 {\nvoid RegisterPackage(rex::GameApi& api);\n}  // namespace metal360\n" if native else "",
        "REGISTER_CALL": "  metal360::RegisterPackage(api);\n" if native else "",
    }
    for src, dst in (("CMakeLists.ios.txt.in" if ios else "CMakeLists.txt.in", "CMakeLists.txt"),
                     ("guest_memory.h.in", f"{game_id}_guest_memory.h"), ("main.cpp.in", "src/main.cpp")):
        text = render((templates / src).read_text(encoding="utf-8"), values)
        if ios and dst == "src/main.cpp":
            text = _ios_entry(text, game_id)
        (project / dst).write_text(text, encoding="utf-8")
    # The init header is found relative to the generated tree.
    main = project / "src/main.cpp"
    main.write_text(main.read_text().replace(f'"{game_id}_init.h"', f'"{codegen_dir}/{game_id}_init.h"'))


IOS_DEPLOYMENT_TARGET = "17.0"


def _ios_entry(main_cpp: str, game_id: str) -> str:
    """The launcher dlopens the game and calls rex_ios_run_title: REX_TITLE_DYLIB replaces REX_GAME_APP's main().
    Keep rex::RegisterGame visibly exported under -fvisibility=hidden for the RTLD_LOCAL registrar bridge."""
    app = f'REX_GAME_APP("{game_id}", kPPCImageConfig)'
    if app not in main_cpp:
        raise Metal360Error(f"Generated main.cpp for {game_id} has no REX_GAME_APP entry to convert for iOS.", Exit.INTERNAL)
    reg = "void rex::RegisterGame(rex::GameApi& api)"
    if reg in main_cpp and f'__attribute__((visibility("default"))) {reg}' not in main_cpp:
        main_cpp = main_cpp.replace(reg, f'__attribute__((visibility("default"))) {reg}', 1)
    entry = (f'namespace {{\nclass ReXGameApp final : public ::rex::GameApp {{\n public:\n'
             f'  ReXGameApp() : ::rex::GameApp("{game_id}", kPPCImageConfig) {{}}\n}};\n}}  // namespace\n\n'
             f'#include <rex/app/title_app.h>\nREX_TITLE_DYLIB(ReXGameApp)')
    return main_cpp.replace(app, entry)


def ios_configure_args(project: Path, build_dir: Path, sdk_root: str) -> list[str]:
    """cmake arguments for an arm64-iphoneos build of the engine runtime plus the game dylib."""
    return ["cmake", "-S", str(project), "-B", str(build_dir), "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_SYSTEM_NAME=iOS", f"-DCMAKE_OSX_SYSROOT={sdk_root}", "-DCMAKE_OSX_ARCHITECTURES=arm64",
            f"-DCMAKE_OSX_DEPLOYMENT_TARGET={IOS_DEPLOYMENT_TARGET}", "-DREX_PLATFORM_IOS=1",
            "-DREXGLUE_BUILD_HOST_TOOLS=OFF", "-DREXGLUE_GPU_VULKAN=OFF", "-DREX_METAL_NO_CONVERTER=1",
            "-DREXGLUE_USE_VULKAN=OFF", "-DREXGLUE_USE_METAL=ON"]


def build_ios(project: Path, build_dir: Path, game_id: str, sdk_root: str, jobs: int | None, log_path: Path) -> Path:
    """Configures and builds libgame_<id>.dylib (and the engine dylibs beside it); exit 7 on failure."""
    log_path.parent.mkdir(parents=True, exist_ok=True)
    cfg = ios_configure_args(project, build_dir, sdk_root)
    bld = ["cmake", "--build", str(build_dir), "--target", f"game_{game_id}"] + (["-j", str(jobs)] if jobs else [])
    with open(log_path, "ab") as log:
        for cmd in (cfg, bld):
            r = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT)
            if r.returncode != 0:
                raise Metal360Error(f"Compiling {game_id} for iOS failed ({cmd[0]} {cmd[1]} exit {r.returncode}); "
                                    f"see {log_path}.", Exit.BUILD)
    dylib = build_dir / "game-out" / f"libgame_{game_id}.dylib"
    if not dylib.is_file():
        raise Metal360Error(f"Compiling {game_id} for iOS produced no {dylib.name} at {dylib}; see {log_path}.", Exit.BUILD)
    return dylib


def build(project: Path, build_dir: Path, game_id: str, jobs: int | None, log_path: Path) -> Path:
    """Configures and builds; exit 7 on failure. The build is the long step: callers background it."""
    log_path.parent.mkdir(parents=True, exist_ok=True)
    cfg = ["cmake", "-S", str(project), "-B", str(build_dir), "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
           "-DCMAKE_C_COMPILER=clang", "-DCMAKE_CXX_COMPILER=clang++", "-DCMAKE_OSX_ARCHITECTURES=arm64",
           "-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0", "-DREXGLUE_BUILD_HOST_TOOLS=OFF", "-DREXGLUE_USE_VULKAN=ON",
           "-DREXGLUE_USE_METAL=ON"]
    # Queue the actual CMake commands so buildq can inject the shared cache
    # on configure and let Ninja use its jobserver on build.
    from .hostbuild import buildq_path, ccache_cmake_args, quiet_build_exec, quiet_build_jobs
    cfg += ccache_cmake_args(cfg)
    eff_jobs = quiet_build_jobs(jobs)
    bld = ["cmake", "--build", str(build_dir)] + (["-j", str(eff_jobs)] if eff_jobs else [])
    queue = buildq_path()
    wrap = [queue, "--"] if queue else []
    with open(log_path, "ab") as log:
        for cmd in (cfg, bld):
            exec_cmd, run_env = quiet_build_exec(wrap + cmd)
            kw = {"stdout": log, "stderr": subprocess.STDOUT}
            if run_env is not None:
                kw["env"] = run_env
            r = subprocess.run(exec_cmd, **kw)
            if r.returncode != 0:
                raise Metal360Error(f"Compiling {game_id} failed ({exec_cmd[0]} {exec_cmd[1]} exit {r.returncode}); "
                                    f"see {log_path}.", Exit.BUILD)
    exe = build_dir / game_id
    if not exe.is_file():
        raise Metal360Error(f"Compiling {game_id} produced no executable at {exe}; see {log_path}.", Exit.BUILD)
    return exe
