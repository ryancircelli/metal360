# Development tool provenance

All new client/adapter code in this directory and harness/app_context.py is original
work for metal360, licensed 0BSD. No GPL game glue, installer, codegen fixup, game file,
trace, key or firmware was copied.

The three reusable Python tools below were written by Ryan Circelli for the shared
Mac test infrastructure. They were first developed separately from the original
Alvaro Pena game code and are published here by their owner under 0BSD:

- runq_live.py and live_session.py: live-iteration tool, fork commit 6966b8aa
  (Ryan Circelli). Migration snapshot from the installed spool, 2026-11-26,
  includes the owner's later private-root isolation fixes. Daemon-source import
  replaced with a client-only API; route search and bundle metadata adapted.
- abverdict.py: owner's standalone statistical comparison tool from the installed
  spool, 2026-11-26; unchanged apart from the 0BSD licence marker. Consumes numeric
  performance files, contains no game code or assets.

The pre-existing `harness/gates` code was relicensed under `0BSD`.
Machine-specific queue daemons and host policies are not copied into this repository.
`laptop-check` is an original source/build-directory adapter; `replay` is an adapter
to an explicitly supplied engine-owned replay tool.

Script-driver environment wiring follows the BSD engine's public settings (`hid.drivers`,
`hid.script.file`, `hid.script.guest_time`). First-frame readiness logic and regression
fixtures are original work based on observed control replies.
