<!-- SPDX-License-Identifier: 0BSD -->
# Testing tools

Three layers, from cheap to expensive. The first two need no game files and run in CI; the third needs your own game
and a Mac.

## 1. Unit tests and the content scanner

```sh
git config core.hooksPath .githooks                         # once: the pre-commit scan
PYTHONPATH=src python3 -m unittest discover -s tests -t .   # 200 tests, about 45 s
python3 -I harness/gates/test_driving.py                    # OCR driving-gate regression tests (macOS)
python3 tools/safety/scan.py --all                          # content-safety scanner over the tree
python3 tools/safety/scan.py --history BASE..HEAD           # ...and over the commits you are about to push
```

Doc examples that run for real: `python3 -m metal360 doctor`, `deps status`, `packages list`, `packages info <id>`,
`compat --markdown`, `version`, and `build INPUT --dry-run`. The scanner rules are in [content-safety.md](content-safety.md).

## 2. Boot gate

`harness/boot_gate.py` launches one built app (or bare executable) for a fixed time with scripted input, muted and
minimized, and decides pass or fail. Full behaviour: `harness/spec/boot-gate.md`.

```sh
python3 harness/boot_gate.py --app /path/to/Game.app --route smoke --out /tmp/gate-out
```

| Exit | Meaning |
|---|---|
| 0 | pass |
| 1 | regression: a log check failed, perf worse than `--baseline`, or `--strict` hit a known defect |
| 2 | setup error (missing route, app, no free UDP port offset) |
| 3 | the game crashed, ended early, or produced no frames or perf log |
| 77 | skipped (not macOS) |

Options: `--exe PATH --data DIR` for a bare executable, `--pads sdk|game`, `--port-offset N`, `--baseline perf.tsv`,
`--strict`, `--keep-running`. The log checks fail on `unregistered function`, `MISMATCH`, `lost wake`, a
`[relaunch] restarting` line (unless the route allows it), `signal delivery failed` before shutdown, and repeated
primitive-restart warnings. Outputs in `--out`: `game.log`, `perf.tsv`, `summary.txt`, `summary.json`, `stdout.txt`,
`captures/`. Perf log format: [perf-log-format.md](perf-log-format.md). `perf_summary.py LOG [--baseline B] [--json F]`
reads it on its own.

### Routes

A route is a text file of `key = value` lines (`#` comments). `harness/routes/` holds `smoke` (45 s, no input),
`mp1` and `zomb4`; `harness/gates/routes/` holds the per-game drive routes.

| Key | Meaning |
|---|---|
| `duration_s` | run time in seconds |
| `allow_relaunch` | let the game restart itself (Fallout 3 relaunches once at the title) |
| `players` | number of virtual pads |
| `pad1` .. `pad4` | virtual-pad script (in the default `--pads sdk` mode the route file itself is passed to the engine as `REX_HID_VIRTUAL_PAD_SCRIPT`; `--pads game` instead exports uppercase `PAD*`/`BUTTONS*` lines for a game's own test pads): `START-END:button` taps, `0:until_log "TEXT" TIMEOUT` and `wait_log "TEXT" TIMEOUT` to wait on the log |
| `REX_<NAME>` or bare `<NAME>` | exported to the game as `REX_<NAME>` |

The gate always sets: log level info, audio mute, window minimized, `REX_EXIT_ON_ERROR=true`, a private support and log
directory, and its own UDP port offset. **Tests never open a real input device**: virtual pads only. Do not unmute or
show a window for a test; read captures instead.

## 3. Standard per-game gates

`harness/gates/gate.py` is one command per gate and game. It prints one line, `PASS|FAIL <gate> <game> <facts> | <evidence>`,
and exits 0 pass, 1 fail, 2 setup error. Games: `bo2 nfsmw fh1 nfshp bo1`. Details: [harness/gates/README.md](../harness/gates/README.md).

| Gate | What it proves |
|---|---|
| `boot GAME` | boots, the control channel answers, frames draw, alive, one screenshot |
| `shot GAME --route R --at S --ff 2` | boots a route fast-forwarded to a scene and screenshots it |
| `drive GAME --route R` | the whole scripted route runs alive to its end, no crash, and the log has no new kinds of errors (`--kinds-from`) |
| `guide GAME` | the Guide overlay opens and closes |
| `open GAME` | a Finder-style `open -n` launch survives (the open-file limit for Finder launches is 256) |
| `set` | the boot gate for several games at once |
| `speed GAME --a APP --b APP` | A/B speed pairs |
| `install GAME --app NEW --repo TREE` | refuses to install unless the tree contains the integration line, `codesign --verify --deep --strict` passes and the bundle id matches |

The drive gate reads on-screen text with macOS Vision OCR (`driving.py`, `recognize_text.js`) so a route can wait
for a screen instead of a fixed time. Evidence goes to `$METAL360_GATE_RUNS/<game>-<gate>-<time>/`
(`gate.txt`, `shots/`, `logs/`). Set `--out` or `METAL360_GATE_RUNS` to choose the destination directory.

## 4. Release gates

`harness/release-gates.sh TITLE --app APP` runs `harness/release_gates.py`: the gates `build`, `boot`, `gameplay`,
`replay`, `derivation`, `dlc` (select with `--gates`). Each prints `gate <name>: pass|fail|skip - detail` and appends
`<title> <gate> <status> <digest> <run id>` to `<results>/<date>/<title>/evidence.txt`. A skip is not a pass. Exit 0
means every requested gate passed, 1 a gate failed, 2 a setup error. Only digests enter the repository; recordings, captures and
logs stay local. The layers and the checklist are in [release.md](release.md).

## 5. Scene diff and benchmark

- `harness/scenediff.py diff|score|ready|bless`: golden-frame scoring per view (SSIM, mean absolute difference,
  green-speckle and see-through-sheet detectors); goldens are a pool, never committed.
- `harness/bench/xbench --replay R --plugin P --manifest M.json --cvar name=on [--repeats N]`: paired offline GPU
  trace A/B benchmark with a picture check. Traces come from outside the repo.

## Live sessions, replay gate, and off-screen mode

Developer queue clients live in `tools/dev/` (see [tools/dev/README.md](../tools/dev/README.md)) and integrate with `harness/gates/gate.py`:

- `runq live start|shot|save|load|stop NAME --app APP`: keep one app running muted and minimized and drive it
  interactively. It reports ready only after the first captured frame. `save` and `load` require an engine with
  savepoint support.
- `gate.py save GAME --app APP`: requires a non-empty `.rexsp` savepoint file and a surviving game.
- `gate.py replay BUILD_DIR --replay-tool PATH`: an engine-side replay runner must print `RESULT PASS` and exit 0.
- **Off-screen mode**: `REX_HEADLESS=true` draws into a detached Metal layer with no window, no Dock tile, and a dummy
  audio driver. Gate preflight requires an app whose binary carries the `headless_active` marker, and the startup log
  must contain `[headless] active WxH`. Real-window checks (`open`) pass `REX_HEADLESS=false` explicitly.
- `buildq -- CMD`, `laptop-check`: run builds through the shared build pool and headless engine tests on a second machine.

## Rules for any test run

- Mute, minimize, never full screen, never a real input device.
- Put game output, captures and recordings outside the repository.
