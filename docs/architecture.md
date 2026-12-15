<!-- SPDX-License-Identifier: 0BSD -->
# Architecture

Metal360 turns an Xbox 360 game you own into a native Apple Silicon Mac app or a zero-JIT iOS game module (`.m360` + signed dylib). It does not run the game in an emulator loop: it
recompiles the game's PowerPC code to C++ ahead of time, links that against an engine (the "SDK") that implements the
Xbox 360 kernel, audio, input and a Metal GPU backend, and wraps the result in a macOS `.app` bundle or an iOS `.ipa` module.

```
disc image / folder ──> identify ──> choose package ──> layout ──> codegen ──> analysis ──> compile ──> bundle ──> Game.app
        (+ DLC, TU)     stage 1-3        stage 4           5          6a          6b         7          8
```

## The pieces

| Piece | Where | Licence | What it does |
|---|---|---|---|
| CLI and pipeline | `src/metal360/` (this repo) | 0BSD | `doctor`, `identify`, `build`, `shader-prebuild`, `packages`, `deps`, `compat`, `clean`, `version`, `gate`, `split-screen`, `pack-m360`, `inspect-m360`, `verify-m360`, `merge-m360` |
| Console launcher | `apps/launcher/` (this repo) | 0BSD | 2008 NXE-inspired native SwiftUI/UIKit launcher for macOS 14+ (`Metal360.app`) and iOS 17+ (`Metal360Launcher.app`) |
| Engine and code generator ("rexglue SDK") | pinned fork, see `deps/pins.toml` | BSD-3-Clause | kernel and XAM emulation, XMA/audio, HID, Metal GPU backend, the recompiler (`rexglue`) |
| Game packages | `packages/<id>/` (in repo) or fetched by commit | 0BSD | per-game facts: title id, executable hashes, function-bound overrides, app identity, Guide pages, optional native hooks |
| Test tools | `harness/`, `tests/` | 0BSD | boot gate, release gates, standard per-game gates, scene diff, benchmark |
| Safety scanner | `tools/safety/` | 0BSD | refuses commits that contain game content, keys or firmware |

The engine is a separate repository on purpose: it is fetched at an exact commit (`deps/pins.toml`, section
`[rexglue-sdk]`), built on your machine, and checked with `metal360 deps status`. `metal360 version` prints the pin.
`--sdk-dir PATH` (or `METAL360_SDK_DIR`) builds against a local engine checkout instead; the build record is then
stamped `unpinned` and the release gates refuse it.

## Source layout

```
src/metal360/
  cli.py            argparse front end; maps every command to a handler and an exit code (errors.py)
  doctor.py         prerequisite checks; default work dir
  identify.py       reads a disc image / folder / .xex and prints title id, executable SHA-256, package, compat level
  packages.py       manifest validation, package index, title-id matching, API range checks
  pins.py           deps/pins.toml reader and fetcher
  compat.py         compat/compat.toml reader and renderer
  layout.py         arranges game data, DLC and title update into the work directory
  build.py          orchestrates one `metal360 build` (validate, identify, choose package, plan, run stages)
  bundle.py         writes the .app (launcher, Info.plist, data, icon)
  formats/          STFS, XDVDFS (disc images), XEX header and image readers
  analysis/         stage 6b: derive barriers, hooks, setjmp, stack, memory-access and lto data; find code gaps
  pipeline/         stages.py (the sequence), codegen.py, apply.py, compile.py, hostbuild.py
cmake/              templates for the generated CMake project and the native launcher
include/metal360/   package_api.h, the native package interface
schema/             game-package.schema.json, compat.schema.json
packages/           index.toml and one directory per in-repo package
harness/            test tools (see testing.md)
```

## What `metal360 build` does

1. **Validate flags and identify the input.** `formats/` reads STFS/XDVDFS and the XEX header. The title id and the
   SHA-256 of `default.xex` come from here.
2. **Choose a package.** `--generic` uses none. `--package PATH|ID` forces one. Otherwise `packages/index.toml` is
   matched by title id. No match is exit 4 with "build it without one with `--generic`". The executable hash must be
   listed in the package's `accepted_executables`, or the build stops (exit 4) before any work.
3. **Check prerequisites and print the plan.** `--dry-run` stops here.
4. **Fetch tools.** The pinned engine is fetched and the code generator is built once into the cache (the first
   build takes a few minutes).
5. **Lay out data** into `<work>/data/` (game, DLC `content/`, title update `update/`).
6. **Codegen (6a), then analysis (6b).** The recompiler emits C++ per function. The analysis stage derives, for every
   game, the safety inputs the optimiser needs, and runs a *gaps loop* (up to 12 rounds): code the recompiler missed
   is written to `<work>/codegen/gaps.toml` and the code is regenerated with those regions registered. Derived files
   are `barriers`, `hooks`, `setjmp`, `stack`, `memaccess`, `readfirst`, `lto` (`.json`) plus `summary.json` in
   `<work>/analysis/`. The `setjmp` derivation is required; if it cannot be derived the build exits 9. Unless
   `--unoptimised`, `apply.py` then applies the derived barriers to the generated code.
7. **Compile.** `compile.py` writes a CMake project from `cmake/` and builds `<work>/build` with Ninja. Each package
   `launch_modules` entry becomes its own binary beside the main one.
8. **Bundle.** `bundle.py` produces the app in `~/Applications/<bundle_name>.app` (or `--out`), and the build writes
   `<work>/metal360-build.json` (the build record: engine commit, package, hashes, stage results).

Work directory layout: `<work>/{identity.json, data/, codegen/, analysis/, build/, logs/build.log}`. The default is
`~/Library/Caches/metal360/work/<TITLEID>`. Game-derived output only ever lives here, never in the repo.

## Design rules that shape everything

- **Core fixes, not per-game fixes.** A game package may not tune the compiler: manifests naming `passes`, `lto`,
  `barriers`, `hooks`, `stack_range`, `setjmp_address` and similar keys are refused (`packages.py`,
  `FORBIDDEN_TUNING_KEYS`). Optimisation inputs are derived or the build fails.
- **Per-game native code is debt.** A `[native]` section needs a `debt` list that says which core fix would remove
  each hook. Same for `overrides.toml` (function bounds the recompiler cannot yet find) and `[runtime.cvars]`
  workarounds: each carries a comment naming the core fix that retires it.
- **Nothing game-derived is committed.** Disc contents, generated code, analysis output, screenshots and recordings stay
  on the user's machine. See [licensing-and-provenance.md](licensing-and-provenance.md).
- **Exit codes are contract.** See the table in [troubleshooting.md](troubleshooting.md).

## `.m360` containers and iOS support

In addition to building standalone macOS `.app` bundles, `metal360 pack-m360` packages base discs (ISO, GOD/SVOD, or extracted folders), multi-disc slices, STFS Title Updates, DLC, box art (`meta/cover.png`), and Metal shader seeds (`meta/shader_seed/`) into a single uncompressed, 4096-byte-aligned `.m360` container readable via `pread()` on macOS and iOS. See [M360-FORMAT.md](M360-FORMAT.md) and [IOS-PIPELINE.md](IOS-PIPELINE.md).

## External packages

The 3 packages left in this repository (`packages/415608C3`, `454107D9`, `4D5309C9`) are clean-room `0BSD` in-repo packages; every other supported game builds without one. `packages/index.toml` also supports referencing an external package in another repository (`repo`, a full 40-character `commit`, `subdir`) fetched on demand, without copying third-party code into this repository.
