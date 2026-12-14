# Develop with metal360

Use these clients from a Metal360 checkout. They need Python 3.11+, no Python dependencies,
and an existing local job queue. The scheduler, power policy, remote pull daemon, and their configuration
stay under the machine's queue spool / bin directories. No daemon restart is needed.

```sh
export PATH="$PWD/tools/dev:$PATH"
# An already configured engine or metal360 work/build directory:
buildq -- cmake --build /path/to/work/build
# Or the complete CLI, with all stages inside the pool on older CLI versions:
buildq -t 2 -- python3 -m metal360 build /path/to/game --work /path/to/work --out /path/to/Game.app
python3 harness/gates/gate.py boot nfsmw --app /path/to/Game.app
runq submit --app /path/to/Game.app --route harness/gates/routes/nfsmw-drive.route --class perf
runq wait JOB_ID
runq live start experiment --app /path/to/Game.app --support-from /path/to/profile --no-wait
runq live shot experiment /path/to/frame.png
runq live stop experiment
```

Do not wrap newer CLI versions that already dispatch individual stages through buildq:
that creates nested token acquisition. Check your pipeline version first. All compiles
must use the shared pool. `--work` is the CLI's working directory; its `codegen/`,
`analysis/` and `build/` replace fork paths such as `app/generated` and `build/<game>`.
Patch libraries use the exact engine headers from the app's SDK pin.

`RUNQ_SPOOL` selects the machine spool directory.
`METAL360_RUNQ` and `METAL360_BUILDQ` select installed backend executables.
`METAL360_GATE_RUNS` selects the gate evidence directory. Keep the machine's existing
spool so running jobs, locks and pool tokens remain shared. These clients do not copy
or restart its daemon. Do not point a backend variable at the client itself.

Bundle metadata selects the launcher, game and private save/log environment. App names
and `io.metal360.*` identifiers are not parsed. `--app` always takes the actual built
bundle; no install is needed. An explicit `--support-from` seeds a live session; standard
gates clone the configured game profile. Captures never require the owner's screen. Both legacy and canonical v0.11 settings
force minimized, windowed and muted startup, with private runtime and log roots.
Open-launch checks have a 50-second independent guard, a 55-second queue deadline,
and require verified cleanup. The guard survives its caller's process group and kills
only processes executing from the unique scratch app bundle.

The client translates metal360 `--route` jobs to the neutral gate runner with frame CSV
performance output (`run/perf.tsv`, `summary.json`). It marks them measured so the pool
caps builds correctly and supplies `--timing` for solo speed runs. Legacy app route jobs
still use the installed runner. Legacy BO2 `--scene` descriptions remain machine-side;
use metal360 routes and the shot gate for the new apps.

`runq live` now uses a standalone client and runner in this checkout. It never imports
the scheduler's Python source. Named routes search metal360's gate routes, then the
configured spool. All game runs remain queue jobs, muted, minimized and without HIDAPI.
`save` and `load` expose the engine's response; the v0.11 API 2 pin currently does not
implement savepoints. This is an engine capability failure, never a green tooling gate.

The complete gate interface is in [the gate README](../../harness/gates/README.md).
`save GAME --app APP` requires an actual nonempty savepoint file and a surviving game.
`replay BUILD_DIR --replay-tool /path/to/engine/replay-gate` uses the engine's independent
trace store and runner; the runner must print `RESULT PASS` and exit zero. No game trace,
image, key or golden is committed here. Replay runners must schedule GPU work through runq.

For headless engine checks without a fork checkout:

```sh
laptop-check --host user@laptop --source /path/to/engine --build /path/to/configured-build
# Mac-side equivalent uses the shared pool automatically and excludes window/crash tests:
laptop-check --source /path/to/engine --build /path/to/configured-build
```

Paths belong to the selected host. The source must match `CMakeCache.txt`.
BO2 uses the in-repo `0BSD` `packages/bo2-plain` package with zero GPL-3.0 dependency. Game codegen
checks for Metal360 belong to the package pipeline; traces and goldens must be supplied
separately. Missing tests fail rather than reporting a vacuous PASS.

Machine-side queue daemons and power policies stay installed outside the repository; never
restart the scheduler during a measured run.

On the shared Mac the open-launch guard also calls the installed `bin/winguard` once
per second with the scratch app's actual executable PIDs. A visible normal window
fails the gate and triggers cleanup. `METAL360_WINGUARD` can select that machine helper;
a missing helper leaves the hard lifetime limit in place. Full executable ownership
uses macOS `proc_pidpath` or Linux `/proc/PID/exe`, since `ps comm` truncates Mac paths.

Off-screen testing now defaults to `REX_HEADLESS=true` (the same contract on both
engine lines). Gate/runq/live preflight refuses an app without `headless_active` in
its game executable or engine dylibs. Rebuild old apps with the off-screen engine;
setting an unknown environment variable on an old app is insufficient. After the
control channel answers, ordinary gates and live sessions also require the startup
log line `[headless] active WxH`. The real-window `open` gate explicitly sends
`REX_HEADLESS=false`, keeps minimized/windowed/muted settings, and retains the short
independent guard. It too requires a capable build before queueing. Game metadata
must match the requested gate game; a renamed bundle or custom bundle ID is fine.

Current validation has stopped game submissions while the off-screen engine/apps
are being prepared. This checkout does not claim that old metal360 apps meet that
contract or that unexecuted Guide/save/replay/speed checks have passed.

Headless jobs also set `LSUIElement=true` on the queue-owned app clone before direct
execution. This prevents the brief Dock tile that precedes the engine's activation
policy. The harness and live runner refuse to alter an app outside `RUNQ_OUT/app` or
without `RUNQ_JOB`; they never edit or re-sign the source bundle. `clone-policy.json`
records the applied policy in each job folder. Renderer shader overrides are passed
through the environment so a late-loaded v0.11 renderer cannot reject startup on an
unknown command-line option; support for individual live commands depends on the SDK.

Route adapters set both the legacy virtual-pad variables and v0.11 settings
`REX_HID_DRIVERS=script,sdl3`, `REX_HID_SCRIPT_FILE` and, for fast-forward,
`REX_HID_SCRIPT_GUEST_TIME=true`. A live session reports ready only after
the first guest-output capture succeeds, so an immediate shot has rendered output.
