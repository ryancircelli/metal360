# Queue source package

`runq` is the complete scheduler and build-token client copied from the installed
queue on 2026-12-07, including both `runq` and `buildq` commands. The installed
`buildq` is a symlink to `runq`; it has no separate implementation. `runq_live.py`
is the scheduler-side live-session adapter. `live_session.py` points to the Metal360
client at `tools/dev/live_session.py`, so the Metal360 private-profile, route-pad,
headless, and job-local config behavior has one implementation.

`test_runq_sim.py` imports this source and runs a fake clock/process table. It does
not start games or send real signals. It covers queue admission, lane pauses, power
mode policies, and install markers.

`boot_test.sh` is carried for legacy scheduler jobs and resolves app executables from
`CFBundleExecutable` in `Info.plist`. Metal360 route gates use `tools/dev/runq` to submit
`harness/gates/gate.py --inner speedrun`, which writes the neutral frame-CSV format; no
Metal360 gate invokes `boot_test.sh`. The scheduler's `bench` class remains for legacy jobs;
no Metal360 gate submits `--class bench`. Metal360 speed comparisons use class `perf`.

Measured-run validity excludes only CPU attributed to an `XProtectService` process
that began during the first 120 seconds of that job. The result records the excluded
CPU in `outside.startup_excluded`. Prewarming is avoided because it would warm the
app's own launch/cache state before the measurement.
From this source checkout, preview a sync with `python3 tools/dev/sync_runq.py`.
The manager applies it only after confirming no solo or live game job is running:
`python3 tools/dev/sync_runq.py --apply`. The script backs up replaced installed
files, refuses installed edits outside the last accepted sync or the pinned
pre-cutover hashes, and never restarts the daemon.

## External solo hold marker
Create `$RUNQ_SPOOL/hold-solo` with a free-text reason to hold queued solo/perf jobs.
Add `until HH:MM` on its own line for a local-time expiry; a time earlier than creation means tomorrow.
Ordinary jobs continue, while the marker is active; `runq status` prints its reason and Low Power is not selected for held jobs.
A marker without `until` expires after four hours; the daemon logs when it ignores a stale marker.
