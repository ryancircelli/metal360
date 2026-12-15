<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 — Design

Scope: a clean-room (`0BSD`) command-line packager, `.m360` single-file container toolkit (v1 uncompressed & v2 seekable LZ4/zlib block-compressed), and native console launcher that turns a user's own Xbox 360 game (disc image, GOD/SVOD dump, or extracted folder), plus its DLC and title updates, into a native Apple Silicon Mac app or zero-JIT iOS game module rendering with Metal — with an automatic Universal Zero-JIT PowerPC VM (`[[clang::musttail]]`) fallback so any `.m360` can run on stock macOS or iOS without per-game recompiled code.

Design principles and rulings:

- Fixes go in the shared core, not per game. All these games ran on one console, so one core. A per-game fix is tolerated only as recorded debt.
- Any game-specific code that remains is a plugin (a "game package") with a narrow, documented interface.
- rexglue-sdk and every other upstream-derived codebase stays in the owner's forks. metal360 pins and consumes them; it never copies them in.
- Most open licence possible.
- Any game may be attempted. A compatibility list records the results.
- Command line first.
- No game files, Microsoft code, keys or firmware in the repo. Attribution for everything borrowed. Release quality, with release test harnesses.
- Optimisations are automatic (ruling added 2026-11-15). Build-time optimisations (whole-program optimisation / LTO of generated code, memory-access fast paths, PGO if it is ever used) are computed by the core build pipeline for any game. They are never tuned per game by hand. Every safety input they need (barrier sets, hook sets, stack range, …) is derived from the game's own generated code. If a required input cannot be derived, the build fails; it never falls back to a hand-kept per-game list.

### Design principles

1. **One core.** A fix goes in the SDK fork or the metal360 pipeline. A per-game hook is debt, listed in its package manifest.
2. **Derive, don't configure.** Anything that can be computed from the game's executable or generated code is computed on every build (section 4, stage 6). Packages may not carry optimisation settings or safety lists; the manifest schema has no place for them.
3. **Fail hard on underivable inputs.** A build that cannot derive what an optimisation needs stops with exit 9 and names the item. A guess or a silent fallback could produce an app that misbehaves later.
4. **Same pipeline for every game.** A package-less `--generic` build runs the same stages, optimisations included. The compatibility list measures that pipeline.
5. **Fork, pin, never copy.** Upstream-derived code lives in the owner's forks at pinned commits.
6. **No game bytes anywhere public.** Enforced by the scanner (section 6).

### Clean-room provenance summary

- All original code in `metal360` (CLI, `formats/`, stage 6b `analysis/`, `harness/`, `apps/launcher/`, and any in-repo packages) is clean-room `0BSD` with zero GPL-3.0 dependency.
- The Mac app builder (`pack_app.py`, `launcher.c`) is adapted from `seedds/nxnative` via `azmasm/switch2mac` (`MIT`), keeping its original copyright and `NOTICE` entry.
- `harness/boot_gate.py` and `harness/frames.py` are clean-room `0BSD` implementations written from behaviour specifications (`harness/spec/boot-gate.md`, `harness/spec/frames.md`).
- `NOTICE` records attribution for every pinned external dependency and adapted permissive file.

---

## 1. Repository layout

```
metal360/                        licence: 0BSD (see section 5)
  README.md                      what it is, the legal line (bring your own game), quick start
  LICENSE                        0BSD
  NOTICE                         attribution for every dependency we fetch or adapt
  CONTRIBUTING.md                header policy, content-safety rules, "core fix first" rule
  pyproject.toml                 the CLI package (Python >= 3.11, standard library only at runtime)
  deps/
    pins.toml                    exact commits of the forks we consume (section 2)
  src/metal360/                  the CLI
    cli.py                       argument parsing, command dispatch, exit codes
    doctor.py                    prerequisite checks
    errors.py                    exit codes + one-sentence error type
    pins.py                      read and verify deps/pins.toml, fetch by commit into the cache
    packages.py                  game-package discovery, schema validation, title-id matching
    compat.py                    compatibility list loader + table renderer
    formats/                     (follow-on) XEX header, ISO 9660 / XDVDFS, STFS readers — clean-room
    build/                       (follow-on) work-dir layout, codegen driver, CMake project generation, app packing
    templates/                   (follow-on) CMake project + generic RegisterGame for package-less builds
  include/metal360/
    package_api.h                the native-component contract (wraps rex::GameApi from the pinned SDK)
  schema/
    game-package.schema.json     manifest schema for game packages
    compat.schema.json           schema for the compatibility list
  packages/
    index.toml                   registry: in-repo packages + external packages pinned by repo@commit
    <id>/metal360-package.toml   in-repo data-only packages (follow-on; no derived content)
  compat/
    compat.toml                  machine-readable compatibility list (source of truth)
  docs/
    CHANGELOG.md                 release notes (v0.4.0, v0.3.0, v0.2.1, v0.2.0)
    DESIGN.md                    this file
    compat.md                    generated by `metal360 compat --markdown` (CI checks it is current)
    package-interface.md         the game-package contract for package authors
    content-safety.md            what may never be committed, and how the scanner enforces it
    release.md                   release checklist + versioning
  tools/
    safety/scan.py               content-safety scanner (pre-commit + CI)
  harness/                       (follow-on) release-gate runners: boot, replay, DLC; game-backed, local only
  tests/
    unit/                        unit tests (standard library unittest)
    fixtures/                    synthetic, hand-made inputs only (no game bytes ever)
  .github/workflows/ci.yml       scanner + unit tests + generated-file check
  .pre-commit-config.yaml        runs the scanner on staged files
```

