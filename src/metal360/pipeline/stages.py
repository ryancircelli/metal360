# SPDX-License-Identifier: 0BSD
"""Stages 6a-8 in order, from the laid-out data to the app. Called by build.run after the data is in place."""

from __future__ import annotations

import json
import re
import os
from pathlib import Path

from .. import packages, pins
from ..analysis import derive, run as analysis_run
from ..errors import Exit, Metal360Error
from .. import bundle, ios_build
from .. import discover
from . import apply, codegen, compile as compile_stage, hostbuild


def sdk_dir_for(args, root: Path, cache_root: Path) -> tuple[Path, str]:
    """(sdk source tree, pin status). --sdk-dir / METAL360_SDK_DIR is unpinned and stamped as such."""
    explicit = getattr(args, "sdk_dir", None) or (Path(os.environ["METAL360_SDK_DIR"]) if os.environ.get("METAL360_SDK_DIR") else None)
    if explicit:
        print("metal360: warning: building against an unpinned SDK (--sdk-dir); no release gate can pass.")
        return Path(explicit), "unpinned"
    pin = pins.load(root / "deps" / "pins.toml")["rexglue-sdk"]
    if not pin.is_fetched(cache_root):
        raise Metal360Error(f"Pinned rexglue-sdk commit {pin.commit[:8]} is not fetched; run the dependency stage "
                            f"(run `metal360 deps fetch`, or pass --sdk-dir with a local rexglue-sdk tree).", Exit.DEPENDENCY)
    return pin.cache_dir(cache_root), pin.status


def ensure_tools(args, root: Path, cache_root: Path, work: Path) -> tuple[Path, Path]:
    """Stages 4 and 4b: fetch the pinned forks, then find or build the code generator. Returns (sdk dir, rexglue).
    Idempotent: with everything cached it contacts nothing and builds nothing."""
    explicit = getattr(args, "sdk_dir", None) or os.environ.get("METAL360_SDK_DIR")
    all_pins = pins.load(root / "deps" / "pins.toml")
    for name, state in pins.fetch_all(all_pins, cache_root, only="rexglue-sdk" if explicit else None).items():
        if state == "fetched":
            print(f"metal360: fetched {name} {all_pins[name].commit[:8]}.")
    sdk_dir, status = sdk_dir_for(args, root, cache_root)
    try:
        return sdk_dir, codegen.find_rexglue(sdk_dir, work)
    except Metal360Error:
        if status == "unpinned":
            raise
    commit = all_pins["rexglue-sdk"].commit
    exe = hostbuild.built_path(cache_root, commit) or hostbuild.build(
        sdk_dir, commit, cache_root, getattr(args, "jobs", None))
    return sdk_dir, exe


