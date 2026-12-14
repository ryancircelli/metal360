# Standard gates (harness/gates)

One command per gate. Every gate prints ONE line, `PASS|FAIL <gate> <game> <facts> | <evidence path>`, writes the same
line to `<out>/gate.txt` and `gate.json`, and exits 0 / 1 (2 = setup error). Do not write your own boot.sh.

```
G="python3 harness/gates/gate.py"
$G boot  nfsmw                    # control channel up, frames drawn, alive 45 s, screenshot, crash patterns
$G shot  fh1 --ff 2               # route to a scene at 2x guest time, 3 screenshots, non-black check
$G drive nfsmw                    # whole route, verified gameplay movement, screenshots, new warning/error kinds
$G guide nfsmw                    # Guide opens + closes ([guide] opened/closed, XN_SYS_UI 1 then 0), overlay shots
$G play nfsmw --app Game.app --steps route.steps  # closed-loop controller steps and waits
$G play nfsmw --steps route.steps --reps 5 --job-timeout 3600  # five fresh boots, bounded queue job
$G open  fh1                      # `open -n` Finder-style launch of a scratch clone, max fds < 256
$G set                            # boot gate for bo2 nfsmw fh1 together (3 queue slots)
$G speed bo2 --a OLD.app --b NEW.app            # town4 pairs, class perf solo, abverdict (max 3 pairs)
$G speed nfsmw --a OLD.app --b NEW.app          # same through the drive route's frame csv (perf.tsv built from it)
$G install nfsmw --app NEW.app --repo <repo worktree> [--integration origin/main] [--dry-run]
```
GAME = `bo2 nfsmw fh1 nfshp bo1`. `--app` defaults to the installed app in ~/Games/Launchers (runq clones it; it is
never touched). Everything but `install`/`set`/`speed` is a runq job (class harness, `--class proof|ship` to change), so
it is muted, minimized, on its own UDP ports, SDL_HIDAPI off, and waits its turn. `--now` runs inline (debug only).

Evidence goes to `$METAL360_GATE_RUNS/<game>-<gate>-<time>/` (outside `/tmp`): `gate.txt`,
`shots/*.png` (look at them for the final proof; the gate only checks they are not black/flat), `logs/`, `kinds.txt`
(normalized warning/error kinds; pass an earlier one as `--kinds-from` to get "new-kinds N").

* Fast by default: `boot` is 45 s after the first frame; `shot` and `guide` run the route at `--ff 2` and drop to 1x
  before looking; the Guide gate writes its own pad script (Guide, RB, LB, Guide at the settle time, default 60-75 s).
  Use `--at S` for another scene time, `--route FILE` for another route (bare names resolve in `harness/gates/routes/`,
  then `$RUNQ_SPOOL/bin/routes/`).
* `play` runs a `.steps` file through the game control channel. It supports script-pad `press`/`hold`/`release`/
  `stick`/`trigger`, host `sleep`, `wait change|stable|log`, `tap ... until wait ...`, screenshots, and raw `exec`
  commands. A leading `players = 1..4` header creates that many virtual pads. Optional steps may time out without
  failing the run. `{OUT}` in a step file expands to that run's evidence directory. `--route` supplies environment
  settings only; its pad script is intentionally omitted. `--reps N` is play-only and performs N independent fresh
  boots under `OUT/boot01`, `OUT/boot02`, etc. `--job-timeout S` overrides the per-gate queue estimate (default
  estimate multiplied by `--reps`). The reusable parser/runner and complete step grammar are documented in
  `harness/steps.py`.
