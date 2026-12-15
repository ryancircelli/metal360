<!-- SPDX-License-Identifier: 0BSD -->
# Adding a game

This is the path five real titles took (Gears of War, Assassin's Creed, Mass Effect 2, Fallout 3 GOTY, Halo 3),
in order, with what actually broke. You need your own copy of the game as a disc image or an extracted folder. Nothing
below puts game data in the repository.

Rule zero: **a failure is a core bug until proven otherwise.** Gears needed no per-game code at all. When something
breaks, find the shared cause (recompiler, kernel, GPU, audio) and fix it for every game. A per-game hook is the
last resort and must be listed as debt ([package-manifest.md](package-manifest.md), `[native]`).

## 0. Prerequisites

```sh
python3 -m metal360 doctor        # every failed check prints a one-line fix
python3 -m metal360 deps status   # the pinned engine must say "fetched"
```

## 1. Identify

```sh
python3 -m metal360 identify /path/to/game-disc-or-folder
```

Record three things from the output: the **title id** (8 hex digits), the **SHA-256 of `default.xex`**, and whether the
title has more executables. Look for:

- **A second executable** the game starts with `XamLoaderLaunchTitle` (Black Ops: `default_mp.xex`). Each becomes a
  `launch_modules` entry.
- **Extra modules** it loads into the same process (NFS Hot Pursuit 2010, NFS 2012 and Halo 3 name them `*.xex.DLL`).
  Each becomes a `modules` entry.
- **More than one disc** (Mass Effect 2 has two). See step 7.
- **Title updates**. An update's code patch (`.xexp`) is not applied yet; check whether the game boots without it.

## 2. Try it without a package

```sh
python3 -m metal360 build /path/to/game --generic --dry-run
python3 -m metal360 build /path/to/game --generic --work /path/to/work --out /path/to/Game.app
```

No package is needed: a title without one builds with everything read from the game itself.

- Companion DLL modules (DLL-flagged XEX2 images, or any XEX2 image in a subfolder, such as `waves/L360.dll`) are loaded with the main executable.
- A second top-level executable of the same title (`default_mp.xex`) becomes its own launch module and binary, named `<game id>_mp`.
- `.xexp` title-update deltas, the console's `$SystemUpdate` folder and another title's executables are ignored.
- The app name and `io.metal360.<game id>` bundle id come from the title's row in `compat/compat.toml` (`slug`); add the row for a new title. `--bundle-id` and `--bundle-name` keep an older app's identity.
- Every game gets the same default settings (windowed, controller slots remembered) and a General Guide page.

If it builds and boots, you need no package. `--generic` skips a matching package.

## 3. Write the package

Start from the example below (name the folder after the title id). Most games need no package at all: try a generic build first. The minimum for a plain single-executable game:

```toml
# SPDX-License-Identifier: 0BSD
schema = 1

[package]
id = "mygame"                 # lowercase slug; becomes the package id and the app's default identity
name = "My Game"
version = "0.1.0"
core_api = ">=2,<3"
licence = "0BSD"

[title]
title_ids = ["AABBCCDD"]
executable = "default.xex"
accepted_executables = [
  { sha256 = "<64 lowercase hex digits from identify>", label = "disc, default.xex" },
]

[runtime]
gpu_plugin = "metal"

[app]
bundle_name = "My Game"
bundle_id_suffix = "mygame"
```

Add the package to `packages/index.toml` (`id`, `title_ids`, `status = "planned"` until a gate passes, `path`,
`licence`), then run `python3 -m metal360 packages list` and `packages info mygame` to confirm it parses. A
manifest is validated the same way the build does, so bad keys fail here (exit 4). Reference:
[package-manifest.md](package-manifest.md).

Never write per-game optimisation, barrier, hook or stack settings. They are refused.

## 4. Build with the package

```sh
python3 -m metal360 build /path/to/game --package packages/mygame --work /path/to/work --out /path/to/MyGame.app
```

Read `<work>/logs/build.log` and `<work>/analysis/summary.json`. What the five bring-ups saw:

| Game | Functions | Notes |
|---|---|---|
| Gears of War | 32,351 | 267 gap entries + 7 tail entries; no unresolved branches; 1,163 Ninja steps; no core change |
| Assassin's Creed | 38,643 | 301 gap entries; a hidden VMX128-only gap crashed after the title (see troubleshooting) |
| Mass Effect 2 | 60,672 | 481 gap entries, 5 tail targets; both discs share one generated code image |
| Fallout 3 GOTY | 63,126 | 0 unresolved branches; gaps had to be fed back into a second codegen (now the gaps loop does it) |

A *gap* is code the recompiler did not find by walking from the entry point: vtable targets, jump-table
targets, functions only reached indirectly. The gaps loop registers them and regenerates. If the build ends with
unresolved branches or "call to unregistered function" at run time, see [troubleshooting.md](troubleshooting.md). If a
function's bounds still cannot be found, add it to `overrides.toml` (address and size only, no disassembly) and
note it as debt.

## 5. Boot gate

```sh
python3 harness/boot_gate.py --app /path/to/MyGame.app --route smoke
```

`smoke` boots for 45 s with no input, muted and minimized, and passes if the process is alive, frames drew and the log is
clean. Then look at a screenshot. A gate that exits 0 with a black frame is not a pass. The bring-up milestones, each
confirmed by viewing a screenshot:

1. first frame (legal screen or Bink video)
2. title / main menu
3. more than 2 minutes of real gameplay with scripted input
4. the app starts from the bundle, `codesign --verify --deep --strict` passes

Input is scripted through the route file ([testing.md](testing.md)). Real input devices are never used in tests.

## 6. Iterate on failures

Collect the first fatal line in the game log, then find the shared cause. Real examples, each fixed in the engine
rather than in the game:

- Fallout 3 froze after the birth cutscene because the headless text-input answer reached the game byte-swapped. The
  game kept re-asking, and every ask raised the system-UI flag that pauses its world. The fix and a unit test went into
  the engine.
- Assassin's Creed jumped into an "unregistered function" whose 24-byte method used a VMX128 word the
  disassembler read as data. The fix was in the gap finder, and it affects every game's gap list.
- Hot Pursuit and NFS 2012 built, then died at boot with `no mount covers 'ALASKA.XEX.DLL'` (and `HAWAII.XEX.DLL`)
  followed by an invalid function. The build side only needed codegen `modules` to accept `.xex.DLL` and nested
  paths. The runtime mount failure is an open engine bug, not something to patch in the package.

Keep each fix a separate commit with its evidence.

## 7. Multi-disc games

Mass Effect 2 ships on two discs whose `default.xex` containers differ only in their disc-number metadata while their decoded executable code is identical, so one generated image serves both. Pass extra discs to `metal360 build` with `--disc` (or to `metal360 pack-m360` with repeatable `--god` / `--disc2-dir` / `--disc3-dir`): each extra disc is staged as `data/disc<N>/` beside `data/game/` (or mount `disc2`, `disc3` in `.m360`). See [multi-disc.md](multi-disc.md) and [M360-FORMAT.md](M360-FORMAT.md).

## 8. Record the result

- Set `status = "available"` in `packages/index.toml` only after the gates pass.
- Add the result to `compat/compat.toml` and regenerate:

```sh
PYTHONPATH=src python3 -m metal360 compat --markdown > docs/compat.md
```

- Run the unit tests and the content scanner before committing ([testing.md](testing.md)).
- Write a short `PROVENANCE.md` in the package saying where each file came from ([licensing-and-provenance.md](licensing-and-provenance.md)).

## Not done yet, by design

- A title update's code patch (`.xexp`) is not applied.
- A game that boots but looks wrong is not "working"; compat levels are recorded per title in `compat/compat.toml`.