Nothing under `src/`, `include/`, `tools/`, `harness/`, `apps/`, or `packages/` may contain code copied from a copyleft (`GPL`/`LGPL`) source, from Microsoft, or from a retail game.

## 2. Dependency model on the forks

### What we consume

| Dependency | Source | Upstream | Licence | Used for |
|---|---|---|---|---|
| rexglue-sdk | pinned in `deps/pins.toml` | `rexglue/rexglue-sdk` | BSD-3-Clause | recompiler, runtime, kernel, VFS, Metal backend |
| In-repo game packages (none today; every game builds generically) | `packages/*` | — | 0BSD | optional per-game manifests and overrides, no per-game C++ |

The SDK's own third-party tree (FFmpeg, libmspack, MoltenVK, SDL3, …) comes with the SDK checkout and is never vendored again in metal360.

### Fetch-by-commit, not submodules

Recommendation: fetch by commit into a cache, pinned in `deps/pins.toml`. Do not use git submodules.

Why:
- End users install the CLI (pipx, or later Homebrew) without cloning metal360, so submodules would not exist for them anyway.
- A pin file is one reviewable diff per bump; submodule bumps are opaque gitlinks.
- The cache can be shared between builds of different games and reused offline.

`deps/pins.toml`:

```toml
schema = 1

[rexglue-sdk]
repo = "https://github.com/<org>/rexglue-sdk.git"
branch = "metal360"            # informational; the commit is authoritative
commit = "<40-hex sha>"
game_api = 2                   # GameApi contract version this commit provides (section 3)
licence = "BSD-3-Clause"
```

Fetch procedure (`metal360 deps fetch`, also run implicitly by `build`):
1. Cache at `~/Library/Caches/metal360/deps/<name>/<commit>/`.
2. `git init`, `git fetch --depth 1 <repo> <commit>`, `git checkout FETCH_HEAD`, then `git submodule update --init --depth 1` for the SDK's own third-party submodules.
3. Verify `git rev-parse HEAD` equals the pin. A mismatch is exit 5 with "Pinned rexglue-sdk commit <sha> could not be fetched from <repo>."
4. Write `.metal360-verified` stamp; later builds trust the stamp unless `--reverify`. A cached pin is reused offline.
5. The fetch runs in `<dir>.part` and is renamed on success. URLs with embedded credentials are rejected; git runs with `GIT_TERMINAL_PROMPT=0`, so an unreachable private repo fails with a hint to check `git ls-remote` and `gh auth login`.
6. `build` then needs the rexglue code generator. If no prebuilt one is found (`--sdk-dir` tree, `METAL360_REXGLUE`), it builds the `rexglue` target from the pinned SDK with cmake (through `buildq -t 1` when `BUILDQ` or `buildq` on PATH exists) into `<cache>/codegen/<commit>/`, keyed by the pin and reused afterwards. `doctor` reports both states.

Developer override: `--sdk-dir PATH` (or `METAL360_SDK_DIR`) builds against a local working tree. The CLI prints a warning and stamps the app's build record "unpinned SDK", so no release gate can pass on it.

Every dependency pin must identify a commit that the intended users can fetch. Public releases require publicly accessible pinned sources (release checklist item).

### SDK maintenance

SDK code and its provenance are maintained in the SDK repository. Keep metal360's dependency declaration pinned to an exact commit; review licensing and provenance, run the SDK's checks, and update the pin only after the selected revision is available to the intended users.

Update procedure (every pin bump):
1. Land the change on the fork branch (never in metal360).
2. `metal360 dev bump rexglue-sdk <sha>` (follow-on) rewrites `deps/pins.toml` and records `game_api`.
3. Run the local release gates on every game in the compatibility list at "menu" or better (section 8).
4. Open a metal360 PR containing only the pin change and the gate results summary.

The SDK is maintained separately and consumed by exact commit. A release publishes the selected SDK revision and updates the pin to that published commit; the SDK source and its provenance remain in the SDK repository.

## 3. Game packages (the plugin interface)

### Contents

A game package is a directory with one manifest and optional extras:

```
<package>/
  metal360-package.toml          required; schema/game-package.schema.json
  overrides.toml                 optional; `midasm_hook` performance hints only (zero `[functions]`, zero `[shim]` across all packages)
  native/                        optional; the native component (C++ sources + CMakeLists fragment)
    CMakeLists.txt
    src/*.cpp
  LICENSE                        required if native/ exists or the package is external
```

