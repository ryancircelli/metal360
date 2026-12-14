# Game packages

Extracted from [DESIGN.md](DESIGN.md) section 3. The JSON schema is [schema/game-package.schema.json](../schema/game-package.schema.json); the native header is [include/metal360/package_api.h](../include/metal360/package_api.h).

## Contents

A game package is a directory with one manifest and optional extras:

```
<package>/
  metal360-package.toml          required; schema/game-package.schema.json
  overrides.toml                 optional, debt; correctness hints the recompiler cannot yet find itself (function bounds only)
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
overrides = "overrides.toml"      # optional, debt: function bounds the recompiler cannot find yet
modules = [                       # optional additional XEX modules loaded by the title
  { file = "Facade_default.xex", sha256 = "64 lowercase hex digits", overrides = "facade-overrides.toml" },
]
launch_modules = [                # optional other title executables, each its own binary (BO1 default_mp.xex)
  { file = "default_mp.xex", sha256 = "64 lowercase hex digits", binary = "bo1_mp", overrides = "mp-overrides.toml" },
]
# A launch module is a whole executable the title starts with XamLoaderLaunchTitle (unlike `modules`, which load
# into the same process). metal360 recompiles it into its own binary beside the main one; every binary's
# compiled-in manifest lists the others as [[launch_modules]], and the core (rex/launch_handover.h) replaces the
# process with the named binary, carrying the launch data across. Needs an SDK from commit 5159b5d9 on.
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
# bundle_id = "com.example.game"   # optional: the whole id, wins over bundle_id_suffix (keeps an existing app identity)

[dlc]
content_types = ["00000002"]       # marketplace content accepted for this title

[native]                           # present only if native/ exists
entry = "RegisterPackage"
game_api = 2                       # SDK GameApi contract version it compiles against
debt = ["example: what the hook works around and the core fix that removes it"]  # every per-game fix is listed as debt
```

## Guide pages

Settings-only Guide pages can be declared as package data. Each row binds to a
registered setting and edits through the settings registry. `toggle` rows use a
boolean setting; `choice` rows use the listed strings as both stored values and
visible labels. No package native component is needed for these rows.

```toml
[guide]
[[guide.pages]]
title = "Example"
description = "Settings for this title."

[[guide.pages.settings]]
label = "Enable option"
cvar = "gpu.example_option"
type = "toggle"

[[guide.pages.settings]]
label = "Mode"
cvar = "gpu.example_mode"
type = "choice"
choices = ["fast", "accurate"]
```

The converter carries these definitions into the compiled engine game manifest,
where the shared Guide registers them.

## How the core loads a package

Packages are source-level plugins resolved at build time, not runtime dylibs. A recompiled game is one static binary; a runtime plugin ABI would add a C ABI shim, symbol versioning and code signing work for no user-visible gain.

1. `build` reads the title id from the XEX execution-info header (unencrypted).
2. It looks the title id up in `packages/index.toml`. Entries are either in-repo (`path = "packages/454107D9"`) or external (`repo`, `commit`, `subdir`, `sha256` of the manifest), fetched by commit like the SDK.
3. The manifest is validated against the schema. `core_api` must include this metal360's package API version; `native.game_api` must equal the pinned SDK's `game_api`. A mismatch is exit 4 with the two versions named.
4. The executable's SHA-256 must be in `accepted_executables`. A miss is refused with the hash printed, so a new disc revision is a one-line package change.
5. The core generates the CMake project from `src/metal360/templates/`: the rexglue codegen manifest, the compiled-in game manifest from `[runtime]`, the guest-memory header, and `add_subdirectory(native)` if present.
6. With no `native/`, the generated shell's `rex::RegisterGame` alone only applies the compiled-in manifest (`rex::UseGameManifest`).