def run(args, root: Path, work: Path, pkg: dict, ident, cache_root: Path) -> Path:
    """Runs codegen, analysis, compile and pack; returns the app path."""
    game_id = pkg["id"] if pkg["id"] != "generic" else ident.slug or f"title{ident.title_id.lower()}"
    unopt = bool(getattr(args, "unoptimised", False))
    sdk_dir, rexglue = ensure_tools(args, root, cache_root, work)
    sdk_status = "unpinned" if getattr(args, "sdk_dir", None) or os.environ.get("METAL360_SDK_DIR") else pins.load(root / "deps" / "pins.toml")["rexglue-sdk"].status
    log = work / "logs" / "build.log"
    manifest = None
    pkg_dir = None
    if pkg.get("manifest"):
        pkg_dir = Path(pkg["manifest"]).parent
        manifest = packages.load_manifest(Path(pkg["manifest"]))
        if (pkg_dir / "patches").is_dir():   # a package's own patch pack is always built in, like --patches
            args.patches = list(getattr(args, "patches", None) or []) + [pkg_dir / "patches"]
    executable = manifest.executable if manifest else ident.executable
    overrides = pkg_dir / manifest.overrides if manifest and manifest.overrides else None
    auto = None
    if manifest is None:   # zero-TOML: modules and optional overrides come from the game data and the title id
        auto = discover.discover(root, work / "data" / "game", executable, ident.title_id, game_id)
        overrides = auto.overrides
    modules = []
    for module in manifest.modules if manifest else (auto.modules if auto else []):
        cfg = dict(module)
        if cfg.get("overrides"):
            cfg["overrides"] = str((pkg_dir or Path()) / cfg["overrides"])
        modules.append(cfg)

    title = manifest.name if manifest else ident.title_name or game_id
    # A plain build still uses the clean engine's native Mac renderer. Package
    # manifests may override its defaults; an unconfigured generic build must
    # not silently fall back to the Vulkan renderer.
    runtime = manifest.raw.get("runtime") if manifest else {"gpu_plugin": "metal"}
    title_ids = manifest.raw.get("title", {}).get("title_ids") if manifest else [ident.title_id]
    gpins = pins.load(root / "deps" / "pins.toml").get("rexglue-sdk")
    game_api = int(getattr(gpins, "game_api", 2) or 2) if gpins else 2
    jobs = getattr(args, "jobs", None)
    launch = list(manifest.launch_modules) if manifest else list(auto.launch_modules)

    def binary_manifest(own_name: str, own_exe: str) -> str:
        """Each binary names the other executables of the title as launch modules (XamLoaderLaunchTitle)."""
        siblings = [(m["file"], m["binary"]) for m in launch if m["binary"] != own_name]
        if own_name != game_id:
            siblings.insert(0, (executable, game_id))
        text = compile_stage.game_manifest(game_id, own_exe, title_ids, runtime, siblings,
                                           manifest.raw.get("guide") if manifest else None,
                                           manifest.raw.get("guest") if manifest else None)
        return text

    exe = _build_binary(args, work, game_id, executable, overrides, modules, rexglue, sdk_dir, log, title, unopt,
                        pkg_dir / "native" if pkg_dir else None, binary_manifest(game_id, executable), game_api, jobs)
    extras = []
    for module in launch:
        sub = work / f"mod-{module['binary']}"
        (sub).mkdir(parents=True, exist_ok=True)
        link = sub / "data"
        if not link.exists():
            link.symlink_to(Path("..") / "data")
        mod_over = (pkg_dir or Path()) / module["overrides"] if module.get("overrides") else None
        # The module's own sha256 is checked here, like the extra modules of the main executable.
        mod_xex = work / "data" / "game" / module["file"]
        import hashlib
        if hashlib.sha256(mod_xex.read_bytes()).hexdigest() != module["sha256"]:
            raise Metal360Error(f"Launch module {module['file']} does not match the package's sha256.", Exit.INPUT_REFUSED)
        extras.append(_build_binary(args, sub, module["binary"], module["file"], mod_over, [], rexglue, sdk_dir, log,
                                    f"{title} ({module['file']})", unopt, pkg_dir / "native" if pkg_dir else None,
                                    binary_manifest(module["binary"], module["file"]), game_api, jobs))
    analysis_dir = work / "analysis"

    if getattr(args, "target", "macos") == "ios":
        print("stage 8: packing the iOS .ipa")
        app_cfg = (getattr(args, "app_identity_config", None) or (packages.resolve_app_identity(manifest) if manifest else {}))
        return _pack_ios(args, root, work, game_id, ident, app_cfg.get("bundle_name", title), executable, exe, extras,
                         launch, sdk_dir)

    print("stage 8: packing")
    app_cfg = (getattr(args, "app_identity_config", None) or (packages.resolve_app_identity(manifest) if manifest else {}))
    # The launcher and recompiled game are separate executables in the bundle.
    # Generic builds have no package name to distinguish them, so use the
    # requested bundle name (when supplied) instead of colliding with game_id.
    name = app_cfg.get("bundle_name", Path(args.out).stem if args.out else re.sub(r"\s+", " ", re.sub(r"[:/]", "", title)))
    out = args.out or (Path.home() / "Applications" / f"{name}.app")
    data_record_path = work / "data.json"
    record = {"game": game_id, "package": pkg["id"], "sdk": sdk_status, "unoptimised": unopt,
              "analysis_inputs": json.loads((analysis_dir / "summary.json").read_text())["inputs"]}
    if data_record_path.is_file():
        data_record = json.loads(data_record_path.read_text())
        record["has_dlc"] = bool(data_record.get("dlc"))
        record["has_title_update"] = bool(data_record.get("title_update"))
    icon = _title_icon(work / "data" / "game" / executable, work, sdk_dir)
    bundle_id = (packages.effective_bundle_id(manifest, app_cfg) if manifest
                 else app_cfg.get("bundle_id") or f"io.metal360.{app_cfg.get('bundle_id_suffix', game_id)}")
    support_name = ident.title_id   # saves, caches and logs live in Support/<title_id>/
    spec = bundle.PackSpec(out=Path(out), name=name, game_id=game_id, build_dir=exe.parent, extra_binaries=extras,
                           icon=icon,
                           bundle_id=bundle_id,
                           support_name=support_name,
                           microphone=app_cfg.get("microphone", f"{name} uses the microphone if requested by the game."),
                           data=work / "data", stamp=record,
                           patches=list(getattr(args, "patches", None) or []),
                           mods=pkg_dir / "mods" if pkg_dir else None)
    app = bundle.pack(spec)
    record["shader_prebuild"] = shader_prebuild_stage(args, app, work, spec.support_name or game_id,
                                                      spec.sign, spec.name)
    (work / "metal360-build.json").write_text(json.dumps(record, sort_keys=True, indent=1))
    return app


