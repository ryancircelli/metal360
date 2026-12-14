# Releases

Extracted from [DESIGN.md](DESIGN.md) sections 8 and 9.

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
2. Boot gate: clean-room `0BSD` boot gate (`harness/boot_gate.py`) — exit 0 pass, 1 regression, 2 setup error, 3 crash/no frames; outputs `game.log`, `perf.tsv`, `summary.txt`.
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
7. Tag `vX.Y.Z` signed by a maintainer; GitHub release with release notes.
8. Confirm `deps/pins.toml` and all documentation links point only to public repositories.


## Harness reference (what is in `harness/`)

| File | Role |
|---|---|
| `boot_gate.py` | One launch of a built game, muted and minimized, scripted pads, log and perf checks. Behaviour contract: `harness/spec/boot-gate.md`. Exit 0 pass, 1 regression, 2 setup error, 3 crash or no frames, 77 skip. |
| `release_gates.py`, `release-gates.sh` | The game-backed gates (build, boot, gameplay, replay, derivation, dlc) for one title. Runs the boot gate through runq (`--no-runq` for tests). Appends one evidence line per gate to `<results>/<date>/<title>/evidence.txt`. |
| `perf_summary.py` | Frame-time statistics and baseline comparison from a perf log (`docs/perf-log-format.md`). |
| `scenediff.py` | Golden-frame scoring for scene runs. |
| `routes/*.route` | Run descriptions: `duration_s` plus `REX_` settings. |
| `fixtures/perf_ok.tsv` | A well-formed perf log used by the fake games. |

### Running the gates (owner's Mac)

```
harness/release-gates.sh <title> --app "<App>.app" --build-record <build-record.json> \
    --route-gameplay <route> --replay <pad script> --golden <digest file> [--bless] \
    --analysis-a <work1>/analysis --analysis-b <work2>/analysis
```

Gates without their inputs print `skip` (a skip is never a pass). The evidence line is
`<title> <gate> <pass|fail|skip> <sha256 of the gate's summary> <run id>`; copy `pass` digests into the title's
`[title.evidence]` in `compat/compat.toml`. Recordings, captures and logs stay in the run directory.

### Contracts the build must meet

- The game honours `REX_PERF_LOG`, `REX_EXIT_ON_ERROR`, `REX_CAPTURE_EVERY_S` and `REX_HID_VIRTUAL_PAD_SCRIPT`
  (spec: `harness/spec/boot-gate.md`). A game that ignores `REX_PERF_LOG` fails the boot gate with exit 3.
- Build record JSON: `sdk`, `metal360`, optional `unpinned_sdk`/`unoptimised` (either refuses the build gate) and
  `packages: [{name, sha256, kind}]` (`kind` defaults to `dlc`).
- Replay: the "recorded input" is a virtual-pad script; the gate runs it twice, hashes the capture frames, and
  requires both runs and the stored golden digest to match.