Manifest (abridged; the schema is authoritative):

```toml
schema = 1

[package]
id = "nfsmw"                      # lowercase slug, unique in the index
name = "Need for Speed: Most Wanted"
version = "1.0.0"                 # semver of the package itself
core_api = ">=2,<3"               # metal360 package API range it was written for
licence = "0BSD"

[title]
title_ids = ["454107D9"]
executable = "default.xex"
# Every accepted executable, by SHA-256 of the file as found on the disc / in the TU.
accepted_executables = [
  { sha256 = "aebdf3c1…", label = "disc 1.0" },
]
required_title_update = ""        # empty = none needed; not enforced yet, and a title update's code patch (.xexp) is not applied

[codegen]
overrides = "overrides.toml"      # optional: midasm_hook hints only; function bounds and shims are found by the core
# No pass list, no optimisation switches, no safety lists: every game runs the
# same passes and the derived-analysis stage (section 4) decides what applies.

[runtime]                          # becomes the compiled-in game manifest (rex::kGameManifest)
gpu_plugin = "metal"
[runtime.renderer]
metal_resolve_readback_max_bytes = 16384
[runtime.cvars]                    # defaults only; the user's settings file overrides

[app]
bundle_name = "Most Wanted"
bundle_id_suffix = "nfsmw"         # final id: <user prefix>.metal360.nfsmw
microphone = ""                    # usage string if the game uses a mic, else empty

[dlc]
content_types = ["00000002"]       # marketplace content accepted for this title

[native]                           # present only if native/ exists
entry = "RegisterPackage"
game_api = 2                       # SDK GameApi contract version it compiles against
debt = ["example: what the hook works around and the core fix that removes it"]  # every per-game fix is listed as debt
```

### How the core loads a package

Packages are source-level plugins resolved at build time, not runtime dylibs. A recompiled game is one static binary; a runtime plugin ABI would add a C ABI shim, symbol versioning and code signing work for no user-visible gain.

1. `build` reads the title id from the XEX execution-info header (unencrypted).
2. It looks the title id up in `packages/index.toml`. Entries are either in-repo (`path = "packages/AABBCCDD"`) or external (`repo`, `commit`, `subdir`, `sha256` of the manifest), fetched by commit like the SDK.
3. The manifest is validated against the schema. `core_api` must include this metal360's package API version; `native.game_api` must equal the pinned SDK's `game_api`. A mismatch is exit 4 with the two versions named.
4. The executable's SHA-256 must be in `accepted_executables`. A miss is refused with the hash printed, so a new disc revision is a one-line package change.
5. The core generates the CMake project from `src/metal360/templates/`: the rexglue codegen manifest, the compiled-in game manifest from `[runtime]`, the guest-memory header, and `add_subdirectory(native)` if present.
6. With no `native/`, the generated shell's `rex::RegisterGame` alone only applies the compiled-in manifest (`rex::UseGameManifest`).

