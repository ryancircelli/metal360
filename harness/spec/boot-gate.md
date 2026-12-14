<!-- SPDX-License-Identifier: 0BSD -->
# Boot gate: behaviour specification

This is the complete behaviour contract for `harness/boot_gate.py`. It specifies the tool purely by observable behaviour
so any clean-room implementation can satisfy it without consulting legacy shell scripts.

## Purpose

Launch one built game (a `.app` bundle or a bare executable) for a fixed time, with scripted input, muted and
minimized, and decide pass or fail from the process outcome, the game log and the perf log. Write the results to a
directory.

## Command line

```
boot_gate.py (--app PATH.app | --exe PATH) --route FILE.route [--out DIR] [--data DIR]
             [--pads sdk|game] [--port-offset N] [--baseline perf.tsv] [--strict] [--keep-running]
```

- `--app` is a bundle; the executable is `Contents/MacOS/<CFBundleExecutable>` read from `Contents/Info.plist`.
  `--exe` is a bare executable; `--data DIR` then adds `--game_data_root=DIR/game --update_data_root=DIR/update`.
  Exactly one of `--app`/`--exe` is required.
- `--route` is a path, or a bare name resolved to `harness/routes/<name>.route`.
- `--out` defaults to `<tmp>/metal360-boot-gate/<route name>-<YYYYmmdd-HHMMSS>/`.
- `--port-offset N` sets the network port offset; otherwise pick the lowest offset in 50000, 51000 .. 63000 whose UDP
  ports offset+1000 and offset+1001 are free (check by binding). None free: exit 2.
- `--baseline` is a perf log from an earlier run, passed to `perf_summary.py --baseline`.
- `--strict` turns the "known defect" patterns (below) from a printed count into a failure.
- `--keep-running` leaves the game running at the end instead of stopping it.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | pass |
| 1 | regression: a log check failed, the perf summary says worse than baseline, or a required pattern is missing |
| 2 | setup error: bad arguments, missing route/app/exe, no free port offset, route file unreadable |
| 3 | the game crashed, ended early, or never produced frames or a perf log |
| 77 | skipped: the host is not macOS, or the game executable is a fake marked `# harness-fake: skip` (never used by gates, only by tests) |

Precedence when several apply: 2 (before launch), then 3, then 1, then 0.

## Route file

Text, `key = value` per line, `#` starts a comment, blank lines ignored.

| Key | Meaning |
|---|---|
| `duration_s` | seconds to let the game run (default 60) |
| `allow_relaunch` | `true` permits the game to restart itself during the run |
| `PLACEHOLDER` | `true`: print a note that the input script is empty |
| `REX_<NAME>` | exported to the game as environment `REX_<NAME>` |
| `<NAME>` (uppercase, no prefix, not one of the keys above) | exported as `REX_<NAME>` |
| `HID_VIRTUAL_PAD_SCRIPT` lines | the route file itself is the pad script (see Pads) |

Lines whose key starts with `PAD` or `BUTTONS` are input script lines and are not exported as environment.

## Environment the gate always sets

- `REX_LOG_LEVEL=info`, `REX_AUDIO_MUTE=true`, `REX_WINDOW_START_MINIMIZED=true`
- `REX_PERF_LOG=<out>/perf.tsv` (perf log format version 1, see `docs/perf-log-format.md`)
- `REX_EXIT_ON_ERROR=true` (an in-game error ends the process with a non-zero status instead of restarting it)
- `REX_NET_SYSTEM_PORT_OFFSET=<offset>`
- `SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0`, `SDL_WINDOW_ACTIVATE_WHEN_RAISED=0`, `SDL_HINT_MAC_BACKGROUND_APP=1`
- `METAL360_SUPPORT_DIR=<out>/support`, `METAL360_LOG_DIR=<out>/logs` (created before launch)
- With `--exe`: the arguments `--user_data_root=<out>/support --log_file=<out>/logs/game.log`.

## Pads

`--pads sdk` (default): when the route has input script lines, set `REX_HID_VIRTUAL_PAD_SCRIPT=<absolute route path>`.
`--pads game`: the game's own test pads are used instead: input script lines are exported as environment, and
`REX_HID_VIRTUAL_PAD_SCRIPT` is not set. Input script lines are `BUTTONS`, `BUTTONS_P2` .. `BUTTONS_P4` (exported
as `REX_BUTTONS...` only in game mode). In sdk mode they must NOT be exported.

## Run

1. Stop leftovers: any process whose command line is exactly this executable (path equality, never by name) gets
   SIGTERM, a 2 s wait, then SIGKILL.
2. Remove `captures/` next to the executable. Record the launch wall time to `<out>/launch_time.txt` (seconds, 3 decimals).
3. Start the process with stdout and stderr to `<out>/stdout.txt`, in its own process group.
4. Each second for `duration_s` seconds: if the process has exited, and the elapsed time is more than 5 s before the end,
   the run is "ended early" (crash, exit 3); otherwise stop waiting.
5. Unless `--keep-running`: SIGTERM, wait up to 10 s, SIGKILL.
6. A process that ended by itself with a non-zero status, or by signal, is a crash (exit 3). SIGTERM sent by the gate at
   the end of the run does not count.
7. Crash reports in `~/Library/Logs/DiagnosticReports` whose name contains the executable name and whose mtime is newer
   than the launch are copied to `<out>` and make the run a crash (exit 3).
8. Copy `<out>/logs/*.log` newest to `<out>/game.log`. Copy any `captures/` directories (next to the executable, or in
   `<out>/logs/`) into `<out>/captures/`; print the PNG count.

Optional early end: if env `END_ON_LOG` is set, the run ends as a pass (after `END_GRACE_S`, default 2 s) once the log has
`END_ON_LOG_COUNT` (default 1) lines containing that text.

## Log checks (on `game.log`, each failure prints `FAIL: ...` and makes exit 1)

- A `[relaunch] restarting` line, unless the route allows relaunch.
- Lines matching any of: `unregistered function`, `MISMATCH`, `lost wake` (ignore lines containing `mismatches 0`).
- More than 0 `signal delivery failed` lines that appear before the first `Window closing` or `Title terminated` line
  (those after it are shutdown noise).
- More than 1 `does not support disabling primitive restart` line.
- Known defects (printed as a count, fail only with `--strict`): lines containing `not in the library`.

## Results

- If `perf.tsv` exists: run `perf_summary.py` (same directory as this script; run with `python3 -I`) on it with
  `--json <out>/summary.json` (and `--baseline` if given); print its output and also write it to `<out>/summary.txt`.
  perf_summary exit 1 → exit 1, exit 2 → exit 3.
- Else: print that no perf log was produced and exit 3 (unless already a worse code).
- Last line printed: `result: exit <code>  (<out>)`.
- `<out>` always contains `game.log`, `perf.tsv` (when produced), `summary.txt`, `summary.json`, `stdout.txt`, `launch_time.txt`.

## Self-test

`tests/harness/` runs the tool against fake game scripts (shell scripts that write a perf log from a fixture, then exit
or loop): pass, SEGV crash, non-zero exit, relaunch line, signal-delivery lines before and after shutdown, two
primitive-restart lines, pads mode environment, missing route, no free port.
