<!-- SPDX-License-Identifier: 0BSD -->
# Package manifest reference

Files a package may contain, and every key the code reads. The enforcing code is `src/metal360/packages.py`
(`validate_manifest`); the JSON schema is `schema/game-package.schema.json`. The contract and loading steps are in
[package-interface.md](package-interface.md). Check any package with `python3 -m metal360 packages info <id>`.

## Layout

```
packages/<id>/
  metal360-package.toml    required
  overrides.toml           optional: function bounds the recompiler cannot find yet
  <module>-overrides.toml  optional: one per extra module or launch module
  NOTICE, PROVENANCE.md    where the package's facts came from (required for new packages by project rule)
  LICENSE                  required if native/ exists or the package is external
  native/                  optional native hooks (CMakeLists.txt, src/*.cpp); needs [native]. Its CMakeLists runs
                           once per binary (main and each launch module); METAL360_GAME_TARGET names the binary
```

## `metal360-package.toml`

Unknown top-level sections are refused. Allowed: `schema`, `package`, `title`, `codegen`, `runtime`, `app`, `dlc`,
`native`, `guide`, `guest`, `migrate`, `test`.

| Key | Required | Meaning |
|---|---|---|
| `schema` | yes | must be `1` |
| `[package].id` | yes | lowercase slug `[a-z0-9][a-z0-9-]{0,31}`; must match the index |
| `[package].name` | yes | display name |
| `[package].version` | yes | semver of the package, e.g. `0.1.0` |
| `[package].core_api` | yes | package API range this was written for, e.g. `">=2,<3"`; this metal360 provides API 2 |
| `[package].licence` | yes | SPDX id of the package |
| `[title].title_ids` | yes | list of 8-digit uppercase hex title ids |
| `[title].executable` | no | bare file name ending `.xex`; default `default.xex` |
| `[title].accepted_executables` | yes | array of `{ sha256 = "64 lowercase hex", label = "..." }`; the input executable must match one or the build exits 4 |
| `[title].required_title_update` | no | recorded; not enforced yet |
| `[codegen].overrides` | no | relative path to `overrides.toml` |
| `[[codegen.modules]]` | no | extra XEX or DLL module loaded into the same process (supports `.xex`, `.dll`, `.xex.DLL`, and safe relative paths like `waves/L360.dll`): `file`, `sha256`, `guest_path` (default `file`), `overrides` |
| `[[codegen.launch_modules]]` | no | another title executable started with `XamLoaderLaunchTitle`, built as its own binary: `file`, `sha256`, `binary` (`[a-z][a-z0-9_]*`, unique, e.g. `bo1_mp`), `overrides` |
| `[runtime].gpu_plugin` | no | `"metal"` |
| `[runtime.renderer]` | no | renderer defaults, compiled into the game manifest |
| `[runtime.cvars]` | no | default cvar values compiled into the game manifest; the user's settings file overrides them. Each one is a workaround: comment the core fix that retires it |
| `[app].bundle_name` | no | app name (`<bundle_name>.app`) |
| `[app].bundle_id_suffix` | no | bundle id becomes `io.metal360.<suffix>`; default is the package id |
| `[app].bundle_id` | no | full bundle id; wins over the suffix (used to keep an existing app's settings and saves) |
| `[app].support_name` | no | folder name under `~/Library/Application Support` and `~/Library/Logs`; default is the game id |
| `[app].microphone` | no | text for `NSMicrophoneUsageDescription`; set only if the game uses voice chat |
| `[dlc].content_types` | no | extra DLC content types, 8 hex digits each |
| `[native].entry` | no | `RegisterPackage` |
| `[native].game_api` | with `[native]` | engine game API the hooks were written for; must equal the pin's `game_api` or the build exits 4 |
| `[native].debt` | with `[native]` | non-empty list: why each hook exists and which core fix removes it |

Refused anywhere in the file, at any depth (`FORBIDDEN_TUNING_KEYS`): `passes`, `lto`, `pgo`, `optimise`, `optimize`,
`optimisation`, `optimization`, `fast_paths`, `fastpath`, `barriers`, `barrier_set`, `hooks`, `hook_set`,
`stack_range`, `hot_functions`, `setjmp_address`, `longjmp_address`. The core derives all of those.

Known drift: `schema/game-package.schema.json` lists only `bundle_name`, `bundle_id_suffix` and `microphone` under `[app]`
with `additionalProperties: false`, while `packages/bo1` uses `bundle_id` and `support_name` and the code
accepts them. The code is authoritative.

### Example (a package with a second executable and runtime workaround)

`packages/bo1/metal360-package.toml` is the reference: it has `accepted_executables`, one `launch_modules` entry with its
own overrides file, a `[runtime.cvars]` workaround with a debt comment, and `[app]` identity keys. Packages may define named build-time identities under `[app.identities.<name>]` (every in-repo package defines
`[app.identities.unified]` with `io.metal360.<id>` and support folder `<id>`); `metal360 build ... --identity <name>`
selects one. The ordinary `[app]` identity remains the default.

Packages that support migrating update payloads or legacy support folders declare `[migrate]` with
`legacy_support_names = [...]` (and optionally `allow_preserve_update = true` and `preserve_update_identities = ["owner"]`).
`legacy_support_names` is stamped into `Info.plist` as `Metal360LegacySupportNames` and drives one-time, non-destructive,
collision-safe support-folder migration via `metal360.migrate`. When `allow_preserve_update = true`,
`metal360 build ... --preserve-update-from <app-clone>` (with a permitted `--identity`, if restricted) carries the
existing `Contents/Resources/data/update` payload into the new bundle. Pass an app clone; live Launcher and Application
Support paths are refused. Missing files are cloned into the package. Identical paths are retained once, while a
same-name file with different contents stops the build rather than silently replacing either version.

## `overrides.toml`

```toml
[functions]
"0x8285CC90" = { size = 0xC4 }    # guest address -> size in bytes
```

Addresses and sizes only: no disassembly, no names derived from the game's symbols. Each entry is a recompiler bug to fix
in the core. A launch module or extra module may name its own file in its `overrides` key.

## `packages/index.toml`

```toml
schema = 1
[[package]]
id = "bo1"                     # unique slug
title_ids = ["41560855"]       # a title id may be claimed by one package only
status = "planned"             # planned = reserved, not yet buildable; available = gates passed
path = "packages/bo1"          # in-repo package: path
licence = "0BSD"
# External package instead of path:
#   repo = "https://github.com/…/….git"
#   commit = "<full 40-character sha>"
#   subdir = "games/bo2"
```

Exactly one of `path` or `repo` must be set; external packages need a full 40-character commit. A malformed index is
an internal error (exit 1).

## Checking your work

```sh
python3 -m metal360 packages list
python3 -m metal360 packages info <id>
PYTHONPATH=src python3 -m unittest tests.unit.test_game_packages
```