The native contract is `include/metal360/package_api.h`: a package defines exactly one `void metal360::RegisterPackage(rex::GameApi&)` (declared in the header; the generated shell defines the binary's single `rex::RegisterGame` and calls it) and may use only the `rex::GameApi` hooks (`OnConfigurePaths`, `OnConfigLoaded`, `OnPostInitLogging`, `OnPreSetup`, `OnLoadXexImage`, `OnPostSetup`, `OnHoldModuleLaunch`, `OnShutdown`) plus the guest-memory helpers. Anything else it needs is a request for a new core hook, not a private reach into the SDK.

### Versioning

- metal360 package API: an integer (`2` today). Bumped when the manifest schema or the native contract changes incompatibly. Additive manifest keys do not bump it.
- `game_api`: the SDK's GameApi contract version, recorded in `deps/pins.toml`. A pin bump that changes GameApi bumps it, and every native package must be updated in the same release.
- Package `version`: semver, owned by the package author. The build record in the app stores package id + version + commit.

### No package: the generic attempt

If no package matches (or `--generic` is given), `build` goes ahead without one:

- a manifest is synthesized in the work dir: title id, `default.xex`, Metal, the shared default settings and General Guide page, the companion modules and launch executables found in the game's files (`src/metal360/discover.py`), no native component; overrides only when `overrides/<title id>*.toml` exists;
- the same pipeline runs as for a packaged game, including the derived-analysis stage and its optimisations;
- codegen runs with automatic gap detection (today's `codegen_gaps.py` behaviour as a core codegen feature, regenerated on every build and never committed);
- the app is built and stamped "generic, untested";
- the CLI prints the `metal360 compat report` command to record the result.

The generic path is the main way the compatibility list grows, and the measure of whether a fix really is "core".

### Boundary between core and game packages

| Item | Kind | Where it lives |
|---|---|---|
| Title ID, accepted executable SHA-256 hashes, companion modules / launch modules | per-game data | package `[title]` + `[codegen]` |
| App display name, bundle ID, support folder, microphone usage string | per-game data | package `[app]` |
| Default renderer/runtime cvar workarounds (each documented as core debt) | per-game data | package `[runtime.cvars]` |
| Guide settings pages (toggles, choices, presets) | per-game data | package `[[guide.pages]]` |
| Recompiler function-bound hints (`overrides.toml`, addresses & sizes only) | per-game debt | package `overrides.toml` |
| CMake project, guest-memory header, codegen manifest | generic | generated by core templates |
| Code gaps (`gaps.toml`), barrier sets, hook sets, `setjmp`/`longjmp`, stack ranges, LTO | derived | core stage 6b (`src/metal360/analysis/`), regenerated per build, never committed |
| Format readers (XEX, XDVDFS/ISO, STFS, SVOD/GOD, `.m360`) | generic | core `src/metal360/formats/` (`0BSD`) |
| App packager & console launcher | generic | core `src/metal360/bundle.py` & `apps/launcher/` |
| Boot gate, standard gates, frame comparison, release harness | generic | `harness/` (`0BSD`) |
| Optional per-game native hooks (`RegisterPackage`, each with a `debt` entry) | per-game debt | package `native/` (`0BSD`) |

## 4. Command-line interface

`metal360 <command> [options]`. Every failure prints one sentence that says what is wrong and what to do, on stderr, and exits with a code from the table.

### Commands

| Command | Does |
|---|---|
| `doctor` | Checks prerequisites and prints a table; `--json` for machines. |
| `identify INPUT` | Prints title id, title name, media id, executable SHA-256, matching package and compatibility level. Reads nothing beyond headers. |
| `build INPUT [options]` | The whole pipeline: identify → package → deps → lay out data → codegen → compile → pack app. |
| `packages list` / `packages info ID` / `packages fetch ID` | Inspect the package index. |
| `deps fetch` / `deps status` | Fetch and verify pinned forks. |
| `compat [--json] [ID]` | Show the compatibility list. |
| `compat report APP` | Writes a result entry (level + evidence paths) for the owner to submit. |
| `clean [--work] [--cache]` | Deletes only metal360's own work dir and cache (never input, never output apps). |
| `version` | metal360 version, package API, pinned SDK commit. |

`build` options:

```
INPUT                       disc image (.iso, XDVDFS/GDF) or extracted game folder
--dlc PATH                  repeatable; STFS package file (LIVE/PIRS/CON) or a folder of them
--title-update PATH         repeatable; title update package
--patches DIR               repeatable; folder of game patch files (docs/patches.md), bundled and code patches built in
--out DIR                   where the .app goes (default: ~/Applications)
--work DIR                  work dir (default: ~/Library/Caches/metal360/work/<title id>)
--package PATH|ID           use this package instead of the index match
--generic                   build without a package (section 3)
--sdk-dir PATH              unpinned local SDK (development only)
--jobs N                    compile parallelism (default: all cores)
--keep-going                keep building after codegen warnings
--unoptimised               developer only: build without derived optimisations (all games alike; stamped; release gates refuse it)
--dry-run                   validate inputs and print the plan; build nothing
```

### Build pipeline stages

`build` runs these stages in order. Each writes its output under the work dir with a stamp of its inputs, so an unchanged stage is skipped on the next run.

| # | Stage | Output | Fails with |
|---|---|---|---|
| 1 | Prerequisites | — | 3 |
| 2 | Identify (XEX header, title id, executable SHA-256) | `work/identity.json` | 4 |
| 3 | Resolve package (index → manifest → API checks) or synthesize the generic one | `work/package/` | 4 |
| 4 | Fetch and verify pinned forks | cache | 5 |
| 5 | Lay out data (game, title update, DLC; APFS clones) | `work/data/` | 4 / 8 |
| 6a | Recompile (rexglue codegen + core passes) | `work/codegen/` | 6 |
| 6b | **Derived analysis** (below) | `work/analysis/*.json` | **9** |
| 7 | Generate project from templates, compile with the derived settings (LTO, fast paths) | `work/build/` | 7 |
| 8 | Pack, sign, atomic swap into `--out` | `.app` | 8 |

#### Stage 6b: derived analysis

The core computes every per-game input an optimisation or safety mechanism needs, from the game's executable and its generated code, for every game. Nothing in it is read from a package.

| Derivation | Feeds | Derived from |
|---|---|---|
| Barrier set: guest functions and sites that need memory barriers / ordering | guest-barrier pass, multi-core correctness | generated code: lock-prefixed sequences (`lwarx`/`stwcx.`), `sync`/`eieio`/`lwsync`, kernel synchronization imports and their callers |
| Hook and indirect-call sets: every indirect-call target, import thunk and callback that must stay reachable | direct-call pass, LTO (what must not be internalized or dropped) | XEX import table, function table, vtables and function pointers found in data sections, generated dispatch tables |
| setjmp / longjmp sites and the locals they need | setjmp-locals pass | calls to the imported or pattern-matched setjmp/longjmp routines |
| Stack range per thread and per function | stack checks, fast-path bounds | thread creation sizes from kernel imports, per-function frame sizes from generated prologues |
| Memory-access classes: accesses provably in guest RAM vs. possibly MMIO / GPU / physical aliases | memory-access fast paths | address provenance in generated code (base registers from known heaps, the stack and statics vs. unknown) |
| Whole-program layout: hot/cold split and translation-unit partition for LTO | compile stage | call graph from the generated code; PGO data only if a future core profile run produces it automatically |

Rules:
- Each derivation writes `analysis/<name>.json` with its result, its inputs' hashes and `status`: `derived` or `underivable` with a reason (e.g. "indirect call at 82A1B2C4: target table not found").
- A required derivation with status `underivable` stops the build with exit 9: "Could not derive <item> for <title>: <reason>. This is a core recompiler gap; please report it with <log path>." There is no per-game list to fall back on, and the manifest schema has no field for one.
- Derivations are deterministic: the same executable and SDK pin give byte-identical `analysis/*.json`. The release harness checks this.
- Packages may not override a derivation. A wrong derivation is a core bug, fixed in the core and confirmed on a second game.
- Developer-only `--unoptimised` (section 10, decision 10) disables every derived optimisation uniformly for all games and stamps the build record. It is not a per-game setting, and release gates refuse it.

### Inputs and outputs

- Inputs are read-only. Disc images are read in place; game data is placed into the work dir with APFS clones (`clonefile`), never hard links, never moves. On a non-APFS volume the CLI copies and says so.
- Output: `<out>/<bundle name>.app`, ad-hoc signed, with game data cloned inside, plus `Contents/Resources/metal360-build.json` (metal360 version, SDK commit, package id/version/commit, input hashes, DLC list, generic flag). The app never contains the input image itself.
- Atomic swap: build into `<out>/.<name>.app.tmp`, then rename over the old app (owner rule: no "(previous)" copies).
- Work dir keeps codegen output and the build tree for incremental rebuilds; stamps skip unchanged stages.

### Exit codes

| Code | Meaning | Example message |
|---|---|---|
| 0 | success | — |
| 1 | internal error (bug) | "Internal error: <type>: <detail>. Please file a bug with the log at <path>." |
| 2 | usage error | "--dlc needs a path." |
| 3 | prerequisites missing | "Xcode is not installed. Install it from the App Store, then run: sudo xcode-select -s /Applications/Xcode.app" |
| 4 | input refused | "This is title 4D5309C9 but its default.xex (sha256 1a2b…) is not a version the forza package knows. Supported: …" |
| 5 | dependency fetch / pin verification failed | "Pinned rexglue-sdk commit 1234abcd could not be fetched from <repo>. Check your network or git credentials." |
| 6 | codegen failed | "Recompiling default.xex failed at stage <pass>. Log: <path>" |
| 7 | compile / link failed | "Building the app failed. Log: <path>" |
| 8 | install / packing failed | "Could not write <out>: <reason>." |
| 9 | per-game analysis could not be derived | "Could not derive the barrier set for 415608C3: lock sequence at 8245A0F0 has no matching store. This is a core recompiler gap; please report it with <log>." |
| 130 | interrupted | — |

### Prerequisites (`doctor`, and the first step of `build`)

| Check | Requirement | Message when missing |
|---|---|---|
| OS | macOS 15 or newer | "metal360 needs macOS 15 or newer." |
| CPU | Apple silicon (arm64) | "metal360 builds for Apple silicon Macs only." |
| Xcode | full Xcode (not only Command Line Tools) selected; `xcrun -f metal` resolves | "Full Xcode is required for the Metal shader compiler. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app" |
| Licence accepted | `xcodebuild -license check` | "Accept the Xcode licence: sudo xcodebuild -license accept" |
| CMake | ≥ 3.25 | "CMake 3.25+ is required: brew install cmake" |
| Ninja | any | "Ninja is required: brew install ninja" |
| git | any | "git is required: xcode-select --install" |
| Python | ≥ 3.11 (the CLI itself) | enforced by the package metadata |
| Disk | ≥ 20 GB free on the work-dir volume | "The work dir needs about 20 GB free; <n> GB is free on <volume>." |
| Package extras | e.g. DXC from the LunarG Vulkan SDK if a package declares it | "This package needs dxc. Install the Vulkan SDK from https://vulkan.lunarg.com/sdk/home#mac" |

### DLC and title updates

- Each `--dlc` / `--title-update` path is a single STFS package or a folder scanned (non-recursively past one level) for STFS packages. Headers only are read to identify them.
- Title id must match the game; a mismatch is refused per package ("<file> is DLC for title X, not Y; skipped"). With `--strict`, any skip is exit 4.
- Content type 0x00000002 (marketplace) is unpacked into the folder `content/0000000000000000/<TID>/00000002/<package name>/`, with an `XCONTENT_AGGREGATE_DATA` header (plus the package's licence mask) at `Headers/00000002/<package name>.header`, as the SDK's content manager expects: it lists and mounts folders, not packed files. Content type 0x000B0000 (title update) is unpacked into `update/`; if several are given, the highest version wins and the rest are reported.
- The update's executable patches (`*.xexp`) are also placed beside the game's executables in `game/`. The SDK applies `<exe>p` whenever it loads `<exe>`, so code generation recompiles the updated code and the app runs it; without this the app would run the disc's code against the update's data files. A patch made for a different base executable fails its key check and code generation stops. The image that analysis reads (`image.bin`) has the same patch applied (`formats/xex_image.apply_patch`); an update that replaces the executable outright (no delta) is refused.
- Licence masks are read from the package header, never forged; the SDK's offline licensing decides what unlocks.
- The build record lists every package used with its SHA-256, so the DLC release gate can assert what the app shipped with.

## 5. Licence

### Choice: 0BSD (Zero-Clause BSD)

Recommendation: 0BSD for everything original in metal360.

- It is the most open OSI-approved licence: permission to use, copy, modify, distribute, with no attribution requirement on downstream users. That is the literal reading of "most open licence possible".
- It is compatible with every licence in the table below, including GPL-3.0 (permissive code can be combined into a GPL work).
- MIT is the fallback if the owner wants downstream users to keep a copyright notice; it costs nothing else (section 10, decision 1).

0BSD covers only code whose copyright the owner holds or which was contributed under 0BSD. Code adapted from MIT/BSD sources keeps its original header and is listed in NOTICE. GPL code never enters this repo.

### Compatibility per dependency

| Dependency | Licence | How metal360 uses it | Compatible with 0BSD core? | Obligation |
|---|---|---|---|---|
| rexglue-sdk (fork) | BSD-3-Clause | fetched by commit, compiled into the user's app | yes | user-built app: none for us; NOTICE lists it |
| Xenia (inside rexglue-sdk) | BSD-3-Clause | same | yes | same |
| XeniOS Metal backend (via Fable II Recomp, inside the fork) | BSD-3-Clause | same | yes | fork keeps `licenses/` + `provenance.json` |
| Fable II Recomp macOS (inside the fork) | MIT | same | yes | same |
| XenonRecomp / XenosRecomp | MIT | via the SDK | yes | same |
| FFmpeg, libmspack (SDK third-party) | LGPL-2.1+ | compiled by the user | yes for the tool; app is built locally, not distributed by us | if metal360 ever ships prebuilt apps: dynamic linking + source offer |
| MoltenVK, SDL3, fmt, spdlog, … (SDK third-party) | Apache-2.0 / zlib / MIT | compiled by the user | yes | NOTICE |
| switch2mac `pack_app.py` (github.com/seedds/nxnative 23790f8 via azmasm/switch2mac, dm/mac/pack_app.py + launcher.c; not Pinyon) | MIT (c) 2026 seedds | adapted into `build/pack.py` | yes | keep MIT header in that file + NOTICE |
| `patches/415608C3` (optional BO2 Zombies cheats pack) | 0BSD | our own patch file, no external GPL-3.0 fetch | yes | zero GPL-3.0 dependency |
| Clean-room formats, analysis & harness (`src/metal360/formats/`, `analysis/`, `harness/`) | 0BSD | original clean-room implementations | yes | — |

### NOTICE and attribution

`NOTICE` has one section per fetched or adapted project: name, URL, licence, what we use, and the pinned commit. CI fails if a pin in `deps/pins.toml` has no NOTICE section. The app's About panel shows the same text (SDK already ships per-library licences; follow-on).

### Per-file header policy

- Every original source file starts with an SPDX line: `// SPDX-License-Identifier: 0BSD` (or `#` for Python/TOML/shell).
- Adapted files keep the original copyright and SPDX id, then add `Modified by metal360 contributors` and a `Source:` line with URL and commit.
- Data files (TOML/JSON manifests, compat list) carry the SPDX line in a comment where the format allows; JSON schemas use `"$comment"`.
- The scanner (section 6) fails any new source file with no SPDX line, and any SPDX id other than an allow-list (`0BSD`, `MIT`, `BSD-3-Clause`, `BSD-2-Clause`, `Apache-2.0`, `Zlib`, `ISC`). `GPL-*` and `LGPL-*` are rejected in this repo.

## 6. Content safety

### Policy

Never in the repo, its history, its issues or its CI artifacts:
1. Game files of any kind: executables (XEX), disc images, STFS packages, game data, extracted assets, save data.
2. Microsoft code or files: kernel/HAL images, XDK headers or libraries, dashboard files.
3. Keys and firmware: XEX/console keys, keyvaults, NAND/flash dumps, certificates from consoles.
4. Recompiler output: generated C++ from a game, `gaps.toml`, disassembly listings, shader dumps.
5. Large binaries (> 1 MiB) of any kind, except allow-listed fixtures that are generated by our own scripts.
6. Known title assets: icons, artwork, audio, trailers, fonts from games.

Test fixtures are synthetic and built by a script in the repo that writes the bytes from documented header layouts.

### Scanner (`tools/safety/scan.py`)

Inputs: a list of paths (pre-commit passes staged files), or `--all` (CI: every tracked file), or `--history <range>` (release: every blob added in the range).

Checks, each with a stable rule id:

| Rule | Detects | How |
|---|---|---|
| S001 xex | XEX executables | magic `XEX2`/`XEX1` at offset 0 |
| S002 stfs | STFS packages | magic `CON `, `LIVE`, `PIRS` at offset 0 |
| S003 disc | Xbox disc images | `MICROSOFT*XBOX*MEDIA` at sector 32 of any of the known partition offsets |
| S004 xbe-pe | Xbox/Windows executables | `XBEH`, `MZ` header with PE signature |
| S005 extension | blocked extensions | `.xex .iso .xiso .god .stfs .xcp .xbe .bin .nand .ecc .kv .xexp .xdbf .xpr .xma .wmv .bik .rpf .big` and generated-code names (`*_recomp*.cpp`, `ppc_*.cpp`, `gaps.toml`) |
| S006 key | key material | known Xbox 360 key byte patterns (stored only as SHA-256 of 16-byte windows, so the scanner itself contains no key), plus 32-hex-char tokens on lines mentioning key/aes/rsa |
| S007 large | large binary | size > 1 MiB and not UTF-8 text, unless listed in `tools/safety/allow.toml` with its SHA-256 |
| S008 generated | recompiler output | text markers: the recompiler's PPC function-definition macros, import-thunk symbol names, "recompiled from" banner comments, disassembly-listing lines (guest address, instruction word, mnemonic), more than 200 guest `sub_` symbols in one file (exact patterns in `tools/safety/scan.py`) |
| S009 assets | title assets | known asset hash list (`tools/safety/known-assets.sha256`, filled by the release harness from the owner's dumps, hashes only); image/audio files outside `docs/` and `tests/fixtures/` |
| S010 spdx | missing / disallowed licence header on source files | first 5 lines |

Output: one line per finding `path:rule:message`; exit 0 clean, 1 findings, 2 usage error. `--json` for CI annotations.

Where it runs: pre-commit hook (`.pre-commit-config.yaml`, local hook, no network); CI on every push and PR (`--all`); release job (`--history <last tag>..HEAD`). The scanner has its own unit tests that build each forbidden pattern in memory, so no forbidden bytes are ever committed as fixtures.

## 7. Compatibility list

### Format

`compat/compat.toml` is the source of truth; `docs/compat.md` is generated from it by `metal360 compat --markdown`, and CI fails if they differ.

```toml
schema = 1

[[title]]
title_id = "454107D9"
name = "Need for Speed: Most Wanted"
package = "nfsmw"                  # or "" for generic-only
level = "gameplay-issues"          # playable | gameplay-issues | menu | boots | untested
tested = "2026-11-14"
metal360 = "0.1.0"                 # version the evidence was taken with
sdk = "c94f5ebd"                   # pinned SDK commit (short)
notes = "Reaches free roam; race fps not yet measured."
issues = ["audio stream race (core debt)"]
[title.evidence]
boot = "harness run id or summary.txt digest"
gameplay = ""
replay = ""
dlc = ""
```

### Levels and required evidence

| Level | Meaning | Evidence required |
|---|---|---|
| playable | Plays start to finish as on console; no known blockers | boot gate pass + gameplay gate (scripted route reaches gameplay, no crash for 300 s) + replay bit-exact gate + DLC gate if the game has DLC |
| gameplay-issues | Reaches gameplay; known issues | boot gate pass + gameplay gate pass; issues listed |
| menu | Reaches the title or main menu; not gameplay | boot gate pass with a frame capture of the menu |
| boots | Starts and draws, does not reach the menu | boot gate run with frames > 0 |
| untested | Nobody has run it | none |

Evidence values are harness summary digests (SHA-256 of `summary.txt`) plus run ids; never screenshots of the game in the repo. Today's seed values: BO2 gameplay-issues → playable after gates; NFSMW gameplay-issues; Forza menu; BO1 boots.

## 8. Release test harness

### Layers

| Layer | Runs where | Needs game files? | What |
|---|---|---|---|
| Unit tests | CI (Linux + macOS), local | no | CLI parsing, exit codes, doctor checks with faked tools, pin parsing, package schema validation, compat render, scanner rules, formats readers on synthetic headers |
| No-game fixture | CI (macOS), local | no | `build --dry-run` on a synthetic disc folder with a generated fake XEX header (valid header, no code) → asserts identify, package match, refusal messages and exit codes; harness self-test with fake game scripts (port of `test_harness.sh`) |
| SDK smoke | CI (macOS, on pin change and release tags only) | no | fetch the pinned SDK, configure + build the SDK runtime library and the test recompiler target (`rexglue test_recompiler` on its own synthetic PPC tests) |
| Game-backed release gates | local only, owner's Mac, owner's dumps | yes | per title: boot gate, gameplay gate, replay bit-exactness gate, DLC load gate |

### Game-backed gates (local)

Run by `harness/release-gates.sh <title>` through runq (normal class), every launch minimized and muted (`--window_start_minimized=true`, `REX_AUDIO_MUTE=true`):

1. Build gate: `metal360 build` from the owner's dump → app built from pinned commits; build record checked.
2. Boot gate: clean-room `0BSD` implementation (`harness/boot_gate.py`) — exit 0 pass, 1 regression, 2 setup error, 3 crash/no frames; outputs `game.log`, `perf.tsv`, `summary.txt`.
3. Gameplay gate: a scripted route (virtual-pad script) reaches gameplay and runs 300 s without crash; frame-time budget from `perf.tsv`.
4. Replay bit-exactness gate: replays a recorded input file (`.xtr`) twice and against the stored golden digest of the guest-visible state (frame hashes via `scenediff.py`); any divergence fails.
5. Derivation gate: build twice from clean work dirs; `analysis/*.json` must be byte-identical and every required derivation `derived`. A new derivation, or a speed change that depends on one, also passes on a second game before it ships.
6. DLC gate: build with the owner's DLC, boot, and assert from the log that the content manager enumerated every package in the build record (e.g. BO2 DLC maps listed).

Results are written to `harness/results/<date>/<title>/` outside the repo (owner's machine) and summarized (digests only) into `compat/compat.toml` evidence.

### What GitHub Actions can and cannot run

- Can: scanner, unit tests, generated-file checks, no-game fixtures, SDK build smoke on macos runners (Xcode present, no GPU validation needed), schema validation.
- Cannot: anything needing a game (no game files may ever reach CI), Metal rendering correctness (hosted macOS runners are VMs without a reliable GPU path), performance gates, DLC gates.
- CI scheduling: Linux runs scanner + unit tests on every push; macOS jobs run on PRs touching `src/`, `deps/` or `harness/`, and on tags.

## 9. Release checklist and versioning

### Versioning

- metal360 uses SemVer `MAJOR.MINOR.PATCH`. `0.x` until the CLI and package API are declared stable.
- MAJOR: package API version bump or an incompatible CLI change (removed command/flag, changed exit code meaning).
- MINOR: new commands/flags, new packages, SDK pin bumps that pass all gates.
- PATCH: fixes with no interface change.
- The package API integer and the pinned SDK `game_api` are printed by `metal360 version` and stored in every build record.

### Checklist (docs/release.md)

1. `deps/pins.toml` points at commits reachable on the forks' published branches (for a public release: public repos only).
2. Scanner over full history since the last tag is clean (`--history`).
3. CI green on the release commit (Linux + macOS).
4. Local game-backed gates run on the release commit for every title at "menu" or better; results summarized in `compat/compat.toml`; `docs/compat.md` regenerated.
5. NOTICE matches pins and adapted files; every source file has an allowed SPDX id.
6. CHANGELOG entry; package API / game_api changes called out.
7. Tag `vX.Y.Z` signed by the owner; GitHub release with notes only (no binaries until decision 6).
8. Owner go for anything public (repo visibility, fork branches).

## 10. Architectural notes and open decisions

1. **Licence (`0BSD`).** All original Metal360 code is licensed under `0BSD` (no attribution obligation on downstream users). Adapted permissive files keep their original SPDX headers and `NOTICE` entries.
2. **SDK publication.** Public releases pin `deps/pins.toml` to a publicly reachable commit of `rexglue-sdk`. SDK implementation and provenance remain in the SDK repository.
3. **Clean-room tooling.** Format readers (`XEX`, `XDVDFS`, `STFS`, `SVOD`, `.m360`), stage 6b analyses, and the test harness are clean-room `0BSD` implementations.
4. **Game-derived data in packages.** `overrides.toml` holds function addresses and sizes only, with zero disassembly or game symbols.
5. **XEX decryption key in the SDK.** `rexglue-sdk` contains the retail XEX AES key upstream; `metal360` never contains any key material (enforced by scanner rule `S006`).
6. **Prebuilt binaries.** Shipping source-only CLI releases (Python) keeps the tool free of LGPL runtime distribution obligations. Prebuilt iOS `.ipa` distributions follow the dynamic-framework LGPL-2.1 procedure in [IOS-PIPELINE.md](IOS-PIPELINE.md). Retail game data is never distributed.
7. **In-repo `0BSD` packages.** None remain: every game builds generically. Any package added later lives in-repo under `0BSD` with zero GPL-3.0 dependency; the optional Black Ops II Zombies cheats pack is a plain `0BSD` patch file in `patches/415608C3`.
8. **Retiring per-game debt.** Each `native/` hook or cvar workaround is tracked as debt in its manifest so fixes migrate into the shared core over time.
9. **Name and trademarks.** Xbox and Xbox 360 are trademarks of Microsoft; Metal360 is an independent project not affiliated with or endorsed by Microsoft.
10. **Developer escape (`--unoptimised`).** A uniform `--unoptimised` flag disables derived optimizations identically across all games for debugging and is stamped in the build record (refused by release gates).
