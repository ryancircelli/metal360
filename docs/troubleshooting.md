<!-- SPDX-License-Identifier: 0BSD -->
# Troubleshooting

Real failures from bringing up Black Ops II, Black Ops, NFS Most Wanted, Forza Horizon, Gears of War, Assassin's Creed,
Mass Effect 2, Fallout 3 and Halo 3, with the cause that was found. Always read the first fatal line of the game log
(`<out>/game.log`, or `~/Library/Logs/<support_name>/`) before guessing.

## Exit codes of `metal360`

| Code | Name | Typical cause |
|---|---|---|
| 0 | OK | |
| 1 | INTERNAL | a command that is not implemented yet (`packages fetch`, `clean`), or a malformed `packages/index.toml` |
| 2 | USAGE | bad flags |
| 3 | PREREQUISITES | `doctor` found a missing tool (Xcode, CMake, Ninja, disk space); the message includes the fix |
| 4 | INPUT_REFUSED | no package for this title (use `--generic`), executable hash not in `accepted_executables`, package manifest invalid, package API or `game_api` mismatch |
| 5 | DEPENDENCY | the pinned engine could not be fetched or verified (`deps status`, `deps fetch --reverify`) |
| 6 | CODEGEN | the recompiler failed |
| 7 | BUILD | the C++ compile or link failed; see `<work>/logs/build.log` |
| 8 | INSTALL | writing the app failed (disk space, external data path) |
| 9 | ANALYSIS | a required derivation (`setjmp`) could not be derived |
| 130 | INTERRUPTED | Ctrl-C |

## Before the game starts

**"has no game package; build it without one with `--generic`" (exit 4).** The title id is not in `packages/index.toml`.
Add a package ([adding-a-game.md](adding-a-game.md)) or pass `--generic`.

**Exit 4 on an executable hash.** The `default.xex` on your disc has a different SHA-256 than any in `accepted_executables`.
It is a different release or region. `metal360 identify` prints the hash; add it only after checking the build.

**"building the rexglue code generator" runs for minutes.** That is the first build for a pinned engine commit; it is cached.
An engine pinned with `--sdk-dir` is rebuilt per directory and is stamped `unpinned`; release gates refuse it.

**`doctor` warns "code generator not built".** Normal before the first build.

**Build exits 9 (ANALYSIS).** The `setjmp` derivation failed. That is a core analysis bug, not something to patch in the package.

**Out of disk.** Clone mode needs the game data on the same APFS volume as the app, or it falls back to plain copies and
checks free space. Use external data mode if the volume is short.

## First boot

**`Call to invalid or unregistered function at guest address 0x…` (or a fatal call to an unregistered function at start).**
Code the recompiler never found. Causes seen:

- *Gaps were derived after codegen* (Fallout 3: fatal call to an unregistered address on first boot). Gaps must be fed
  back and the code regenerated. The pipeline's gaps loop does this; if you run steps by hand, run codegen twice.
- *A VMX128-only method read as data* (Assassin's Creed: a 24-byte vtable method whose only instruction was a VMX128 word
  that the disassembler could not decode, so the preceding function's body swallowed it). The fix went into the gap finder
  (treat primary opcodes 4/5/6 as code; follow vtable-like pointer runs) and can affect every game's gap list:
  regenerate gaps for older games and diff before shipping.
- To see the target address when the process aborts, the invalid-function trap also writes it to stderr.

**`no mount covers 'NAME.XEX.DLL'` then an invalid function and SIGABRT** (NFS Hot Pursuit 2010, NFS 2012). The title loads
a module the virtual filesystem cannot find. The module can be named in the package's `modules`; the mount failure itself is
an open engine issue.

**Alive for the whole gate but no frames; a `cache0:` mount missing** (Halo 3). The title expects a device the engine does
not mount yet. Engine work, not a package setting.

**Crash after the first launches with `PosixThread::set_name`: "pointer being freed was not allocated"** (Assassin's Creed,
about 4 of 12 early launches, intermittent). An open thread-naming bug in the engine; rerun and record the rate.

**`SDL_InitSubSystem(SDL_INIT_AUDIO) failed` and then crashes in several games** (Gears, AC1, MW2012). No audio device
made XAudio registration fail. The engine now falls back to a null audio driver; if you see this on an old app, rebuild.

**Link error: duplicate `headless` cvar** (Mass Effect 2 off-screen rebuild). Two definitions of one cvar after merging
two engine branches. Keep one shared definition.

**Black Ops died about 65% of boots in script-parser state (historical).** Older round-robin thread CPU numbering put the main thread on a CPU BO1 pins a script thread to. The current kernel assigns an unmasked thread its creator's CPU, so `packages/bo1` no longer needs `guest_fake_cpu_start`.

## Running but wrong

**The picture freezes while the frame counter advances** (Fallout 3 after the birth cutscene). The game pauses its world
while the system-UI flag is up. A headless text-input answer returned the default name byte-swapped, the game rejected it
and asked again every ~270 ms, so the flag toggled about 900 times. Fix: copy the guest text unswapped; an empty default
becomes the profile name. Check the log for repeated `XNotifyGetNext: game read XN_SYS_UI` lines to recognise this class.

**Solid black faces in one scene** (Fallout 3). Looks like NaN or Inf spreading through a blur pass rather than a missing
texture. Unresolved when last checked.

**Metal "geometry emulation requested without a pixel shader; using depth-only PS fallback"** is a log notice, not a crash.

**Harmless noise** seen in healthy runs: relative-path opens that fail then retry under `D:\`, a probe for a file that is
not on the disc, `IoDismountVolumeByFileHandle` stub, the title relaunching itself once (set `allow_relaunch = true` in the route).

## Test-tool problems

**Gate says PASS but the screenshot is black.** The exit code only proves the process lived and frames were submitted. Always
view a downscaled capture (for example `sips -Z 800 shot.png`).

**Gate preflight refuses the app: missing `headless_active`.** Rebuild with a headless-capable SDK pin; setting `REX_HEADLESS=true` on an older binary does nothing.

**`open` gate fails with too many open files.** Finder launches have a 256-descriptor limit; shell launches do not. A game
that opens many archives at start needs the limit respected, not raised in the test.

**Audio dump is silent** (mute on). Muting zeros the dump; use a dummy SDL audio driver plus the dump variable for audio checks,
and remember some SDL builds have no dummy driver.

**Boot gate exit 3 with "ended early".** The process ended more than 5 s before `duration_s`: read `game.log`, `stdout.txt`
and any crash report copied to the output folder.

**Port conflicts between parallel runs.** Each gate picks a free UDP port offset (50000, 51000 .. 63000); pass `--port-offset`
to pin one.