* `install` refuses when: the installed app is running (the owner may be playing), the build tree does not contain the
  integration line (`git merge-base --is-ancestor origin/main HEAD`), the new app fails `codesign --verify --deep --strict`,
  or its bundle id differs from the installed one. It then clones a restore copy into a new folder per attempt under
  `--restore-dir` (default inside the gate out dir; refused when it overlaps the app, the install folder or a support
  folder), swaps in place (no "(previous)" copy), and re-verifies codesign and identity. A support-folder change needs
  `--migrate-support` (the copy is staged and published together with the app, both rolled back together) or a
  reviewed `support-folder` loss (fresh profile: neither folder is touched, nothing is carried into it, and the old
  app's shipped shader list must be inside the new app's). Carries from the old app (patch files, BO2 mods, its shader
  list, each record kept once) go into a staged copy of the support folder that goes live with the app swap, so a
  failed carry leaves the old app installed. A process using either support folder refuses the install (the shells
  that started the install are not counted).
  `--dest DIR` installs somewhere else (use it for proofs; never test into ~/Games/Launchers).
* Per-game table (installed app name, drive route, scene time, profile folder) is `GAMES` in gate.py. drive routes are supplied for all five games.

Drive requires gameplay and scene movement in two captures; survival alone fails. `driving.json` records OCR, speeds, scene deltas, and failures. Racing games require the lower-right MPH/KM/H driving HUD and changed scene pixels in both frames; menu text, static/loading scenes, missing OCR, and unknown gameplay state fail closed. BO2 needs its in-match marker; BO1 needs its Kino zone-load marker and lower-right ammo HUD. OCR uses built-in macOS Vision. Run `python3 -I harness/gates/test_driving.py` for the regression suite.

NFSMW entry stops on `CAREER_SAFEHOUSE.LZC`, then accepts Resume Free Roam, selects Yes with Left, and accepts. Throttle follows `INGAMEB.LZC`. These are load markers; final driving proof is still mandatory. Hot Pursuit instead supports its unitless HUD with a timer advancing and Miles remaining decreasing in the top-right, together with changed road pixels.

Speed readings are recorded when OCR can read them. NFSMW uses segmented digits that Vision can miss, so proof uses the driving HUD together with world-frame differences, rather than accepting process survival. NFSMW captures every two seconds for 60 seconds after its in-game load marker to retain initial movement before a straight-line route reaches a wall.

Forza recognizes the large three-digit speed in its lower-right HUD (at least 5); two moving-world captures must have that HUD. NFSMW permits a missed OCR frame between two positively recognized driving-HUD frames. `driving.json` records the exact endpoint files and deltas. The BO2 in-match marker excludes the script wait echo. All launchers receive private support/log paths under both their declared prefix and `METAL360_*`, including older BO1 apps with no prefix metadata.

For metal360 builds, always pass `--app /path/to/built.app`; the queue client is now
`tools/dev/runq` and honors `RUNQ_SPOOL`. Evidence root: `METAL360_GATE_RUNS`.
`--ready-timeout` is forwarded into queued jobs. Open gates run at most 25 seconds
after startup with a 50-second independent process guard and a 55-second queue timeout.
The guard kills detached Launch Services children on deadline or caller exit, matching
only executable paths inside the unique scratch bundle. Cleanup must succeed to PASS. `save GAME --app APP` requires a
nonempty `.rexsp` file and a live process (unsupported SDKs FAIL explicitly).
`replay BUILD_DIR --replay-tool /path/to/engine/replay-gate [--only TRACE]` accepts a
flat engine build directory without a fork `sdk/` prefix; its engine-owned runner
uses the external trace store. `RESULT PASS` plus zero exit are both required.
See [development clients](../../tools/dev/README.md) for the migration and limitations.

Off-screen default: `REX_HEADLESS=true`. A `headless_active` marker in the payload or
engine dylib is required before queueing; `[headless] active WxH` is required at runtime.
Old app builds fail preflight instead of risking a visible window. `open` explicitly
opts out with `REX_HEADLESS=false` but still requires a capable engine and remains
minimized/muted under its 50-second guard. Metadata must match GAME for every gate.

For headless direct launches, only the queue clone's Info.plist gets `LSUIElement=true`
(to suppress its transient Dock tile); source bundles and signatures stay untouched.
The runner verifies queue-clone ownership and records `clone-policy.json` before exec.

The Guide route retries opening while the title starts polling input, waits for
the actual `[guide] opened` event, then navigates and closes with the displayed
Y control. Use the default settle time for visual proof; an early `--at` can
exercise state changes while intro frames are still black or fading.