def _pack_ios(args, root: Path, work: Path, game_id: str, ident, name: str, executable: str, exe: Path,
              extras: list[Path], launch: list[dict], sdk_dir: Path) -> Path:
    """Stage 8 for --target ios: stage the game module (dylibs + GameModule.json) and pack the unsigned .ipa."""
    build_dir = work / "build-ios"
    companions = [(m["file"], lib) for m, lib in zip(launch, extras)]
    extra = [p for p in sorted(build_dir.rglob(f"lib{game_id}_*.dylib")) if not p.name.startswith("libgame_")]
    icon = getattr(args, "icon", None)
    if icon is None and getattr(args, "embed_m360", None) is None:   # the title's own icon, unless a .m360 cover supplies one
        icon = _title_icon(work / "data" / "game" / executable, work, sdk_dir)
        args.icon = icon
    module = ios_build.stage_module(work / "ios-module" / game_id, game_id=game_id, display_name=name,
                                    title_id=ident.title_id, executable=executable, dylib=exe,
                                    companions=companions, extra_dylibs=extra, cover=None)
    engine_dir = args.engine_dylib_dir or ios_build.find_engine_dylib_dir(build_dir)
    safe = ios_build_safe_name(name)
    out = args.out or Path.cwd() / (f"Metal360Launcher-{game_id}.ipa" if getattr(args, "multi_game", False) else f"{safe}.ipa")
    args.display_name = None
    return ios_build.pack_game(args, root, module, engine_dir, out)


def ios_build_safe_name(name: str) -> str:
    return re.sub(r"[^\w .()+-]+", "", name).strip(" .") or "Metal360Game"


def shader_prebuild_stage(args, app: Path, work: Path, support_name: str, sign: str, name: str) -> bool | str:
    """Stage 8b, opt-in only (--shader-prebuild). The default build never launches the app and never reads the
    player's support folder, so the same inputs give the same bundle. Returns the build-record value: "skipped"
    when not requested, False when requested but nothing was prebuilt, True when a prebuild was packed."""
    if not getattr(args, "shader_prebuild", False):
        print("stage 8b: shader prebuild not requested (pass --shader-prebuild to bundle an offline seed); "
              "the app compiles and caches shaders outside the bundle at run time")
        return "skipped"
    from .. import prebuild
    shader_set = list(getattr(args, "shader_set", None) or [])
    if not shader_set:
        stored = prebuild.default_shader_set(support_name)
        shader_set = [stored] if stored else []
    if not shader_set:
        print("stage 8b: no stored shader set (play once, or pass --shader-set); shader prebuild skipped")
        return False
    return prebuild.run(app, work, shader_set, sign, name)


