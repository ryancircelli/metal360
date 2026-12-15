<!-- SPDX-License-Identifier: 0BSD -->
# Architecture

Metal360 turns an Xbox 360 game you own into a native Apple Silicon Mac app or a zero-JIT iOS game module (`.m360` + signed dylib). It does not run the game in an emulator loop: it
recompiles the game's PowerPC code to C++ ahead of time, links that against an engine (the "SDK") that implements the
Xbox 360 kernel, audio, input and a Metal GPU backend, and wraps the result in a macOS `.app` bundle or an iOS `.ipa` module.

```
disc image / folder ──> identify ──> discover ──> layout ──> codegen ──> analysis ──> compile ──> bundle ──> Game.app
        (+ DLC, TU)     stage 1-3        stage 4           5          6a          6b         7          8
```

## The pieces

| Piece | Where | Licence | What it does |
|---|---|---|---|
| CLI and pipeline | `src/metal360/` (this repo) | 0BSD | `doctor`, `identify`, `build`, `shader-prebuild`, `deps`, `compat`, `clean`, `version`, `gate`, `split-screen`, `pack-m360`, `inspect-m360`, `verify-m360`, `merge-m360` |
| Console launcher | `apps/launcher/` (this repo) | 0BSD | 2008 NXE-inspired native SwiftUI/UIKit launcher for macOS 14+ (`Metal360.app`) and iOS 17+ (`Metal360Launcher.app`) |
| Engine and code generator ("rexglue SDK") | pinned fork, see `deps/pins.toml` | BSD-3-Clause | kernel and XAM emulation, XMA/audio, HID, Metal GPU backend, the recompiler (`rexglue`) |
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
  identify.py       reads a disc image / folder / .xex and prints title id, executable SHA-256, compat level
  discover.py       finds companion modules, launch executables and optional overrides from the game's own files
  pins.py           deps/pins.toml reader and fetcher
  compat.py         compat/compat.toml reader and renderer
  layout.py         arranges game data, DLC and title update into the work directory
  build.py          orchestrates one `metal360 build` (validate, identify, plan, run stages)
  bundle.py         writes the .app (launcher, Info.plist, data, icon)
  formats/          STFS, XDVDFS (disc images), XEX header and image readers
  analysis/         stage 6b: derive barriers, hooks, setjmp, stack, memory-access and lto data; find code gaps
  pipeline/         stages.py (the sequence), codegen.py, apply.py, compile.py, hostbuild.py
cmake/              templates for the generated CMake project and the native launcher
schema/             compat.schema.json
harness/            test tools (see testing.md)
```

## What `metal360 build` does

1. **Validate flags and identify the input.** `formats/` reads STFS/XDVDFS and the XEX header. The title id and the
   SHA-256 of `default.xex` come from here.
2. **Discover modules.** There is no per-game package: `discover.py` reads the title id from `default.xex` and finds
   companion DLL modules and extra launch executables (`default_mp.xex`) in the game's own files. The name and slug
   come from `compat/compat.toml`.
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
7. **Compile.** `compile.py` writes a CMake project from `cmake/` and builds `<work>/build` with Ninja. Each discovered
   launch module becomes its own binary beside the main one.
8. **Bundle.** `bundle.py` produces the app in `~/Applications/<bundle_name>.app` (or `--out`), and the build writes
   `<work>/metal360-build.json` (the build record: engine commit, hashes, stage results).

Work directory layout: `<work>/{identity.json, data/, codegen/, analysis/, build/, logs/build.log}`. The default is
`~/Library/Caches/metal360/work/<TITLEID>`. Game-derived output only ever lives here, never in the repo.

## Design rules that shape everything

- **Core fixes, not per-game fixes.** There are no game packages: a top-level `packages/` folder fails the safety
  scanner (rule S016). Optimisation inputs are derived or the build fails. A game that misbehaves gets a fix in the
  core, confirmed on a second game.
- **Per-game data is minimal.** Only `compat/compat.toml` (names, slugs, compatibility levels) and the opt-in
  `patches/<TitleID>/` packs are per game; neither is needed to build.
- **Nothing game-derived is committed.** Disc contents, generated code, analysis output, screenshots and recordings stay
  on the user's machine. See [licensing-and-provenance.md](licensing-and-provenance.md).
- **Exit codes are contract.** See the table in [troubleshooting.md](troubleshooting.md).

## `.m360` containers and iOS support

In addition to building standalone macOS `.app` bundles, `metal360 pack-m360` packages base discs (ISO, GOD/SVOD, or extracted folders), multi-disc slices, STFS Title Updates, DLC, box art (`meta/cover.png`), and Metal shader seeds (`meta/shader_seed/`) into a single uncompressed, 4096-byte-aligned `.m360` container readable via `pread()` on macOS and iOS. See [M360-FORMAT.md](M360-FORMAT.md) and [IOS-PIPELINE.md](IOS-PIPELINE.md).