The native contract is `include/metal360/package_api.h`: a package defines exactly one `void metal360::RegisterPackage(rex::GameApi&)` (declared in the header; the generated shell defines the binary's single `rex::RegisterGame` and calls it) and may use only the `rex::GameApi` hooks (`OnConfigurePaths`, `OnConfigLoaded`, `OnPostInitLogging`, `OnPreSetup`, `OnLoadXexImage`, `OnPostSetup`, `OnHoldModuleLaunch`, `OnShutdown`) plus the guest-memory helpers. Anything else it needs is a request for a new core hook, not a private reach into the SDK.

## Versioning

- metal360 package API: an integer (`2` today). Bumped when the manifest schema or the native contract changes incompatibly. Additive manifest keys do not bump it.
- `game_api`: the SDK's GameApi contract version, recorded in `deps/pins.toml`. A pin bump that changes GameApi bumps it, and every native package must be updated in the same release.
- Package `version`: semver, owned by the package author. The build record in the app stores package id + version + commit.

## No package: the generic attempt

If no package matches, `build` stops with "No package for title <TID> (<name from XEX>). Run again with --generic to attempt it with default settings." With `--generic`:

- a manifest is synthesized in the work dir: title id, `default.xex`, Metal, no overrides, no native component;
- the same pipeline runs as for a packaged game, including the derived-analysis stage and its optimisations;
- codegen runs with automatic gap detection (today's `codegen_gaps.py` behaviour as a core codegen feature, regenerated on every build and never committed);
- the app is built and stamped "generic, untested";
- the CLI prints the `metal360 compat report` command to record the result.

The generic path is the main way the compatibility list grows, and the measure of whether a fix really is "core".

## Boundary between core and game packages

| Item | Kind | Where it lives |
|---|---|---|
| Title ID, accepted executable SHA-256 hashes, companion modules / launch modules | per-game data | package `[title]` + `[codegen]` |
| App display name, bundle ID, microphone usage string (the support folder is always the title id) | per-game data | package `[app]` |
| Default renderer/runtime cvar workarounds (each documented as core debt) | per-game data | package `[runtime.cvars]` |
| Guide settings pages (toggles, choices, presets) | per-game data | package `[[guide.pages]]` |
| Recompiler function-bound hints (`overrides.toml`, addresses & sizes only) | per-game debt | package `overrides.toml` |
| CMake project, guest-memory header, codegen manifest | generic | generated by core templates |
| Code gaps (`gaps.toml`), barrier sets, hook sets, `setjmp`/`longjmp`, stack ranges, LTO | derived | core stage 6b (`src/metal360/analysis/`), regenerated per build, never committed |
| Format readers (XEX, XDVDFS/ISO, STFS, SVOD/GOD, `.m360`) | generic | core `src/metal360/formats/` (`0BSD`) |
| Optional per-game native hooks (`RegisterPackage`, each with a `debt` entry) | per-game debt | package `native/` (`0BSD`); no in-repo package uses it, all 11 are zero-C++ |


## Zero-manifest builds

A package is optional. Pointed at a game folder or disc image with no matching package, `metal360 build`:

1. reads the title id from the execution-info header of `default.xex` (a name such as `415608C3 [Call of Duty Black Ops II]`
   is accepted anywhere a title id is, and the suffix is ignored);
2. scans the laid-out game data for every other file that starts with an XEX2 header: a title executable at the top
   level (`default_mp.xex`) becomes a companion binary reached with `XamLoaderLaunchTitle`; a DLL module (module flag
   0x8) or any module in a subfolder becomes a module of the main executable (`*.dll`, `*.xex.DLL`, ...);
3. looks for optional overrides by title id: `overrides/<title_id>[ name].toml` or `packages/<title_id>[ name]/overrides.toml`
   (a companion executable's file is `<name>-overrides.toml` beside it, e.g. `default_mp-overrides.toml`). With none,
   the build proceeds with no overrides.

Use a package manifest only for what discovery cannot know: Guide pages, runtime cvars, accepted executable hashes,
app name and identity.