def _title_icon(xex: Path, work: Path, sdk_dir: Path) -> Path | None:
    """The app icon: the title image from the executable's own XDBF resource (none: the app has no icon)."""
    from ..formats import xex as xexfmt, xex_image
    from ..formats.errors import FormatError
    try:
        data = xex.read_bytes()
        png = xexfmt.title_icon(data, xex_image.extract_image(data, xex_image.sdk_keys(sdk_dir)))
    except (OSError, FormatError, ValueError) as e:
        print(f"stage 8: no title icon ({e})")
        return None
    if not png:
        return None
    (work / "icon.png").write_bytes(png)
    return work / "icon.png"


def _setjmp_toml(analysis_dir: Path) -> str | None:
    """Root keys for the code generator from the setjmp derivation, or None if it found no pair."""
    d = json.loads((analysis_dir / "setjmp.json").read_text())
    data = d.get("data") or {}
    if d.get("status") != "derived" or not data.get("setjmp") or not data.get("longjmp"):
        return None
    return f"# derived by metal360 stage 6b\nsetjmp_address = {data['setjmp']}\nlongjmp_address = {data['longjmp']}\n"


def _physalias_toml(analysis_dir: Path) -> str | None:
    """Root key keeping physical pages at 0xE0000000, or None when no code compares pointers against it."""
    d = json.loads((analysis_dir / "physalias.json").read_text())
    if d.get("status") != "derived" or not (d.get("data") or {}).get("needed"):
        return None
    return "# derived by metal360 stage 6b: the code compares pointers against 0xE0000000\nno_phys_alias = false\n"


def _build_binary(args, work: Path, game_id: str, executable: str, overrides, modules, rexglue: Path, sdk_dir: Path,
                  log: Path, title: str, unopt: bool, native, manifest_text: str, game_api: int, jobs) -> Path:
    """Stages 6a-7 for one executable of the title: recompile, derive, apply, compile. Returns the built binary."""
    print(f"stage 6a: recompiling {executable} (this takes a while)")
    def recompile(*, ignore_stamp=False):
        return codegen.run(work, game_id, executable, overrides, rexglue, log,
                           ignore_stamp=ignore_stamp, modules=modules, sdk_dir=sdk_dir,
                           patches=getattr(args, "patches", None))

    gen = recompile()

    print(f"stage 6b: deriving per-game facts for {executable}")
    analysis_dir = work / "analysis"
    analysis_run.analyse(gen, analysis_dir, title=title, unoptimised=unopt, log_path=str(log), jobs=jobs or 0)
    from ..analysis import gaps as gaps_mod
    known: dict[str, dict] = {}   # address -> region, accumulated over rounds; registering one can expose the next
    (work / "codegen" / "setjmp.toml").unlink(missing_ok=True)
    (work / "codegen" / "physalias.toml").unlink(missing_ok=True)
    for rnd in range(12):
        gj = json.loads((analysis_dir / "gaps.json").read_text())
        if gj["status"] != "derived":
            break
        new = {r["address"]: r for r in gj["data"]["functions"] if r["referenced"] and r["address"] not in known}
        jmp = _setjmp_toml(analysis_dir)
        if jmp and overrides and re.search(r"(?m)^\s*setjmp_address\s*=", Path(overrides).read_text()):
            # An external package's own codegen overrides already name the pair (BO2); one source only. A
            # comments-only note (no duplicate keys) tells the lost-facts check that the pair is routed.
            note = "".join(f"# {line}\n" for line in jmp.splitlines()) + "# routed by the package's own overrides\n"
            (work / "codegen" / "setjmp.toml").write_text(note)
            jmp = None
        jmp_new = jmp is not None and not (work / "codegen" / "setjmp.toml").is_file()
        if jmp_new:
            # The code generator routes setjmp/longjmp through the runtime only when told their addresses; without
            # this a longjmp returns into its caller with a restored stack (BO2 died at boot writing into its code).
            (work / "codegen" / "setjmp.toml").write_text(jmp)
            print(f"stage 6a: setjmp/longjmp derived; recompiling with their call sites routed through the runtime")
        phys = _physalias_toml(analysis_dir)
        if phys and overrides and re.search(r"(?m)^\s*no_phys_alias\s*=", Path(overrides).read_text()):
            phys = None   # the title's own overrides already decide it; one source only
        phys_new = phys is not None and not (work / "codegen" / "physalias.toml").is_file()
        if phys_new:
            (work / "codegen" / "physalias.toml").write_text(phys)
            print("stage 6a: code compares pointers against 0xE0000000; recompiling with no_phys_alias = false")
        if not new and not jmp_new and not phys_new:
            break
        known.update(new)
        if new:
            print(f"stage 6a: {len(new)} unregistered code region(s) found (round {rnd + 1}); recompiling with them registered")
        rows = [known[a] for a in sorted(known)]
        (work / "codegen" / "gaps.toml").write_text(gaps_mod.render_gaps_toml(derive.Derivation("gaps", "derived", data={"functions": rows})))
        gen = recompile(ignore_stamp=True)
        analysis_run.analyse(gen, analysis_dir, title=title, unoptimised=unopt, log_path=str(log), jobs=jobs or 0)
    # Each DLL module is its own image: its own barriers and its own setjmp/longjmp pair.
    def analyse_modules():
        return {m.name: analysis_run.analyse(m, analysis_dir / "modules" / m.name, title=f"{title} ({m.name})",
                                             unoptimised=unopt, log_path=str(log), jobs=jobs or 0)
                for m in apply.module_dirs(gen)}
    analyse_modules()
    routed = False
    for m in apply.module_dirs(gen):
        jmp = _setjmp_toml(analysis_dir / "modules" / m.name)
        toml = work / "codegen" / f"{m.name}-setjmp.toml"
        if jmp is not None and not toml.is_file():
            toml.write_text(jmp)
            routed = True
    if routed:
        print("stage 6a: setjmp/longjmp derived in a DLL module; recompiling with their call sites routed")
        gen = recompile(ignore_stamp=True)
        analysis_run.analyse(gen, analysis_dir, title=title, unoptimised=unopt, log_path=str(log), jobs=jobs or 0)
        analyse_modules()
    if not unopt:
        n = apply.apply(gen, analysis_dir)
        for m in apply.module_dirs(gen):
            n += apply.apply(m, analysis_dir / "modules" / m.name)
        print(f"metal360: {n} compiler barrier(s) kept active; the rest are no-ops.")

    ios = getattr(args, "target", "macos") == "ios"
    print(f"stage 7: compiling {game_id}" + (" for iOS (arm64-iphoneos)" if ios else ""))
    project = work / "codegen"  # the manifest folder: the generated rexglue.cmake needs it as the source dir
    compile_stage.write_project(project, game_id, executable, gen, sdk_dir, analysis_dir, unopt, native,
                                manifest_text=manifest_text, game_api=game_api, ios=ios)
    if ios:
        built = compile_stage.build_ios(project, work / "build-ios", game_id, ios_build.ios_sdk_root(args), jobs, log)
    else:
        built = compile_stage.build(project, work / "build", game_id, jobs, log)
    lost = [] if unopt else apply.check(gen, analysis_dir)
    if lost:
        raise Metal360Error(f"The build of {executable} lost derived facts: {'; '.join(lost)}.", Exit.ANALYSIS)
    return built
