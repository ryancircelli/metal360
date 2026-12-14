#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""gate: one command per gate and per game. Prints ONE line: PASS|FAIL <gate> <game> <facts> | <evidence path>.

  gate.py boot    GAME [--app APP] [--secs 45]            boots, control channel answers, frames drawn, alive, screenshot
  gate.py shot    GAME [--route R] [--at S] [--ff 2]      boots through a route (fast-forwarded) to a scene, screenshots it
  gate.py drive   GAME [--route R]                        full scripted route, alive to its end, no crash, new log kinds
  gate.py guide   GAME                                    Guide opens and closes (log + XN_SYS_UI), screenshots with overlay
  gate.py play    GAME --steps FILE [--app APP]           closed-loop steps (picture/log waits, pad input, captures)
  gate.py all     GAME [--route R]                        boot + guide in one launch, drive in a second, ONE queue job; the same
                                                          gate.txt/gate.json per gate (OUT/boot, OUT/guide, OUT/drive)
  gate.py open    GAME [--secs 90]                        `open -n` Finder-style launch of a scratch clone, fd count < 256, windowed quit exits with no crash report
  gate.py set     [GAME ...]                              boot gate for bo2 nfsmw fh1 at once (3 queue slots)
  gate.py speed   GAME --a APP --b APP [--pairs 3]        A/B speed pair(s) through runq perf class + abverdict
  gate.py seed    bo2 [--app APP]                         first launch on a profile clone: 0 translations, <=1 frame >50 ms in the match
  gate.py install GAME --app NEW --repo WORKTREE          base rule, codesign, restore copy, refuses while the owner plays
  gate.py clone-prepare --app SRC.app --dest CLONE.app    reuse or refresh one persistent APFS clone by build fingerprint
  gate.py dylib-swap --app CLONE.app --sdk-build DIR      swap freshly built librex*.dylib into a clone and ad-hoc re-sign
  gate.py savepoints list|register|get ...                manage golden (forced=0) .rexsp savepoints per build fingerprint

GAME = bo2 | nfsmw | fh1 | nfshp | bo1 | nfsmw2012 | halo3 | gears | ac1 (the last four boot only).  APP defaults to the installed app in ~/Games/Launchers (it is cloned by runq, never
changed). Every gate but install/set/speed is queued as a runq job (class harness; --class to change, --now runs it
inline, for debugging only), so it is muted, minimized, on its own UDP ports and never opens a real pad. Output goes to
--out (default ~/Games/Xbox360/bo2-build/runs/gates/<game>-<gate>-<time>/). Exit 0 = PASS, 1 = FAIL, 2 = setup error.
Docs: harness/gates/README.md, WORKFLOW.md "Standard gates".
"""
import argparse
import contextlib, datetime, glob, hashlib, json, math, os, pathlib, plistlib, re, shutil, signal, subprocess, sys, time, tomllib, uuid
import importlib.util
_driving_spec = importlib.util.spec_from_file_location("gate_driving", os.path.join(os.path.dirname(os.path.abspath(__file__)), "driving.py"))
_driving = importlib.util.module_from_spec(_driving_spec)
_driving_spec.loader.exec_module(_driving)
_fd_spec = importlib.util.spec_from_file_location("gate_forza_drive", os.path.join(os.path.dirname(os.path.abspath(__file__)), "forza_drive.py"))
_forza = importlib.util.module_from_spec(_fd_spec)
_fd_spec.loader.exec_module(_forza)
verify_driving = _driving.verify
_ig_spec = importlib.util.spec_from_file_location("gate_install_guard", os.path.join(os.path.dirname(os.path.abspath(__file__)), "install_guard.py"))
install_guard = importlib.util.module_from_spec(_ig_spec)
_ig_spec.loader.exec_module(install_guard)
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), '..')))
from app_context import private_env, check_app, prepare_headless_clone, canonical_env
import perf_summary
import steps
sys.path.insert(0, os.path.abspath(os.path.dirname(__file__)))
from fallout3_drive import drive_nursery
import fast_test
from process_guard import LaunchGuard, app_processes, executable_path, terminate_app

HOME = os.path.expanduser('~')
HERE = os.path.dirname(os.path.abspath(__file__))
PACKAGES_DIR = os.path.abspath(os.path.join(HERE, '..', '..', 'packages'))
LAUNCHERS = os.path.join(HOME, 'Games', 'Launchers')
SPOOL = os.path.abspath(os.path.expanduser(os.environ.get('RUNQ_SPOOL', '~/Games/Xbox360/bo2-build/runq')))
RUNQ = os.path.abspath(os.path.join(HERE, '..', '..', 'tools', 'dev', 'runq'))
RUNQ_ROUTES = os.path.join(SPOOL, 'bin', 'routes')
RUNS = os.path.expanduser(os.environ.get('METAL360_GATE_RUNS', os.path.join(os.path.dirname(SPOOL), 'runs', 'gates')))
SAVEPOINTS_DIR = os.path.expanduser(os.environ.get('METAL360_SAVEPOINTS_DIR', os.path.join(os.path.dirname(SPOOL), 'savepoints')))

# Fallback metadata for games whose manifests don't yet declare [test] overrides; packages/*/metal360-package.toml
# is loaded dynamically on top so adding a new game never requires editing gate.py.
# app = installed app name; drive/guide routes are in harness/gates/routes (or the runq routes dir for bo2/bo1);
# scene_s = guest seconds the drive route needs to reach a scene worth a screenshot; settle_s = guest seconds
# at the front end before the Guide gate presses the Guide button (no route needed: the Guide is app-level).
_LEGACY_GAMES = {
    'bo2':   dict(app='BO2 Plain.app',                    drive='town4', scene_s=140, settle_s=60, seed=None,
                  guide_after='[ui] menu changes installed',
                  alt_apps=['Call of Duty Black Ops II.app', 'BO2 Zombies.app']),
    'nfsmw': dict(app='Need for Speed Most Wanted.app',   drive='nfsmw-drive', scene_s=200, settle_s=75, seed='nfsmw-360'),
    'fh1':   dict(app='Forza Horizon.app',                drive='fh1-drive', scene_s=150, settle_s=75, seed='fh1-360',
                  menu_seed='~/Games/Xbox360/bo2-build/seeds/fh1'),   # carsel: profile parked at the G-Shock Super Sprint sign
    'nfshp': dict(app='Need for Speed Hot Pursuit.app',   drive='nfshp-drive', scene_s=480, settle_s=75, seed='nfshp-360'),
    'bo1':   dict(app='Black Ops.app',                    drive='bo1-drive', scene_s=700, settle_s=60, seed='bo1'),
    # Boot-only labels (no drive route yet).
    'nfsmw2012': dict(app='Need for Speed Most Wanted 2012.app', drive=None, scene_s=120, settle_s=75, seed='nfsmw2012-360'),
    'halo3': dict(app='Halo 3.app',                       drive=None, scene_s=120, settle_s=75, seed='halo3-360'),
    'gears': dict(app='Gears of War.app',                 drive='gears-drive', scene_s=180, settle_s=75, seed='gears-360'),
    'ac1':   dict(app="Assassin's Creed.app",             drive='ac1-drive', scene_s=240, settle_s=75, seed='ac1-360'),
    'fallout3': dict(app='Fallout 3.app',                 drive='fallout3-drive', scene_s=120, settle_s=75, seed='fallout3-360'),
    'me2':   dict(app='Mass Effect 2.app',                drive='me2-drive', scene_s=530, settle_s=75, seed='me2-360'),
}


def load_games(packages_dir=None, fallback=None):
    """Resolve gate metadata from packages/*/metal360-package.toml with fallback to _LEGACY_GAMES.

    Manifest [app].bundle_name sets the primary .app name, [app.identities.*].bundle_name populates named
    identity apps (e.g. --identity owner), and optional [test] keys override drive/scene_s/settle_s/seed/
    menu_seed/guide_after/legacy_apps."""
    games = {k: {**v, 'alt_apps': list(v.get('alt_apps', [])), 'identities': dict(v.get('identities', {}))}
             for k, v in (fallback if fallback is not None else _LEGACY_GAMES).items()}
    root = pathlib.Path(packages_dir) if packages_dir is not None else pathlib.Path(PACKAGES_DIR)
    if not root.is_dir():
        return games
    for manifest_path in sorted(root.glob('*/metal360-package.toml')):
        try:
            data = tomllib.loads(manifest_path.read_text(encoding='utf-8'))
        except (OSError, tomllib.TOMLDecodeError):
            continue
        pkg = data.get('package') or {}
        gid = pkg.get('id')
        if not isinstance(gid, str) or not gid:
            continue
        app_cfg = data.get('app') or {}
        test_cfg = data.get('test') or {}
        is_new = gid not in games
        default_bundle = app_cfg.get('bundle_name') or pkg.get('name') or gid
        entry = games.get(gid) or dict(
            app=f'{default_bundle}.app',
            drive=None,
            scene_s=120,
            settle_s=75,
            seed=app_cfg.get('support_name') or None,
            alt_apps=[],
            identities={},
        )
        if app_cfg.get('bundle_name'):
            primary = f"{app_cfg['bundle_name']}.app"
            old_primary = entry.get('app')
            entry['app'] = primary
            if old_primary and old_primary != primary and old_primary not in entry['alt_apps']:
                entry['alt_apps'].append(old_primary)
        identities = app_cfg.get('identities') or {}
        if isinstance(identities, dict):
            for id_name, id_cfg in identities.items():
                if isinstance(id_cfg, dict) and id_cfg.get('bundle_name'):
                    id_app = f"{id_cfg['bundle_name']}.app"
                    entry['identities'][id_name] = id_app
                    if id_app != entry['app'] and id_app not in entry['alt_apps']:
                        entry['alt_apps'].append(id_app)
        for key in ('drive', 'scene_s', 'settle_s', 'seed', 'menu_seed', 'guide_after'):
            if key in test_cfg:
                entry[key] = test_cfg[key]
        for legacy_app in test_cfg.get('legacy_apps') or ():
            if legacy_app != entry['app'] and legacy_app not in entry['alt_apps']:
                entry['alt_apps'].append(legacy_app)
        if is_new and 'seed' not in test_cfg and app_cfg.get('support_name'):
            entry['seed'] = app_cfg['support_name']
        games[gid] = entry
    return games


GAMES = load_games()
SET_GAMES = ['bo2', 'nfsmw', 'fh1']
ERR_KIND = re.compile(r'\] \[(warning|error|critical)\]')
CRASH = re.compile(r'(Guest access violation|unregistered function|MISMATCH|lost wake|Assertion failed|fatal error|Segmentation|EXC_BAD)')
# The engine's start-up line naming every manifest/config/args.txt/env value that reached no setting (it was dropped).
SETTINGS_DROPPED = re.compile(r'settings matched no registered setting: (.*)')


def settings_dropped(text):
    """The dropped settings the engine listed at start-up, or '' when every value reached a setting."""
    m = SETTINGS_DROPPED.search(text)
    return m.group(1).strip() if m else ''



# ----------------------------------------------------------------------------------------------- helpers
TESTED_BUILD = None
TESTED_APP = None   # the app this process tests (set in main); its fingerprint goes into gate.json so install can match gates to the build
TESTED_CPU_TIER = 'normal'


def _build_of(game):
    if TESTED_BUILD:
        return TESTED_BUILD
    app = TESTED_APP or (installed_app(game) if game in GAMES else None)
    try:
        return install_guard.fingerprint(app) if app and os.path.isdir(app) else None
    except OSError:
        return None


def out_line(verdict, gate, game, facts, evidence, out=None, cpu_tier=None):
    line = f'{verdict} {gate} {game} {facts} | {evidence}'
    if out:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, 'gate.txt'), 'w') as f:
            f.write(line + '\n')
        with open(os.path.join(out, 'gate.json'), 'w') as f:
            json.dump(dict(verdict=verdict, gate=gate, game=game, facts=facts, evidence=evidence,
                           build=_build_of(game), cpu_tier=cpu_tier or TESTED_CPU_TIER), f)
    print(line, flush=True)
    return 0 if verdict == 'PASS' else 1


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def installed_app(game, identity=None, launchers_dir=None):
    """Resolve the installed .app path for game (and optional named manifest identity such as 'owner').

    Prefers the requested identity's bundle_name (or the manifest's default bundle_name) when present on disk,
    falling back to declared alt/legacy app names (e.g. Call of Duty Black Ops II.app / BO2 Zombies.app) if only
    one of those exists."""
    entry = GAMES[game]
    base = launchers_dir if launchers_dir is not None else LAUNCHERS
    if identity:
        identities = entry.get('identities') or {}
        if identity not in identities:
            avail = ', '.join(sorted(identities)) or 'none'
            raise KeyError(f"game '{game}' has no identity '{identity}' (available: {avail})")
        preferred = identities[identity]
        candidates = [preferred] + [n for n in entry.get('alt_apps', ()) if n != preferred]
    else:
        preferred = entry['app']
        candidates = [preferred] + [n for n in entry.get('alt_apps', ()) if n != preferred]
    for name in candidates:
        path = os.path.join(base, name)
        if os.path.isdir(path):
            return path
    return os.path.join(base, preferred)


def resolve_route(game, route):
    """A route name or path -> a file. Bare names: harness/gates/routes, then the runq routes dir."""
    route = route or GAMES[game]['drive']
    if not route:
        return None
    if os.path.isfile(route):
        return os.path.abspath(route)
    for d in (os.path.join(HERE, 'routes'), RUNQ_ROUTES):
        for name in (route, route + '.route'):
            if os.path.isfile(os.path.join(d, name)):
                return os.path.join(d, name)
    sys.exit(f'gate: no route {route}')


def route_len(path):
    """Seconds a pad script runs: the largest time in `padN = a-b:button, ...` lines, or duration_s."""
    best = 0.0
    for line in open(path):
        line = line.split('#', 1)[0]
        m = re.match(r'\s*duration_s\s*=\s*(\d+)', line)
        if m:
            best = max(best, float(m.group(1)))
        if re.match(r'\s*pad\d', line):
            for t in re.findall(r'(\d+(?:\.\d+)?)(?:-(\d+(?:\.\d+)?))?:', line):
                best = max(best, float(t[1] or t[0]))
    return best


def route_env(route):
    """The route's environment for SDK pads (harness/spec/boot-gate.md, Route file and Pads)."""
    env = {}
    for line in open(route):
        line = line.split('#', 1)[0]
        if '=' not in line:
            continue
        k, v = (x.strip() for x in line.split('=', 1))
        k = k.replace(' ', '')
        if not v or k.startswith('BO2ZM_TEST_BUTTONS'):
            continue
        if k.startswith(('BO2ZM_', 'AUDIO_', 'REX_')):
            env['REX_' + k[4:] if k.startswith('REX_') else 'REX_' + k] = v
    env['REX_HID_VIRTUAL_PAD_SCRIPT'] = os.path.abspath(route)
    # v0.11 uses a separate script driver and canonical setting names.
    env['REX_HID_DRIVERS'] = 'script,sdl3'
    env['REX_HID_SCRIPT_FILE'] = os.path.abspath(route)
    return env


def slot_port_offset():
    # runq gives each slot its own block (BO2_NET_PORT_OFFSET); a probe-then-bind pick races games started together.
    v = os.environ.get('BO2_NET_PORT_OFFSET', '')
    return v if v.isdigit() and int(v) + 1023 <= 65535 else None


def free_port_offset():
    return fast_test.pick_free_port_offset()


WINDOW_MODE_ENV_KEYS = (
    'REX_UI_WINDOW_MODE',
    'REX_CVAR_UI__WINDOW_MODE',
    'REX_CVAR_UI_WINDOW_MODE',
)


def apply_window_mode_env(env, *, visible=False):
    """Default launched games to REX_UI_WINDOW_MODE=hidden unless --visible or an explicit mode is already set."""
    if any(env.get(k) for k in WINDOW_MODE_ENV_KEYS):
        return env
    env['REX_UI_WINDOW_MODE'] = 'normal' if visible else 'hidden'
    return env


def window_mode_runq_extra(a, environ=None):
    """Return ('--env', ...) flags so runq jobs honor --visible, explicit caller env, or default hidden mode."""
    caller_env = os.environ if environ is None else environ
    explicit_from_flag = dict(kv.split('=', 1) for kv in (getattr(a, 'env', None) or ()) if '=' in kv)
    if any(explicit_from_flag.get(k) for k in WINDOW_MODE_ENV_KEYS):
        return ()
    for k in WINDOW_MODE_ENV_KEYS:
        if caller_env.get(k):
            return ('--env', f'{k}={caller_env[k]}')
    mode = 'normal' if getattr(a, 'visible', False) else 'hidden'
    return ('--env', f'REX_UI_WINDOW_MODE={mode}')


def resolve_savepoint_path(spec, game=None, app=None, savepoints_dir=None, engine_sha=None):
    """Resolve --savepoint <name-or-path> to an absolute .rexsp path."""
    root = os.path.expanduser(savepoints_dir or SAVEPOINTS_DIR)
    fp = install_guard.fingerprint(app) if app and os.path.isdir(app) else None
    return str(fast_test.resolve_savepoint(spec, root=root, game=game, fingerprint=fp, engine_sha=engine_sha))


def apply_savepoint_env(env, savepoint_path):
    """Inject the engine's launch-time savepoint setting (kernel.load_savepoint) without clobbering explicit env."""
    if savepoint_path:
        env.setdefault('REX_KERNEL_LOAD_SAVEPOINT', os.path.abspath(savepoint_path))
    return env


def resolve_clone_app(clone_path, src_app, *, explicit_src=False):
    """Return a persistent clone .app path, preserving an existing dylib-swapped clone when --app is omitted."""
    if not explicit_src:
        swapped = fast_test.is_swapped_clone(clone_path)
        if swapped is not None:
            return str(swapped)
    return fast_test.prepare_persistent_clone(src_app, clone_path)['clone_app']


def image_stats(ppm):
    """(mean, spread) of a P6 file from a sparse sample: a black or flat capture is a failed scene."""
    try:
        data = open(ppm, 'rb').read()
        head = data.split(b'\n', 3)
        body = head[3]
    except (OSError, IndexError):
        return None
    s = body[::997]
    if not s:
        return None
    mean = sum(s) / len(s)
    return mean, math.sqrt(sum((x - mean) ** 2 for x in s) / len(s))


def to_png(ppm):
    png = ppm[:-4] + '.png'
    return png if sh(['sips', '-s', 'format', 'png', ppm, '--out', png]).returncode == 0 else ppm


def kinds_of(log):
    """Normalized warning/error kinds (numbers, paths, quoted text stripped), like the old kinds.sh."""
    out = set()
    try:
        for line in open(log, errors='replace'):
            if ERR_KIND.search(line):
                s = re.sub(r"^\[[^\]]*\] ", '', line.rstrip())
                s = re.sub(r'\[t\d+\] ', '', s)
                s = re.sub(r"'[^']*'", 'Q', s)
                s = re.sub(r'path=\S*', 'path=P', s)
                out.add(re.sub(r'\d+', 'N', s)[:70])
    except OSError:
        pass
    return out


# ----------------------------------------------------------------------------------------------- one live game
def plant_hostile_defaults(out, name):
    """A throwaway HOME whose engine-default settings file (~/Library/Application Support/<name>/<name>.toml) points
    at a pad script and a foreign user folder: a launch that reads it shows the script in its log or creates the folder."""
    d = os.path.join(out, 'home', 'Library', 'Application Support', name)
    os.makedirs(d, exist_ok=True)
    route, user = os.path.join(out, 'hostile.route'), os.path.join(out, 'hostile-user')
    open(route, 'w').write('players = 1\n')
    open(os.path.join(d, f'{name}.toml'), 'w').write(
        f"[app]\nuser_root = '{user}'\n\n[hid]\ndrivers = 'script,sdl3'\n\n    [hid.script]\n    file = '{route}'\n")
    return route, user


def hostile_read(hostile, log_text):
    """The facts that show the planted default settings were read (empty when ignored)."""
    if not hostile:
        return ''
    route, user = hostile
    bad = []
    if os.path.basename(route) in log_text:
        bad.append('pad script from default settings')
    if os.path.exists(user):
        bad.append('user folder from default settings')
    return ', '.join(bad)


def new_appsupport_folders(before, names):
    """Top-level folders a test created under the real ~/Library/Application Support with this app's names."""
    root = os.path.join(HOME, 'Library', 'Application Support')
    try:
        now = set(os.listdir(root))
    except OSError:
        return []
    return sorted(n for n in now - before if n in names)


class Game:
    """A muted, hidden/minimized game with the Metal test control folder: ping, press, capture, state, close."""

    def __init__(self, app, out, game, route=None, ff=0, seed=True, env=None, via_open=False, args=(), seed_cache=None, headless_open=False, support_from=None, visible=False, cpu_tier=None):
        self.cpu_tier = fast_test.resolve_cpu_tier(cpu_tier)
        self.headless = not via_open or headless_open
        self.app, self.out, self.game = app.rstrip('/'), os.path.abspath(out), game
        self.hostile = None
        self.control, self.logs, self.support = (os.path.join(self.out, n) for n in ('control', 'logs', 'support'))
        if os.path.exists(os.path.join(self.control, 'pid.txt')):   # another game (or an old run) owns this dir: sharing it would cross their control channels
            raise SystemExit(f'FAIL run dir {self.out} already has a game control channel (control/pid.txt); use a fresh --out')
        for d in (self.control, self.logs, os.path.join(self.out, 'shots')):
            os.makedirs(d, exist_ok=True)
        plist = check_app(self.app, game, require_headless=True)
        if self.headless:
            prepare_headless_clone(self.app)
        self.launcher = os.path.join(self.app, 'Contents', 'MacOS', plist['CFBundleExecutable'])
        self.game_executable = os.path.realpath(os.path.join(self.app, 'Contents', 'MacOS', plist['Metal360Game'])) if plist.get('Metal360Game') else None
        # metal360 launchers read METAL360_*; fork apps name their prefix or default to BO2
        prefix = plist.get('RexEnvPrefix') or ('METAL360' if 'Metal360Game' in plist else 'BO2')
        folder = plist.get('RexSupportFolder') or plist.get('Metal360SupportName') or GAMES[game]['seed']   # test the folder the installed app will really use
        src = os.path.join(HOME, 'Library', 'Application Support', folder) if folder else None
        if support_from and os.path.isdir(support_from):   # fresh-launch load: the saving run's profile (its content packages)
            src = support_from
        if seed and src and os.path.isdir(src) and not os.path.exists(self.support):
            subprocess.run(['cp', '-cR', src, self.support], check=True)   # APFS clone of the owner profile; the owner's copy is never written
        os.makedirs(self.support, exist_ok=True)
        if seed_cache:   # replace the profile's shader cache with a clone of another one (install carry-over, warm-up)
            to = os.path.join(self.support, 'cache', 'shaders')
            shutil.rmtree(to, ignore_errors=True); os.makedirs(os.path.dirname(to), exist_ok=True)
            subprocess.run(['cp', '-cR', seed_cache, to], check=True)
        explicit_port_offset = (
            (env or {}).get('REX_NET_SYSTEM_PORT_OFFSET')
            or os.environ.get('REX_NET_SYSTEM_PORT_OFFSET')
            or slot_port_offset()
        )
        e = dict(os.environ)
        e.update({
            'REX_AUDIO_MUTE': 'true', 'REX_APU_MUTE': 'true', 'REX_WINDOW_START_MINIMIZED': 'true', 'REX_UI_SDL_START_MINIMIZED': 'true', 'REX_UI_FULLSCREEN': 'false',
            'REX_METAL_TEST_CONTROL_DIR': self.control, 'REX_METAL_TEST_BACKGROUND': '1',
            'SDL_HIDAPI_LIBUSB': '0', 'SDL_JOYSTICK_HIDAPI': '0', 'SDL_JOYSTICK_MFI': '0', 'SDL_JOYSTICK_IOKIT': '0',   # never open the owner's real pads (GameController + IOKit too: his pad drove a test Guide 11-29)
            'SDL_WINDOW_ACTIVATE_WHEN_SHOWN': '0', 'SDL_WINDOW_ACTIVATE_WHEN_RAISED': '0', 'SDL_HINT_MAC_BACKGROUND_APP': '1',
            f'{prefix}_SUPPORT_DIR': self.support, f'{prefix}_LOG_DIR': self.logs, f'{prefix}_NO_DIALOG': '1', 'BO2_NO_DIALOG': '1',
            'METAL360_SUPPORT_DIR': self.support, 'METAL360_LOG_DIR': self.logs, 'METAL360_NO_DIALOG': '1',
            'REX_METAL_FRAME_LOGGING': 'true', 'REX_LOG_LEVEL': 'info', 'REX_INPUT_LOG_STATE': 'true', 'MVK_CONFIG_FAST_MATH_ENABLED': '0',
            'REX_NET_SYSTEM_PORT_OFFSET': str(explicit_port_offset or free_port_offset()),
        })
        e.update(private_env(plist, self.support, self.logs, headless=self.headless))
        if route:
            e.update(route_env(route))
        if ff and ff != 1:
            e['REX_GUEST_TIME_SCALE'] = str(ff)
            e['REX_HID_SCRIPT_GUEST_TIME'] = 'true'
            e['REX_HID_VIRTUAL_PAD_GUEST_TIME'] = 'true'   # the route keeps its pace in guest time
        e.update(env or {})
        apply_window_mode_env(e, visible=visible)
        e['REX_HEADLESS'] = 'true' if self.headless else 'false'
        if plist.get('Metal360Game') and not via_open:   # settings stay in the run dir (open tests the launcher alone, like Finder)
            args = [f"--config_file={os.path.join(self.support, plist['Metal360Game'] + '.toml')}"] + list(args)
        if via_open and plist.get('Metal360Game'):   # regression 1206: settings left at the engine's default place must be ignored
            self.hostile = plant_hostile_defaults(self.out, plist['Metal360Game'])
            e['HOME'] = os.path.join(self.out, 'home')
        canonical_env(plist, e)
        self.env, self.t0 = e, time.monotonic()
        self.proc = None
        self.guard = None
        self.cleanup_ok = None
        self.via_open = via_open
        if via_open:   # Finder-style launch: Launch Services limits (256 open files), env passed with --env
            self.guard = LaunchGuard(self.app, seconds=170, out=self.out)   # backstop only: 50 s killed b25 when Launch Services took 30 s (pid wait 90 + ready 25 + quit 20 fit; job timeout 180)
            oargs = ['open', '-n', '-g', '-j', '--stdout', os.path.join(self.out, 'stdout.txt'), '--stderr', os.path.join(self.out, 'stdout.txt')]
            for k, v in e.items():
                if k.startswith(('REX_', 'SDL_', 'BO2', 'MVK_')) or k.endswith(('_SUPPORT_DIR', '_LOG_DIR', '_NO_DIALOG')) or (k == 'HOME' and v != HOME):
                    oargs += ['--env', f'{k}={v}']
            try:
                open_cmd = fast_test.wrap_cpu_tier(oargs + [self.app, '--args'] + list(args), self.cpu_tier)
                subprocess.run(open_cmd, check=True, timeout=5)
                self.pid = self._find_pid(90)  # first launch of a new bundle: Launch Services registers + checks it first (slow in Low Power)
            except BaseException:
                self.guard.stop()
                raise
        else:
            launch_cmd = fast_test.wrap_cpu_tier([self.launcher] + list(args), self.cpu_tier)
            self.proc = subprocess.Popen(launch_cmd, env=e, stdin=subprocess.DEVNULL,
                                         stdout=open(os.path.join(self.out, 'stdout.txt'), 'ab'), stderr=subprocess.STDOUT, cwd=self.out)
            self.pid = self.proc.pid

    def _control_pid(self):
        try:
            with open(os.path.join(self.control, 'pid.txt')) as f:
                pid = int(f.read().strip())
        except (OSError, ValueError):
            return None
        return pid if pid in app_processes(self.app) else None

    def _find_pid(self, wait):
        end = time.monotonic() + wait
        while time.monotonic() < end:
            pid = self._control_pid()
            if pid:
                return pid
            for candidate in app_processes(self.app):
                if self.game_executable and executable_path(candidate) == self.game_executable:
                    return candidate
            time.sleep(0.05)
        return None

    def alive(self):
        if self.via_open:
            pid = self._control_pid()
            if pid:
                self.pid = pid
                return True
            return bool(app_processes(self.app))
        return self.proc is not None and self.proc.poll() is None

    def exit_code(self):
        return self.proc.returncode if self.proc else None

    def ctl(self, text, timeout=30):
        stem = uuid.uuid4().hex
        tmp = os.path.join(self.control, stem + '.tmp')
        open(tmp, 'w').write(text + '\n')
        os.replace(tmp, os.path.join(self.control, stem + '.req'))
        reply = os.path.join(self.control, stem + '.reply')
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if os.path.exists(reply):
                r = open(reply).read().strip()
                os.unlink(reply)
                return r
            if not self.alive():
                break
            time.sleep(0.05)
        try:
            os.unlink(os.path.join(self.control, stem + '.req'))
        except OSError:
            pass
        return ''

    def wait_ready(self, timeout):
        """True once the control channel answers a ping."""
        while time.monotonic() - self.t0 < timeout and self.alive():
            if os.path.exists(os.path.join(self.control, 'pid.txt')) and self.ctl('ping', 2).startswith('ok'):
                # the log is flushed after the control channel answers, so give the marker a moment (bench a2/b2, 1127-120008)
                if getattr(self, 'headless', not self.via_open) and not self.wait_log('[headless] active ', 10):
                    self.start_error = 'off-screen startup was not confirmed ([headless] active missing)'
                    return False
                return True
            time.sleep(0.5)
        return False

    def log(self):
        names = [os.path.join(self.logs, n) for n in os.listdir(self.logs) if n.endswith('.log')]
        return max(names, key=os.path.getmtime) if names else None

    def log_text(self):
        p = self.log()
        return open(p, errors='replace').read() if p else ''

    def wait_log(self, needle, timeout, start=0):
        end = time.monotonic() + timeout
        while time.monotonic() < end and self.alive():
            if needle in self.log_text()[start:]:
                return True
            time.sleep(0.5)
        return needle in self.log_text()[start:]

    def shot(self, name, screen=False):
        """Window-less capture -> shots/NAME.png; returns (png path, (mean, spread)) or (None, None). screen = with the overlay."""
        r = self.ctl('capture screen' if screen else 'capture', 30)
        if not r.startswith('ok '):
            return None, None
        ppm = r[3:].strip()
        dst = os.path.join(self.out, 'shots', name + '.ppm')
        shutil.copy(ppm, dst)
        return to_png(dst), image_stats(dst)

    def frames(self):
        """Frames presented so far: present_submit rows in the game's frame csv (flushed every 500 ms), or None without a csv."""
        self.ctl('flush 1500', 5)
        csvs = glob.glob(os.path.join(self.logs, 'frames-*.csv'))
        if not csvs:
            return None
        return sum(1 for line in open(max(csvs, key=os.path.getmtime)) if line.startswith('present_submit'))

    def stop(self):
        if self.via_open:
            # Launch Services children are outside runq's process group. The independent guard
            # cleans them even if this gate is killed; ordinary cleanup never trusts a launcher PID.
            self.cleanup_ok = self.guard.stop() if self.guard else terminate_app(self.app)
            return self.cleanup_ok
        if self.alive():
            self.ctl('close', 5)
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
        for sig in (signal.SIGTERM, signal.SIGKILL):
            if self.alive():
                self.proc.send_signal(sig)
                try:
                    self.proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
        self.cleanup_ok = terminate_app(self.app)
        return self.cleanup_ok


def fd_count(pid):
    r = sh(['lsof', '-p', str(pid)])
    return len(r.stdout.splitlines()) if r.returncode in (0, 1) else 0


def baseline_diff(game_obj, baseline, out):
    """New warning/error kinds vs a baseline kinds.txt (from an earlier gate run); writes kinds.txt."""
    kinds = kinds_of(game_obj.log() or '')
    open(os.path.join(out, 'kinds.txt'), 'w').write('\n'.join(sorted(kinds)) + '\n')
    if baseline and os.path.exists(baseline):
        old = set(open(baseline).read().splitlines())
        return sorted(kinds - old)
    return None


# ----------------------------------------------------------------------------------------------- inner gates (run inside a runq job)
def g_boot(a, G, stop=True):
    """stop=False: the boot phase of `all` - judge, then leave the game running for the guide that follows."""
    secs = a.secs
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    t_ready = time.monotonic() - G.t0
    end = time.monotonic() + secs
    while time.monotonic() < end and G.alive():
        time.sleep(1)
    alive = G.alive()
    frames = G.frames() if alive else None
    png, st = G.shot('boot') if alive else (None, None)
    text = G.log_text()
    crash = CRASH.search(text)
    dropped = settings_dropped(text)
    if stop:
        G.stop()
    os.makedirs(a.out, exist_ok=True)
    new = baseline_diff(G, a.kinds_from, a.out)
    ok = alive and not crash and not dropped and (frames is None or frames > 0) and (st is None or st[0] > 3 or st[1] > 3)
    facts = f'ready {t_ready:.0f}s alive {secs}s frames {frames} image {"mean %.0f sd %.0f" % st if st else "none"}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    if dropped:
        facts += f' LOG settings dropped: {dropped}'
    if new:
        facts += f' new-kinds {len(new)}'
    return out_line('PASS' if ok else 'FAIL', 'boot', a.game, facts, G.out, a.out)


def g_shot(a, G):
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    at = a.at or GAMES[a.game]['scene_s']
    ff = a.ff or 1
    shots, ok_any = [], False
    t_end = time.monotonic() + at / ff
    while time.monotonic() < t_end and G.alive():
        time.sleep(1)
    if ff != 1:
        G.ctl('timescale 1', 10)
        time.sleep(3)
    if a.every:
        return shot_timeline(a, G, at)
    for i in range(3):   # three looks 2 s apart: a single frame can be a fade or a loading flash
        png, st = G.shot(f'scene{i}') if G.alive() else (None, None)
        if png:
            shots.append((png, st))
            ok_any = ok_any or (st and (st[0] > 8 or st[1] > 8))
        time.sleep(2)
    alive = G.alive()
    crash = CRASH.search(G.log_text())
    G.stop()
    ok = alive and ok_any and not crash
    facts = f'scene at {at}s (ff {ff}) shots {len(shots)} ' + (f'mean {shots[-1][1][0]:.0f} sd {shots[-1][1][1]:.0f}' if shots and shots[-1][1] else 'none')
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'shot', a.game, facts, os.path.join(a.out, 'shots'), a.out)


def black_stretch(rows, every):
    """Longest black stretch in seconds, and whether the last look shows a picture. rows are (t, mean, sd[, done]): the
    second a look began and, optionally, the second it returned. A failed capture (mean None) is no evidence of a
    picture, so it counts as black (review 12-08); a stretch runs from its first black look to the next picture, by
    the clock, so a capture that hangs for a minute counts as a minute (review 12-08b #9)."""
    best, start = 0, None
    black = lambda mean, sd: mean is None or (mean <= 8 and sd <= 8)
    for t, mean, sd, *done in rows:
        if black(mean, sd):
            start = t if start is None else start
            best = max(best, max([t + every, *done]) - start)
        else:
            best, start = max(best, t - start) if start is not None else best, None
    return round(best), bool(rows) and not black(*rows[-1][1:3])


def shot_timeline(a, G, start):
    """One look every a.every s from start to a.until s: tells a fade (short black) from a stall (stays black)."""
    rows, t = [], int(start)
    os.makedirs(os.path.join(a.out, 'shots'), exist_ok=True)
    t0 = time.monotonic() - start
    while t <= a.until and G.alive():
        time.sleep(max(0, t0 + t - time.monotonic()))
        began = time.monotonic() - t0
        png, st = G.shot(f't{t:03d}')
        done = time.monotonic() - t0
        rows.append((began, *(st[:2] if png and st else (None, None)), done))
        t += a.every * max(1, math.ceil((done - t) / a.every))   # a slow look skips the looks it missed: no catch-up burst
    alive = G.alive()
    crash = CRASH.search(G.log_text())
    G.stop()
    with open(os.path.join(a.out, 'shots', 'timeline.tsv'), 'w') as f:
        f.writelines(f'{t:.0f}\t{m:.0f}\t{d:.0f}\n' if m is not None else f'{t:.0f}\tnone\tnone\n' for t, m, d, _ in rows)
    best, picture_at_end = black_stretch(rows, a.every)
    ok = alive and not crash and picture_at_end and best <= a.max_black
    facts = (f'timeline {start}-{a.until}s every {a.every}s looks {len(rows)} longest black {best}s '
             f'picture at end {picture_at_end}' + (f' LOG {crash.group(0)}' if crash else ''))
    return out_line('PASS' if ok else 'FAIL', 'shot', a.game, facts, os.path.join(a.out, 'shots'), a.out)


# Forza menus by OCR, title -> Super Sprint sign -> event card -> Car Select (fork fh1-soak-autodrive d9bd47f8, our work).
FH1_MENUS = [
    (r'START RACE', 'a', 'start-race-menu'),
    (r'CAR SELECT', None, 'car-select'),
    (r'ENTER EVENT|FESTIVAL RACE', 'a', 'event-card'),
    (r'SIGN UP|SIGN ME UP|SUPER SPRINT', 'x', 'sign'),
    (r'SINGLE PLAYER', 'a', 'single-player'),
    (r'PRESS START', 'start', 'title'),
]


def menu_walk(G, recognize, rules, goal, log, timeout=600):
    """Press through menus by OCR until the rule named `goal` matches. -> (milestones, png of the goal screen or None)."""
    end, n, seen, last, same = time.monotonic() + timeout, 0, [], None, 0
    while time.monotonic() < end and G.alive():
        n += 1
        png, _ = G.shot(f'menu-{n:04d}', screen=True)
        text = ' '.join(w['text'] for w in recognize(png)) if png else ''
        rule = next((r for r in rules if re.search(r[0], text, re.I)), None)
        if rule and rule[2] == goal:
            seen.append(goal)
            return seen, png
        if rule:
            log('menu', rule[2], G.ctl(f'press {rule[1]} 200'))
            seen.append(rule[2])
            time.sleep(3)
        else:   # a screen that waits for A (loading tips end with one)
            same = same + 1 if text == last else 0
            if same >= 10 and text:
                G.ctl('press a 200')
                same = 0
            time.sleep(2)
        last = text
    return seen, None


def g_carsel(a, G):
    """Forza Car Select: menus by OCR from the menu seed, then screen captures of the car thumbnails (resolve read-back)."""
    if 'menu_seed' not in GAMES[a.game]:
        return out_line('FAIL', 'carsel', a.game, 'no menu seed for this game', a.out, a.out)
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    log_f = open(os.path.join(a.out, 'carsel.log'), 'a', buffering=1)
    log = lambda *x: log_f.write(f'{time.monotonic() - G.t0:8.1f} ' + ' '.join(str(v) for v in x) + '\n')
    seen, png = menu_walk(G, _driving.recognize, FH1_MENUS, 'car-select', log)
    shots = []
    if png:
        time.sleep(4)   # thumbnails render after the list appears
        for i, button in enumerate(('right', 'right', 'right', 'down', 'right')):
            p, st = G.shot(f'carsel{i}', screen=True)
            if p:
                shots.append(p)
            G.ctl(f'press {button} 200')
            time.sleep(3)
    alive = G.alive()
    crash = CRASH.search(G.log_text())
    G.stop()
    ok = bool(png) and len(shots) >= 3 and alive and not crash
    facts = f'path {"/".join(seen) or "none"} car-select {"reached" if png else "NOT REACHED"} shots {len(shots)} alive {alive}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'carsel', a.game, facts, os.path.join(a.out, 'shots'), a.out)


FH1_CAR_SELECT = r'CAR SELECT|CHOOSE (YOUR |A )?CAR|SELECT (YOUR |A )?CAR'


def g_fh1seed(a, G):
    """Forza from a fresh profile: title, then the memory autodriver (forza_drive.py) through the opening race, then
    menus until a car choice shows. Captures that screen and keeps the profile as a seed for carsel."""
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    log_f = open(os.path.join(a.out, 'seed.log'), 'a', buffering=1)
    log = lambda *x: log_f.write(f'{time.monotonic() - G.t0:8.1f} ' + ' '.join(str(v) for v in x) + '\n')
    end, n, same, races, carsel = time.monotonic() + (a.secs if a.secs != 45 else 1500), 0, 0, [], None
    while time.monotonic() < end and G.alive() and not carsel:
        n += 1
        png, _ = G.shot(f'seed-{n:04d}', screen=True)
        words = _driving.recognize(png) if png else []
        text = ' '.join(w['text'] for w in words)
        if re.search(FH1_CAR_SELECT, text, re.I):
            carsel = png
            break
        if re.search(r'PRESS START', text):
            log('title', G.ctl('press start 200'))
            time.sleep(3)
        elif _driving.forza_distance(words) is not None or re.search(r'PROGRESS|POSITION', text):
            try:   # the race path and car state are in guest memory (same xex as the fork, same addresses)
                r = _forza.drive_race(G, log, timeout=900, trace=os.path.join(a.out, 'trace.txt'))
            except Exception as e:   # noqa: BLE001 - not a race (free roam) or the layout moved
                r = dict(finished=False, error=str(e)[:160])
                G.ctl('trigger r 1 4000')   # free roam: roll forward a little, the next look decides again
                time.sleep(4)
            races.append(r)
            log('race', json.dumps(r))
        else:   # a menu or a screen that waits for A; menus over live scenes never OCR the same twice, so count looks
            same += 1
            if same >= 3:
                log('no rule for 3 looks, A', text[:80], G.ctl('press a 200'))
                same = 0
            time.sleep(2)
    shots = []
    if carsel:
        time.sleep(4)
        for i, button in enumerate(('right', 'right', 'right')):
            p_, _ = G.shot(f'carsel{i}', screen=True)
            shots.append(p_)
            G.ctl(f'press {button} 200')
            time.sleep(3)
    alive = G.alive()
    crash = CRASH.search(G.log_text())
    G.stop()
    seed = os.path.expanduser('~/Games/Xbox360/bo2-build/seeds/fh1-metal360')
    if carsel and alive and not crash and not os.path.exists(seed):
        subprocess.run(['cp', '-cR', G.support, seed], check=True)   # never overwrite an existing seed
    ok = bool(carsel) and alive and not crash
    facts = f'car choice {"reached" if carsel else "NOT REACHED"} races {len(races)} finished {sum(bool(r.get("finished")) for r in races)} shots {len(shots)} alive {alive}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'fh1seed', a.game, facts, os.path.join(a.out, 'shots'), a.out)


def campaign_proof(a, G):
    """Check an in-game pause menu and two opposing, input-driven camera turns."""
    length = route_len(a.route_file)
    deadline = G.t0 + length / (a.ff or 1) + 5
    while G.alive() and time.monotonic() < deadline:
        time.sleep(0.5)
    if not G.alive():
        return False, f'exited {G.exit_code()} before gameplay check'
    if a.ff and a.ff != 1:
        G.ctl('timescale 1', 5)
    if not G.ctl('press start 500', 5).startswith('ok'):
        return False, 'Start input failed'
    time.sleep(2)
    pause, _ = G.shot('campaign-pause')
    if not pause:
        return False, 'pause capture missing'
    try:
        words = ' '.join(w['text'] for w in _driving.recognize(pause))
    except (ValueError, OSError) as error:
        return False, f'pause OCR failed: {error}'
    if not _driving.campaign_pause(a.game, words, G.support):
        return False, f'in-game pause menu missing (OCR {words[:160]!r})'
    if not G.ctl('press b 500', 5).startswith('ok'):
        return False, 'resume input failed'
    time.sleep(2)
    for name, command in (
        ('before', None), ('idle', None),
        ('right', 'stick r 0.55 0 650'), ('left', 'stick r -0.55 0 650'),
    ):
        if command and not G.ctl(command, 5).startswith('ok'):
            return False, f'camera input failed: {command}'
        time.sleep(1.2)
        if not G.shot(f'campaign-{name}')[0]:
            return False, f'{name} camera capture missing'
    return _driving.campaign_motion(os.path.join(a.out, 'shots'))


def g_fallout3_drive(a, G):
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    try:
        facts = drive_nursery(G, _driving)
        verdict = 'PASS'
    except (OSError, ValueError, RuntimeError) as e:
        facts, verdict = str(e), 'FAIL'
    G.stop()
    text = G.log_text()
    crash = CRASH.search(text)
    if crash:
        facts, verdict = f'{facts} LOG {crash.group(0)}', 'FAIL'
    baseline_diff(G, a.kinds_from, a.out)
    return out_line(verdict, 'drive', a.game, facts, a.out, a.out)


def g_drive(a, G):
    if a.game == 'fallout3' and not a.route:
        return g_fallout3_drive(a, G)
    route = a.route_file
    length = route_len(route) if route else a.secs
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    if a.game in _driving.CAMPAIGN_GAMES:
        ok, facts = campaign_proof(a, G)
        crash = CRASH.search(G.log_text())
        alive = G.alive()
        G.stop()
        if crash:
            facts += f' LOG {crash.group(0)}'
        return out_line('PASS' if ok and alive and not crash else 'FAIL', 'drive', a.game,
                        f'gameplay {ok} alive {alive}; {facts}', a.out, a.out)
    t_end = G.t0 + (length + 20) / (a.ff or 1) + 30
    nxt, n = time.monotonic() + 60, 0
    died = None
    burst_until = None
    while time.monotonic() < t_end:
        if not G.alive():
            died = G.exit_code()
            break
        now = time.monotonic()
        if burst_until is None and ((a.game == 'nfsmw' and 'INGAMEB.LZC' in G.log_text())
                                   or (a.game == 'bo1' and 'zombie_theater.ff' in G.log_text())):
            burst_until, nxt = now + 60, now
        if now >= nxt:
            # screen = presented drawable with the Guide overlay; guest-only when no paint is available
            if not (burst_until and G.shot(f'drive{n:02d}', screen=True)[0]):
                G.shot(f'drive{n:02d}')
            # bo1 without the zone-open log never starts a burst; 10 s shots keep two in-map captures in reach
            slow = 10 if a.game == 'bo1' and burst_until is None else 60
            n, nxt = n + 1, now + (2 if burst_until and now < burst_until else slow)
        time.sleep(1)
    alive = G.alive()
    if alive:
        G.shot('drive-end')
    text = G.log_text()
    crash = CRASH.search(text)
    G.stop()
    new = baseline_diff(G, a.kinds_from, a.out)
    proof = verify_driving(a.game, a.out, text)
    ok = alive and not crash and proof["passed"]
    facts = f'gameplay {proof["passed"]} route {os.path.basename(route) if route else "-"} {length:.0f}s alive {alive} shots {n + 1}'
    if died is not None:
        facts += f' exited {died}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    if new is not None:
        facts += f' new-kinds {len(new)}'
    return out_line('PASS' if ok else 'FAIL', 'drive', a.game, facts, a.out, a.out)


def g_guide(a, G):
    if getattr(a, 'boot_first', None):   # `all`: the boot gate is judged in this launch's first seconds (before the Guide press)
        g_boot(a.boot_first, G, stop=False)
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    G.shot('before', screen=True)
    mark = 0
    opened = G.wait_log('[guide] opened by', a.ready_timeout / 4 + 60)
    time.sleep(1)
    G.shot('open', screen=True)
    time.sleep(3)
    G.shot('open-rb', screen=True)
    closed = G.wait_log('[guide] closed', 30)
    time.sleep(2)
    G.shot('after', screen=True)
    r1 = r2 = ''
    alive = G.alive()
    text = G.log_text()
    sysui = re.findall(r'XN_SYS_UI\s*=\s*(\d)', text[mark:])
    crash = CRASH.search(text)
    G.stop()
    ok = alive and opened and closed and not crash and (not sysui or (sysui[0] == '1' and sysui[-1] == '0'))
    facts = f'opened {opened} closed {closed} XN_SYS_UI {"".join(sysui) or "n/a"} alive {alive} press-replies {r1!r}/{r2!r}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'guide', a.game, facts, os.path.join(a.out, 'shots'), a.out)


def g_open(a, G):
    # G was started with via_open: a Finder-style launch of the scratch clone (Launch Services open-file limit 256)
    if not G.pid:
        G.stop()
        return out_line('FAIL', 'open', a.game, '`open -n` started no process', a.out, a.out)
    # Finder-style launch can take tens of seconds before SDL and the test-control
    # endpoint come up, especially when other projects are loading the host.
    mx, end, ready = 0, time.monotonic() + min(a.secs, 120), False
    while time.monotonic() < end and G.alive():
        mx = max(mx, fd_count(G.pid))
        ready = ready or (os.path.exists(os.path.join(G.control, 'pid.txt')) and G.ctl('ping', 2).startswith('ok'))
        time.sleep(0.25)
    alive = G.alive()
    headless = '[headless] active ' in G.log_text()
    frames = G.frames() if alive and ready else None
    # A windowed quit (test-control close = SDL quit, the menu/Cmd-Q path) must exit on its own and leave no
    # crash report; v0.11 crashed on every windowed quit and headless gates never see it.
    since, quit_ok = time.time(), False
    if alive and ready and G.ctl('close', 5).startswith('ok'):
        end = time.monotonic() + 20
        while time.monotonic() < end and G.alive():
            time.sleep(0.25)
        quit_ok = not G.alive()
    clean = G.stop()
    name = os.path.basename(G.game_executable or '')
    reports = [r for r in glob.glob(os.path.expanduser(f'~/Library/Logs/DiagnosticReports/{glob.escape(name)}*.ips'))
               if name and os.path.getmtime(r) >= since - 1]
    crash = CRASH.search(G.log_text())
    hostile = hostile_read(G.hostile, G.log_text())
    ok = (alive and ready and clean and quit_ok and not reports and 0 < mx < 256 and not crash
          and frames is not None and frames > 0 and not hostile and headless == getattr(G, 'headless', not G.via_open))
    open(os.path.join(a.out, 'fd.txt'), 'w').write(f'pid={G.pid}\nmaxfd={mx}\n')
    facts = f'ready {ready} alive {alive} max-fds {mx} (<256) frames {frames} quit {quit_ok} crash-reports {len(reports)} cleanup {clean}'
    facts += f' headless {headless}'
    facts += f' default-settings {"READ: " + hostile if hostile else "ignored" if G.hostile else "not checked"}'
    if reports:
        facts += ' ' + ','.join(os.path.basename(r) for r in reports)
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'open', a.game, facts, a.out, a.out)


MATCH_LINE = re.compile(r'^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) .*\] the game.s client is in a match', re.M)   # not the pad script's 'waiting for ...' echo


def match_window(csv, log_text, route_s):
    """(start_ms, end_ms) on the frame csv clock from the game's first 'is in a match' log line (BO2) to the route's end, or None.
    The csv name carries its start as epoch ms (frames-<ms>-<pid>.csv)."""
    m = MATCH_LINE.search(log_text)
    born = re.match(r'frames-(\d{13})-', os.path.basename(csv))
    if not m or not born:
        return None
    match_ms = datetime.datetime.strptime(m.group(1), '%Y-%m-%d %H:%M:%S.%f').timestamp() * 1000 - int(born.group(1))
    # The route clock starts about when the csv does, so its end is route_s from the csv start.
    return (match_ms, route_s * 1000) if 0 < match_ms < route_s * 1000 else None


def guest_frames(lines, window=None):
    """[(frame_id, t_ms, frame_ms)] from guest_swap events (one per game frame; present_submit repeats re-presents),
    inside window (start_ms, end_ms) when given, else from the second swap on."""
    out, previous = [], None
    for line in lines:
        p = line.split(',')
        if p[0] != 'guest_swap':
            continue
        stamp = int(p[2]) / 1000
        if window and stamp > window[1]:
            break
        if window and stamp < window[0]:
            previous = stamp
            continue
        if previous is not None and stamp > previous:
            out.append((p[1], stamp, stamp - previous))
        previous = stamp
    return out


def g_speedrun(a, G):
    """One speed run of a non-BO2 game: drive route, then OUT/run/perf.tsv from the game's frame csv so abverdict can read it."""
    route = a.route_file
    length = route_len(route)
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    end = time.monotonic() + length + 20
    while time.monotonic() < end and G.alive():
        time.sleep(2)
    alive = G.alive()
    G.ctl('flush 3000', 10)
    G.stop()
    if G.log():   # runq reads class bench results ('[bench] json' lines) from OUT/game.log, beside summary.json
        shutil.copyfile(G.log(), os.path.join(a.out, 'game.log'))
    csv = max(glob.glob(os.path.join(a.out, 'frames-*.csv')) + glob.glob(os.path.join(G.out, 'logs', 'frames-*.csv')), key=os.path.getmtime, default=None)
    n = 0
    rows = []
    window = None
    if csv:
        window = match_window(csv, G.log_text() or '', length)
        os.makedirs(os.path.join(a.out, 'run'), exist_ok=True)
        import perf_csv
        perf_csv.convert(csv, os.path.join(a.out, 'run', 'perf.tsv'), os.path.splitext(os.path.basename(route))[0], window=window)
        with open(os.path.join(a.out, 'run', 'perf.tsv')) as source:
            for line in source:
                if line.startswith('#') or line.startswith('frame\t'):
                    continue
                p = line.rstrip('\n').split('\t')
                try:
                    rows.append({'frame_ms': float(p[2])})
                    n += 1
                except (ValueError, IndexError):
                    continue
        summary = perf_summary.stats(rows)
        with open(os.path.join(a.out, 'summary.json'), 'w') as f:
            json.dump({'summary': summary, 'cpu_tier': fast_test.resolve_cpu_tier(getattr(a, 'cpu_tier', None))}, f)

    ok = alive and n > 200
    return out_line('PASS' if ok else 'FAIL', 'speedrun', a.game, f'alive {alive} frames {n} csv {csv}', a.out, a.out)


def fail_start(a, G, why):
    why = getattr(G, 'start_error', None) or why
    died = G.exit_code()
    tail = (G.log_text()[-300:] or '').replace('\n', ' ')
    G.stop()
    return out_line('FAIL', a.gate, a.game, f'{why} (exit {died}) log tail: {tail}', a.out, a.out)


def g_save(a, G):
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    scene = 'gate'
    if a.game == 'gears' and a.route_file:
        ok, facts = campaign_proof(a, G)
        if not ok:
            return out_line('FAIL', 'save', a.game, facts, a.out, a.out)
        scene = 'play'
    path = os.path.join(a.out, 'savepoints', scene + '.rexsp')
    os.makedirs(os.path.dirname(path), exist_ok=True)
    reply = G.ctl('savepoint save ' + path, 120)
    alive = G.alive()
    G.stop()
    size = os.path.getsize(path) if os.path.isfile(path) else 0
    ok = reply.startswith('ok') and size > 0 and alive
    return out_line('PASS' if ok else 'FAIL', 'save', a.game,
                    f'alive {alive} bytes {size} reply {reply or "no reply"}', a.out, a.out)


AUDIO_10S = re.compile(r'\[audio\] 10 s: (\d+) periods pulled; (\d+) stream periods starved')
WAV_DATA_START = 44   # apu.dump_wav writes a plain 44-byte float WAV header


def wav_rms_windows(path, start_byte, window_s=10.0, rate=48000, channels=2):
    """dBFS of each window of the float stereo mix dump from start_byte on (-999 = digital silence)."""
    from array import array
    with open(path, 'rb') as f:
        f.seek(max(start_byte, WAV_DATA_START))
        data = f.read()
    samples = array('f')
    samples.frombytes(data[:len(data) // 4 * 4])
    step = int(window_s * rate) * channels
    out = []
    for k in range(0, len(samples) - step + 1, step):
        block = samples[k:k + step]
        rms = math.sqrt(sum(x * x for x in block) / len(block))
        out.append(20 * math.log10(rms) if rms > 0 else -999.0)
    return out


def load_verdict(log_after, frames_gained, alive, windows, hold_s):
    """(ok, facts) for the minute after an in-process load: a 'loaded' line alone proves nothing (12-08: BO2 loaded,
    then played in silence with 1845/1876 periods starved and faulted 13 s later)."""
    pulled = starved = 0
    for p, st in AUDIO_10S.findall(log_after):
        pulled, starved = pulled + int(p), starved + int(st)
    crash = CRASH.search(log_after)
    loud = [w for w in windows if w > -70]
    audio_ok = pulled > 0 and starved * 10 <= pulled and len(windows) >= hold_s // 10 - 1 and len(loud) == len(windows)
    frames_ok = frames_gained is not None and frames_gained >= hold_s * 10
    ok = alive and not crash and audio_ok and frames_ok
    facts = (f'after load: alive {alive}, frames +{frames_gained}, audio {starved}/{pulled} periods starved, '
             f'mix dBFS per 10 s {[round(w, 1) for w in windows]}' + (f', LOG {crash.group(0)}' if crash else ''))
    return ok, facts


def g_load(a, G):
    """Save, load in-process, keep playing hold_s and prove sound, frames and no fault (manager rule 12-08).
    --reps N loads the same save N times (each minute judged); --load-file SP proves a fresh-launch load instead."""
    hold_s = 60
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    wav = os.path.join(a.out, 'mix.wav')
    mark = lambda: (len(G.log_text()), os.path.getsize(wav) if os.path.isfile(wav) else 0)
    load_file = getattr(a, 'load_file', None)
    if load_file:
        at_log, at_wav = 0, 0
        if not G.wait_log('[savepoint] loaded', 300):
            return out_line('FAIL', 'load', a.game, f'fresh launch never logged "[savepoint] loaded" for {load_file}', a.out, a.out)
        at_log, at_wav = mark()
        steps_, saved = [None], f'fresh launch of {os.path.basename(load_file)}'
    else:
        end = G.t0 + (a.at or GAMES[a.game]['scene_s'])
        while G.alive() and time.monotonic() < end:
            time.sleep(1)
        path = os.path.join(a.out, 'savepoints', 'load-gate.sp')
        os.makedirs(os.path.dirname(path), exist_ok=True)
        saved = G.ctl('savepoint save ' + path, 120)
        if not saved.startswith('ok') or not os.path.isfile(path):
            return out_line('FAIL', 'load', a.game, f'save failed: {saved or "no reply"}', a.out, a.out)
        steps_ = [path] * max(1, getattr(a, 'reps', 1) or 1)
    results = []
    for n, path in enumerate(steps_, 1):
        loaded = 'ok (at launch)'
        if path:
            at_log, at_wav = mark()
            loaded = G.ctl('savepoint load ' + path, 180)
            if not loaded.startswith('ok'):
                results.append((False, f'load {n}: failed: {loaded or "no reply"}'))
                break
        frames0 = G.frames()
        G.shot(f'after-load-{n}')
        end = time.monotonic() + hold_s
        while G.alive() and time.monotonic() < end:
            time.sleep(1)
        alive = G.alive()
        frames1 = G.frames() if alive else None
        G.shot(f'after-hold-{n}')
        windows = wav_rms_windows(wav, at_wav) if os.path.isfile(wav) else []
        windows = windows[:hold_s // 10]
        ok, facts = load_verdict(G.log_text()[at_log:], None if frames0 is None or frames1 is None else frames1 - frames0,
                                 alive, windows, hold_s)
        results.append((ok, f'load {n} ({loaded[:40]}): {facts}'))
        if not ok:
            break
    G.stop()
    ok = len(results) == len(steps_) and all(r[0] for r in results)
    with open(os.path.join(a.out, 'loads.txt'), 'w') as f:
        f.write('\n'.join(('PASS ' if r[0] else 'FAIL ') + r[1] for r in results) + '\n')
    return out_line('PASS' if ok else 'FAIL', 'load', a.game,
                    f'save {saved[:60]}; {sum(r[0] for r in results)}/{len(steps_)} loads held 60 s; ' + results[-1][1], a.out, a.out)


def replay_build(path):
    """(build dir with rexgpu-replay, pinned SDK dir) for a metal360 work dir, game build dir or engine build dir.
    Game builds compile without the engine tests, so they fall back to metal360's cached top-level SDK build
    of the same pin (~/Library/Caches/metal360/codegen/<commit>/build), building rexgpu-replay there once."""
    build = os.path.join(path, 'build') if os.path.isfile(os.path.join(path, 'build', 'CMakeCache.txt')) else path
    try:
        cache = open(os.path.join(build, 'CMakeCache.txt'), errors='replace').read()
    except OSError:
        return build, None
    m = re.search(r'^(?:REXSDK_DIR|CMAKE_HOME_DIRECTORY):\w+=(.+)$', cache, re.M)
    sdk = m.group(1).strip() if m else None
    if sdk and not os.path.isfile(os.path.join(sdk, 'tools/gputest/replay-gate/replay-gate')):
        sdk = None
    if os.path.isfile(os.path.join(build, 'rexgpu-replay')) or not sdk:
        return build, sdk
    host = os.path.join(HOME, 'Library/Caches/metal360/codegen', os.path.basename(sdk.rstrip('/')), 'build')
    found = lambda: sorted(glob.glob(os.path.join(sdk, 'out', '*', 'rexgpu-replay')) + glob.glob(os.path.join(host, 'rexgpu-replay')))
    if not found() and os.path.isfile(os.path.join(host, 'CMakeCache.txt')):
        buildq = os.environ.get('BUILDQ') or shutil.which('buildq') or os.path.join(SPOOL, 'bin', 'buildq')
        sh([buildq, '--', 'cmake', '--build', host, '--target', 'rexgpu-replay'])
    # the SDK's CMake writes binaries to <sdk>/out/<preset>, not the build dir
    return (os.path.dirname(found()[0]) if found() else build), sdk


def g_replay(a):
    if len(a.game) != 1:
        sys.exit('gate replay BUILD_DIR|WORK_DIR [--replay-tool ENGINE/tools/gputest/replay-gate/replay-gate] [--only TRACE]')
    out = os.path.abspath(a.out or default_out('all', 'replay'))
    os.makedirs(out, exist_ok=True)
    build, sdk = replay_build(os.path.abspath(a.game[0]))
    tool = a.replay_tool or (sdk and os.path.join(sdk, 'tools/gputest/replay-gate/replay-gate'))
    if not os.path.isdir(build) or not tool or not os.path.isfile(tool):
        return out_line('FAIL', 'replay', 'all', 'missing build directory or replay tool', out, out)
    cmd = [os.path.abspath(tool), 'check', build]
    if a.only:
        cmd += ['--only', a.only]
    r = sh(cmd)
    with open(os.path.join(out, 'replay-gate.txt'), 'w') as f:
        f.write(r.stdout + r.stderr)
    passed = r.returncode == 0 and re.search(r'^RESULT: PASS\b', r.stdout, re.M)
    return out_line('PASS' if passed else 'FAIL', 'replay', 'all',
                    f'exit {r.returncode}; build {build}; see replay-gate.txt', out, out)


ARCHIVE_LOADED = re.compile(r'Metal binary archive: loaded (\d+) segment')


def cache_verdict(first_log, second_log):
    """(ok, facts) for two starts on one fresh support folder: the first must open shader storage, the second load it."""
    opened = bool(ARCHIVE_LOADED.search(first_log))
    loaded = max((int(n) for n in ARCHIVE_LOADED.findall(second_log)), default=0)
    return opened and loaded > 0, f'storage opened on first start {opened}, archive segments loaded on second start {loaded}'


def g_cache(a, G):
    """Shader cache: start on an empty support folder, stop, start again; the second start must load what the first saved.
    A converter app that opens no shader storage compiles every shader on every start (all metal360 apps until 125078d)."""
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    time.sleep(a.secs)
    first = G.log_text()
    G.stop()
    with contextlib.suppress(FileNotFoundError):   # the first game is gone; its pid file would block the second start
        os.remove(os.path.join(G.control, 'pid.txt'))
    G2 = Game(a.app, a.out, a.game, seed=False, env=dict(kv.split('=', 1) for kv in a.env),
              visible=getattr(a, 'visible', False), cpu_tier=getattr(a, 'cpu_tier', None))
    try:
        if not G2.wait_ready(a.ready_timeout):
            return fail_start(a, G2, 'second start: control channel never answered')
        time.sleep(15)
        ok, facts = cache_verdict(first, G2.log_text())
    finally:
        G2.stop()
    return out_line('PASS' if ok else 'FAIL', 'cache', a.game, facts, a.out, a.out)


def g_play(a, G):
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    def capture(timeout=30, *, screen=False):
        r = G.ctl('capture screen' if screen else 'capture', max(0.01, min(30, timeout)))
        return r[3:].strip() if r.startswith('ok ') else None
    with open(os.path.join(a.out, 'steps.txt'), 'w') as f:
        def say(line):
            f.write(line + '\n')
            f.flush()
        ok, lines = steps.Runner(G.ctl, G.log_text, capture, os.path.join(a.out, 'shots'), say=say,
                                 alive=G.alive).run(a.steps_list)
    for ppm in glob.glob(os.path.join(a.out, 'shots', '*.ppm')):
        to_png(ppm)
    alive = G.alive()
    crash = CRASH.search(G.log_text())
    G.stop()
    if G.log():
        shutil.copyfile(G.log(), os.path.join(a.out, 'game.log'))
    ok = ok and alive and not crash
    facts = f'steps {len(lines)}/{len(a.steps_list)} alive {alive} last: {lines[-1] if lines else "none"}'
    if crash:
        facts += f' LOG {crash.group(0)}'
    return out_line('PASS' if ok else 'FAIL', 'play', a.game, facts, a.out, a.out)


def g_bundle_seed(a, G):
    """Fresh profile: check that the runtime staged the packaged seed and used its archives."""
    if not G.wait_ready(a.ready_timeout):
        return fail_start(a, G, 'control channel never answered')
    G.wait_log('[shader-seed] queued ', 45)
    log = G.log_text()
    queued = re.search(r'\[shader-seed\] queued ([1-9]\d*) pipelines', log)   # 'queued 0' fails (core-features review #8)
    staged = re.search(r'\[shader-prebuild\] ([1-9]\d*) shaders, ([1-9]\d*) binary archives staged from .*[/]shader_prebuild', log)
    seed = re.search(r'\[shader-seed\] .*[/]shader_seed: .*?([1-9]\d*) pipelines to create', log)
    # one line per pipeline variant (rtv-bindless, rtv-bindless.ns1, ...), printed even when every copy failed (0 of N):
    # each must install all its shipped archives, and together at least the staged count (review 12-08e #11)
    loaded = re.findall(r'\[shader-prebuild\] \S+: (\d+) of (\d+) shipped archives installed as segments', log)
    installed = sum(int(count) for count, _ in loaded)
    ok = (queued and G.alive() and not CRASH.search(log) and bool(staged and seed) and installed >= int(staged[2])
          and all(count == total != '0' for count, total in loaded))
    facts = (f'{staged[1]} bundled shaders and {staged[2]} bundled archives staged, '
             f'{installed} archives installed, {seed[1] if seed else 0} seed pipelines to create, queued {bool(queued)}') if staged else 'no bundled prebuild staged'
    G.stop()
    return out_line('PASS' if ok else 'FAIL', 'seed', a.game, facts, a.out, a.out)


INNER = dict(load=g_load, play=g_play, cache=g_cache, fh1seed=g_fh1seed, carsel=g_carsel, save=g_save, boot=g_boot, shot=g_shot, drive=g_drive, guide=g_guide, open=g_open, speedrun=g_speedrun, seed=g_bundle_seed)


def run_inner(a):
    """Runs inside the runq job (or --now): start the game the way the gate needs, then the gate body."""
    os.makedirs(a.out, exist_ok=True)
    if a.gate == 'play' and a.reps > 1:
        lines = []
        for i in range(1, a.reps + 1):
            b = argparse.Namespace(**vars(a)); b.reps, b.out = 1, os.path.join(a.out, f'boot{i:02d}')
            run_inner(b)
            txt = os.path.join(b.out, 'gate.txt')
            lines.append(open(txt).read().strip() if os.path.exists(txt) else f'FAIL play {a.game} no result | {b.out}')
        with open(os.path.join(a.out, 'boots.txt'), 'w') as f:
            f.write('\n'.join(lines) + '\n')
        passed = sum(line.startswith('PASS') for line in lines)
        return out_line('PASS' if passed == a.reps else 'FAIL', 'play', a.game,
                        f'{passed}/{a.reps} boots passed, see boots.txt', a.out, a.out)
    a.route_file = None
    need_route = a.gate in ('shot', 'drive', 'speedrun', 'load') or (a.gate == 'save' and a.game == 'gears')
    if need_route or a.route:
        a.route_file = resolve_route(a.game, a.route) if (a.route or GAMES[a.game]['drive']) else None
    if need_route and not a.route_file and a.gate != 'shot':
        return out_line('FAIL', a.gate, a.game, 'no drive route for this game yet (pass --route)', a.out, a.out)
    nursery_drive = a.gate == 'drive' and a.game == 'fallout3' and not a.route
    if nursery_drive:
        a.route_file = os.path.join(a.out, 'pads.route')
        with open(a.route_file, 'w') as route:
            route.write('players = 1\n')
    if a.gate == 'guide':   # the Guide button comes from the pad script: open, RB, LB, close (times in guest seconds)
        t = a.at or GAMES[a.game]['settle_s']
        a.route_file = os.path.join(a.out, 'guide.route')
        # Title input may not be polled during an intro. Retry opening, then
        # anchor navigation/close to the overlay event rather than boot time.
        # A game with a ready line gets its taps after that line, not at a fixed time: under load BO2's menu
        # came up after the fixed taps and the Guide never opened (1-player gate, cutover-wave-ports-3).
        after = GAMES[a.game].get('guide_after')
        if after and not a.at:
            t = 2
        taps = ', '.join(f'{t + n * 3}-{t + n * 3 + 0.4}:guide' for n in range(4))
        if after and not a.at:
            taps = f'wait_log "{after}" 300, ' + taps
        with open(a.route_file, 'w') as route:
            route.write(f'players = 1\npad1 = {taps}, 0:until_log "[guide] opened" 120, '
                        '3-3.4:rb, 6-6.4:lb, 9-9.4:y\n')
    if a.gate == 'play':
        try:
            with open(a.steps) as source:
                header, a.steps_list = steps.parse(source.read().replace('{OUT}', a.out))
        except (OSError, ValueError) as e:
            return out_line('FAIL', 'play', a.game, f'invalid steps file: {e}', a.out, a.out)
        if 'players' in header and (not header['players'].isdigit() or not 1 <= int(header['players']) <= 4):
            return out_line('FAIL', 'play', a.game, 'steps players must be from 1 to 4', a.out, a.out)
        keep = [line for line in open(a.route_file)] if a.route_file else []
        keep = [line for line in keep if not re.match(r'\s*(pad\d|players)\s*=', line)]
        a.route_file = os.path.join(a.out, 'pads.route')
        with open(a.route_file, 'w') as route:
            route.write(f'players = {header.get("players", 1)}\n' + ''.join(keep))
    seed = a.gate in ('shot', 'drive', 'guide', 'speedrun', 'play', 'load') and not a.no_seed
    if nursery_drive:
        seed = False   # the closed-loop route starts a new character
    menu_seed = GAMES[a.game].get('menu_seed') if a.gate == 'carsel' and not a.no_seed else None
    if menu_seed and 'Metal360Game' in plistlib.load(open(os.path.join(a.app, 'Contents', 'Info.plist'), 'rb')):
        menu_seed += '-metal360'   # converter apps reject the fork profile as tampered; fh1seed makes this one
    if menu_seed and not os.path.exists(os.path.join(a.out, 'support')):   # APFS clone; the seed itself is never written
        subprocess.run(['cp', '-cR', os.path.expanduser(menu_seed), os.path.join(a.out, 'support')], check=True)
    if a.gate in ('carsel', 'fh1seed'):   # one virtual pad for the menu presses and the driver
        a.route_file = os.path.join(a.out, 'pads.route')
        open(a.route_file, 'w').write('players = 1\n')
    info = plistlib.load(open(os.path.join(a.app, 'Contents', 'Info.plist'), 'rb'))
    appsupport_names = {n for n in (a.game, info.get('Metal360Game'), info.get('CFBundleExecutable')) if n}
    try:
        appsupport_before = set(os.listdir(os.path.join(HOME, 'Library', 'Application Support')))
    except OSError:
        appsupport_before = set()
    try:
        env = dict(kv.split('=', 1) for kv in a.env)
        sp_spec = getattr(a, 'savepoint', None)
        resolved_sp = None
        if sp_spec:
            resolved_sp = resolve_savepoint_path(sp_spec, a.game, a.app, getattr(a, 'savepoints_dir', None))
            apply_savepoint_env(env, resolved_sp)
            if a.gate == 'load' and not getattr(a, 'load_file', None):
                a.load_file = resolved_sp
        if a.gate == 'load':   # the mix after mute, so a muted test still proves the game makes sound
            env.setdefault('REX_APU_DUMP_WAV', os.path.join(a.out, 'mix.wav'))
            if getattr(a, 'load_file', None):   # fresh-launch load: the engine loads it during start
                apply_savepoint_env(env, a.load_file)
        G = Game(a.app, a.out, a.game, route=a.route_file, ff=a.ff,
                 seed=seed, via_open=(a.gate == 'open'), env=env, seed_cache=getattr(a, 'seed_cache', None), support_from=(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(a.load_file))), 'support') if getattr(a, 'load_file', None) else None),
                 headless_open=getattr(a, 'headless_open', False), visible=getattr(a, 'visible', False),
                 cpu_tier=getattr(a, 'cpu_tier', None))
    except Exception as e:   # noqa: BLE001 - setup problem, report it
        return out_line('FAIL', a.gate, a.game, f'could not start: {e}', a.out, a.out)
    signal.signal(signal.SIGTERM, lambda *_: (G.stop(), sys.exit(3)))
    try:
        rc = INNER[a.gate](a, G)
    finally:
        G.stop()
    stray = new_appsupport_folders(appsupport_before, appsupport_names)
    if stray:   # 1206: a test's saved settings in the engine's default folder steered every later launch
        return out_line('FAIL', a.gate, a.game, f'test created ~/Library/Application Support/{", ".join(stray)} (settings must stay in the run dir)', a.out, a.out)
    return rc


ALL_GATES = ('boot', 'guide', 'drive')


def all_inner(a):
    """`all` inside its runq job: launch 1 = boot then guide, launch 2 = drive. Each writes its own gate.txt/gate.json
    (the dirs the separate gates would use), so a drive that dies leaves the boot and guide results standing."""
    import copy
    dirs = dict(zip(ALL_GATES, a.sub.split(',')))
    def phase(gate, **kw):
        b = copy.copy(a); b.gate, b.out = gate, dirs[gate]
        b.env = list(a.env)
        for k, v in kw.items():
            setattr(b, k, v)
        return b
    launches = [phase('guide', route=None, boot_first=phase('boot'))]
    if GAMES[a.game]['drive'] or a.route:
        launches.append(phase('drive', at=None))
    rc = 0
    for b in launches:
        try:
            rc |= run_inner(b)
        except (Exception, SystemExit) as e:   # noqa: BLE001 - one launch failing must not take the next one down
            rc |= out_line('FAIL', b.gate, a.game, f'gate error {e!r}', b.out, b.out)
        if b.gate == 'guide' and not os.path.exists(os.path.join(dirs['boot'], 'gate.txt')):
            rc |= out_line('FAIL', 'boot', a.game, 'the boot+guide launch ended before the boot check', dirs['boot'], dirs['boot'])
    return rc


def g_all(a):
    """Outer `all`: one queue job, then print the result lines (a missing one FAILs with the job's exit)."""
    src_app = a.app or installed_app(a.game)
    base = os.path.abspath(a.out) if a.out else default_out(a.game, 'all')
    gates = ALL_GATES if (GAMES[a.game]['drive'] or a.route) else ALL_GATES[:2]
    # each attempt's children write inside its own folder: a reused or shared --out never reports another run's result
    # (1206 b24, review 12-08e #9)
    attempt = os.path.join(base, f'attempt-{time.time_ns()}')
    dirs = [os.path.join(attempt, g) for g in ALL_GATES]
    for d in dirs:
        os.makedirs(d)
    try:
        app = resolve_clone_app(a.clone, src_app, explicit_src=bool(a.app)) if getattr(a, 'clone', None) else src_app
        check_app(app, a.game, require_headless=True)
    except (OSError, ValueError, plistlib.InvalidFileException) as e:
        return out_line('FAIL', 'all', a.game, f'app preflight: {e}', base, base)
    b = argparse.Namespace(**vars(a)); b.app, b.sub = app, ','.join(dirs)
    if getattr(b, 'savepoint', None):
        try:
            b.savepoint = resolve_savepoint_path(b.savepoint, a.game, app, getattr(a, 'savepoints_dir', None))
        except (OSError, ValueError) as e:
            return out_line('FAIL', 'all', a.game, f'savepoint preflight: {e}', base, base)
    if a.now or os.environ.get('RUNQ_JOB'):
        return all_inner(b)
    route = resolve_route(a.game, a.route) if (a.route or GAMES[a.game]['drive']) else None
    drive_t = int(a.ready_timeout + route_len(route) + 120) if route else 0
    args = ['--'] + inner_args(b, '{OUT}') + ['--sub', b.sub]
    timeout = getattr(a, 'job_timeout', None) or 600 + drive_t
    r = runq_submit(args, f'gate-{a.game}-all', app, attempt, a.klass, timeout,
                    extra=('--env', 'REX_HEADLESS=true') + window_mode_runq_extra(a))
    rc = 0
    for g, d in zip(gates, dirs):
        rc |= queued_result(r, g, a.game, d)
    return rc


# ----------------------------------------------------------------------------------------------- outer: queue the inner as a runq job
def runq_submit(args, name, app, out, klass, timeout, extra=(), wait=True, solo=False):
    cmd = [RUNQ, 'submit', '--class', klass, '--name', name, '--out', out, '--timeout', str(timeout)]
    if app:
        cmd += ['--app', app]
    if solo:
        cmd += ['--solo', '--timing']
    cmd += list(extra) + (['--wait'] if wait else [])
    cmd += list(args)
    return sh(cmd)


def default_out(game, gate):
    """A fresh run dir, created here with an exclusive mkdir: two gates started in the same second get different dirs
    (1127-070645 collision: one route-end close reached both games). The pid suffix keeps names readable; the loop
    covers one process asking twice in a second."""
    os.makedirs(RUNS, exist_ok=True)
    stamp = f'{time.strftime("%m%d-%H%M%S")}-p{os.getpid()}'
    for n in range(1000):
        out = os.path.join(RUNS, f'{game}-{gate}-{stamp}' + (f'-{n}' if n else ''))
        try:
            os.mkdir(out)
            return out
        except FileExistsError:
            continue
    raise RuntimeError(f'no free run dir for {game}-{gate}-{stamp}')


def inner_args(a, out):
    x = [sys.executable, '-I', os.path.abspath(__file__), '--inner', a.gate, a.game, '--out', '{OUT}', '--app', '{APP}']
    for k in ('route', 'steps', 'at', 'ff', 'secs', 'ready_timeout', 'kinds_from', 'every', 'until', 'max_black', 'reps', 'load_file', 'savepoint', 'savepoints_dir', 'cpu_tier'):
        if getattr(a, k, None) not in (None, '', 0) or (k == 'max_black' and getattr(a, k, None) == 0):   # 0 is a real limit
            x += [f'--{k.replace("_", "-")}', str(getattr(a, k))]
    for e in a.env:
        x += ['--env', e]
    if a.no_seed:
        x.append('--no-seed')
    if getattr(a, 'headless_open', False):
        x.append('--headless-open')
    if getattr(a, 'visible', False):
        x.append('--visible')
    if getattr(a, 'seed_cache', None):
        x += ['--seed-cache', os.path.abspath(os.path.expanduser(a.seed_cache))]
    return x


def queue_gate(a, gate=None, game=None):
    """Submit one gate as a runq job, wait, print and return the result line."""
    gate, game = gate or a.gate, game or a.game
    b = argparse.Namespace(**vars(a)); b.gate, b.game = gate, game
    src_app = a.app if (a.app and game == a.game) else installed_app(game)
    requested_out = os.path.abspath(a.out if (a.out and game == a.game and gate == a.gate) else default_out(game, gate))
    os.makedirs(requested_out, exist_ok=True)
    # Every queued attempt gets fresh output and support state, even when --out is reused.
    out = os.path.join(requested_out, f'attempt-{time.time_ns()}')
    os.makedirs(out)
    try:
        app = resolve_clone_app(a.clone, src_app, explicit_src=bool(a.app and game == a.game)) if getattr(a, 'clone', None) else src_app
        check_app(app, game, require_headless=True)
    except (OSError, ValueError, plistlib.InvalidFileException) as e:
        return out_line('FAIL', gate, game, f'app preflight: {e}', out, out)
    if getattr(b, 'savepoint', None):
        try:
            b.savepoint = resolve_savepoint_path(b.savepoint, game, app, getattr(a, 'savepoints_dir', None))
        except (OSError, ValueError) as e:
            return out_line('FAIL', gate, game, f'savepoint preflight: {e}', out, out)
    if a.now or os.environ.get('RUNQ_JOB'):   # inside a runq job already: run here, a nested submit would hold this slot idle
        b.app, b.out = app, out
        return run_inner(b)
    timeout = getattr(a, 'job_timeout', None) or {'play': 1800, 'load': 1500, 'boot': 300, 'shot': 900, 'drive': 1500, 'guide': 600, 'open': 180, 'fh1seed': 2100, 'cache': 900}.get(gate, 900) * getattr(a, 'reps', 1)
    args = ['--'] + inner_args(b, out)
    extra = ('--window', '--env', 'REX_HEADLESS=false') if gate == 'open' and not getattr(a, 'headless_open', False) else ('--env', 'REX_HEADLESS=true')
    extra += window_mode_runq_extra(b)
    if os.environ.get('REX_NET_SYSTEM_PORT_OFFSET'):   # a caller's fixed offset (port-clash tests) must reach the job
        extra += ('--env', 'REX_NET_SYSTEM_PORT_OFFSET=' + os.environ['REX_NET_SYSTEM_PORT_OFFSET'])
    r = runq_submit(args, f'gate-{game}-{gate}', app, out, a.klass, timeout, extra=extra, solo=getattr(a, 'solo', False))
    return queued_result(r, gate, game, out)


def queued_result(r, gate, game, out):
    """The result line a queued job left in out, accepted only with the queue's own success: a job runq marked invalid
    (throttling, outside load) or failed turns a PASS into FAIL; the child's line stays as gate.child.* (review 12-08e #9)."""
    txt = os.path.join(out, 'gate.txt')
    if not os.path.exists(txt):
        return out_line('FAIL', gate, game, f'job produced no result (runq exit {r.returncode}): {(r.stdout + r.stderr)[-200:].strip()}', out, out)
    line = open(txt).read().strip()
    if line.startswith('PASS') and r.returncode:
        for ext in ('txt', 'json'):
            if os.path.exists(os.path.join(out, f'gate.{ext}')):
                os.replace(os.path.join(out, f'gate.{ext}'), os.path.join(out, f'gate.child.{ext}'))
        return out_line('FAIL', gate, game, f'runq exit {r.returncode} overrides the job\'s PASS: {(r.stdout + r.stderr)[-200:].strip()}',
                        out, out)
    print(line)
    return 0 if line.startswith('PASS') else 1


def g_check(a):
    """`metal360 gate GAME`: boot, then drive when the game has a route (or --route is given)."""
    rc = queue_gate(a, 'boot')
    if GAMES[a.game]['drive'] or a.route:
        rc = queue_gate(a, 'drive') or rc
    return 1 if rc else 0


def g_set(a):
    games = a.games or SET_GAMES
    import concurrent.futures as cf
    with cf.ThreadPoolExecutor(len(games)) as ex:
        res = list(ex.map(lambda g: queue_gate(a, 'boot', g), games))
    return 0 if not any(res) else 1


CONTROL_CACHE = os.path.join(SPOOL, 'control-cache')
CONTROL_CACHE_VER = 1        # bump when runq's speed-run rules change: old cached controls are then ignored
CONTROL_MAX_AGE_S = 6 * 3600  # a cached control is reused for pairs 2+ of a verdict only while this fresh
CONTROL_KEEP = 3


def control_key(game, app, route, cpu_tier='normal'):
    """Same control binary + game + route + cpu_tier + code version. Hashes every file under Contents/MacOS (a rebuilt or
    re-signed control gets a new key)."""
    tier = fast_test.resolve_cpu_tier(cpu_tier)
    h = hashlib.sha1(f'{CONTROL_CACHE_VER}|{game}|{route}|{tier}'.encode())
    for dp, _, fs in sorted(os.walk(os.path.join(app, 'Contents', 'MacOS'))):
        for f in sorted(fs):
            h.update(f.encode())
            with open(os.path.join(dp, f), 'rb') as fh:
                for blk in iter(lambda: fh.read(1 << 20), b''):
                    h.update(blk)
    return h.hexdigest()[:16]


def control_cached(key):
    """Valid, fresh control run dirs for this key, newest first. Validity is re-checked by abverdict (runq status)."""
    d = os.path.join(CONTROL_CACHE, key)
    out = []
    for f in sorted(glob.glob(os.path.join(d, '*.json')), reverse=True):
        try:
            e = json.load(open(f))
        except (OSError, ValueError):
            continue
        if time.time() - e['t'] <= CONTROL_MAX_AGE_S and os.path.isfile(os.path.join(e['out'], 'run', 'perf.tsv')):
            out.append(e['out'])
    return out[:CONTROL_KEEP]


def control_store(key, out, cpu_tier='normal'):
    d = os.path.join(CONTROL_CACHE, key)
    os.makedirs(d, exist_ok=True)
    json.dump({'t': time.time(), 'out': out, 'machine': os.uname().nodename,
               'cpu_tier': fast_test.resolve_cpu_tier(cpu_tier)},
              open(os.path.join(d, f'{time.time():.0f}-{os.path.basename(out)}.json'), 'w'))


def g_speed(a):
    """A/B speed pairs through the queue (class perf, solo) and abverdict; bo2 uses town4 via runq's route runs."""
    abv = os.path.abspath(os.path.join(HERE, '..', '..', 'tools', 'dev', 'abverdict.py'))
    if not (a.a and a.b):
        sys.exit('speed needs --a APP --b APP (the two builds to compare)')
    for app in (a.a, a.b):
        check_app(app, a.game, require_headless=True)
    outs = {'A': [], 'B': []}
    base = a.out or default_out(a.game, 'speed')
    # Control cache: pair 1 always runs a fresh control A (interleaved with B, same machine state). Pairs 2+ reuse
    # earlier valid runs of the same control binary instead of re-measuring it (statistical caveat: reused controls
    # were not interleaved with this B, so slow machine drift between them is not cancelled; hence the 6 h limit and
    # the fresh first pair). --no-control-cache turns it off.
    tier = fast_test.resolve_cpu_tier(getattr(a, 'cpu_tier', None))
    ckey = control_key(a.game, a.a, a.route or 'town4', cpu_tier=tier) if a.game == 'bo2' and not getattr(a, 'no_control_cache', False) else None
    cached = [c for c in control_cached(ckey)] if ckey else []
    for pair in range(1, a.pairs + 1):
        jobs = []
        for side, app in ((('A', a.a), ('B', a.b)) if pair % 2 else (('B', a.b), ('A', a.a))):   # alternate who runs first: the 2nd run of a pair is hotter
            out = os.path.join(base, f'{side}{pair}')
            if side == 'A' and pair > 1 and cached:
                outs['A'].append(cached.pop(0))
                print(f'control cache: pair {pair} reuses {outs["A"][-1]}')
                continue
            outs[side].append(out)
            if a.game == 'bo2':
                cmd = [RUNQ, 'submit', '--class', 'perf', '--app', app, '--route', resolve_route('bo2', a.route or 'town4'), '--name', f'gate-speed-{side}{pair}', '--out', out]
                for value in getattr(a, 'env', ()) or ():
                    cmd += ['--env', value]
                if getattr(a, 'savepoint', None):
                    sp = resolve_savepoint_path(a.savepoint, a.game, app, getattr(a, 'savepoints_dir', None))
                    cmd += ['--env', f'REX_KERNEL_LOAD_SAVEPOINT={sp}']
                if tier != 'normal':
                    cmd += ['--env', f'METAL360_CPU_TIER={tier}']
                cmd += list(window_mode_runq_extra(a))
            else:
                b = argparse.Namespace(**vars(a)); b.gate, b.out, b.cpu_tier = 'speedrun', out, tier
                if getattr(b, 'savepoint', None):
                    b.savepoint = resolve_savepoint_path(b.savepoint, a.game, app, getattr(a, 'savepoints_dir', None))
                b.seed_cache = a.b_seed_cache if side == 'B' else a.a_seed_cache
                cmd = [RUNQ, 'submit', '--class', 'perf', '--solo', '--timing', '--app', app, '--name', f'gate-speed-{side}{pair}', '--out', out, '--timeout', '1800', '--'] + inner_args(b, out)
            r = sh(cmd)
            m = re.search(r'job (\S+)', r.stdout)
            if not m:
                return out_line('FAIL', 'speed', a.game, f'submit failed: {(r.stdout + r.stderr)[-200:]}', base)
            jobs.append(m.group(1))
        sh([RUNQ, 'wait'] + jobs)
        if ckey and jobs:
            control_store(ckey, outs['A'][-1], cpu_tier=tier) if outs['A'][-1].startswith(base) and os.path.isfile(os.path.join(outs['A'][-1], 'run', 'perf.tsv')) else None
        v = sh(['python3', abv, '--a'] + outs['A'] + ['--b'] + outs['B'])
        print(v.stdout.strip().splitlines()[-1] if v.stdout.strip() else v.stderr.strip()[-200:])
        word = re.search(r'\b(FASTER|SLOWER|SAME|MORE|INVALID)\b', v.stdout or '')
        if v.returncode == 0:
            word = re.search(r'\b(FASTER|SLOWER|SAME)\b', v.stdout)
            return out_line('FAIL' if word and word.group(1) == 'SLOWER' else 'PASS', 'speed', a.game,
                            f'{word.group(1) if word else "?"} after {pair} pair(s): ' + ' '.join(v.stdout.split()[-12:]), base, base)
        if v.returncode == 2:   # a run collapsed or was invalid: redo this pair
            outs['A'].pop(); outs['B'].pop()
            continue
    return out_line('FAIL', 'speed', a.game, f'no verdict after {a.pairs} pairs (MORE = same within noise; treat as SAME if a speed change was not claimed)', base, base)


def seed_verdict(log_text, perf_tsv, max_hitches=1):
    """First launch with the shipped shader prebuild: in the match window, no shader is translated and at most
    max_hitches frames take over 50 ms. Times: perf.tsv t_ms counts from process start, the log's first line."""
    lines = log_text.splitlines()
    mi = next((i for i, l in enumerate(lines) if "client is in a match (cl_ingame)" in l), None)
    if mi is None or not lines:
        return False, 'the route never reached a match (no cl_ingame line)'
    at = lambda l: datetime.datetime.strptime(l[:23], '%Y-%m-%d %H:%M:%S.%f')
    match_ms = (at(lines[mi]) - at(lines[0])).total_seconds() * 1000
    translations = sum(1 for l in lines[mi:] if 'translated successfully (' in l)
    frames = [(float(c[1]), float(c[2])) for c in (l.split('\t') for l in open(perf_tsv)) if c[0].isdigit() and c[2] != '-']
    hitches = sum(1 for t, ms in frames if t >= match_ms and ms > 50)
    staged = next((l.split('] ', 1)[1] for l in lines[:mi] if '[shader-prebuild]' in l and 'staged' in l), 'no prebuild staged')
    ok = translations == 0 and hitches <= max_hitches
    return ok, (f'match at {match_ms / 1000:.0f} s; {translations} translations and {hitches} frames >50 ms in the match '
                f'({sum(1 for t, _ in frames if t >= match_ms)} frames); {staged[:120]}')


def g_seed(a):
    """Install check `seed`: first launch of the app on a clone of the owner's profile, 4p Town route (runq perf class,
    so the hitch count is not another game's). Needs a route with a match line: bo2 only."""
    if a.game in _driving.CAMPAIGN_GAMES:
        return queue_gate(a)
    if a.game != 'bo2':
        return out_line('FAIL', 'seed', a.game, 'no match-window route for this game (bo2 only)', '')
    app = os.path.abspath(a.app or installed_app(a.game, identity=getattr(a, 'identity', None)))
    check_app(app, a.game, require_headless=True)
    out = a.out or default_out(a.game, 'seed')
    cmd = [RUNQ, 'submit', '--class', 'perf', '--app', app, '--route', resolve_route('bo2', a.route or 'town4'),
           '--name', 'gate-seed', '--out', out]
    for value in getattr(a, 'env', ()) or ():
        cmd += ['--env', value]
    tier = fast_test.resolve_cpu_tier(getattr(a, 'cpu_tier', None))
    if tier != 'normal':
        cmd += ['--env', f'METAL360_CPU_TIER={tier}']
    cmd += list(window_mode_runq_extra(a))
    r = sh(cmd + ['--wait'])
    logs = sorted(glob.glob(os.path.join(out, 'logs', 'bo2-*.log')))
    perf = os.path.join(out, 'run', 'perf.tsv')
    if not logs or not os.path.isfile(perf):
        return out_line('FAIL', 'seed', a.game, f'run left no log or perf.tsv: {(r.stdout + r.stderr)[-200:]}', out, out)
    ok, facts = seed_verdict(open(logs[0], errors='replace').read(), perf)
    if r.returncode:   # an invalid perf run (throttling, contention) proves nothing (review 12-08e #9)
        ok, facts = False, f'runq exit {r.returncode}: {(r.stdout + r.stderr)[-200:].strip()} | {facts}'
    return out_line('PASS' if ok else 'FAIL', 'seed', a.game, facts, out, out)


def support_dir(name):
    """The Application Support folder an app names; METAL360_SUPPORT_ROOT points tests and dry runs at a clone."""
    return os.path.join(os.path.expanduser(os.environ.get('METAL360_SUPPORT_ROOT', '~/Library/Application Support')), name) if name else None


def g_install(a):
    """Install-with-checks. Checks (nothing written), then under a folder lock: restore copy, staged clone, user-file
    snapshot recheck and support backups, migration/carries, process recheck, rename commit with verified rollback."""
    game = a.game
    dest_dir = os.path.expanduser(a.dest or LAUNCHERS)
    dest = installed_app(game, identity=getattr(a, 'identity', None), launchers_dir=dest_dir)
    name = os.path.basename(dest)
    new = os.path.abspath(a.app or '')
    out = a.out or default_out(game, 'install')
    os.makedirs(out, exist_ok=True)
    fails = []
    notes = []
    if not os.path.isdir(os.path.join(new, 'Contents')):
        return out_line('FAIL', 'install', game, f'--app {new} is not an app bundle', out, out)
    try:
        check_app(new, game)
    except (OSError, ValueError, plistlib.InvalidFileException) as e:
        return out_line('FAIL', 'install', game, str(e), out, out)
    left = install_guard.leftovers(dest)
    if left:
        return out_line('FAIL', 'install', game, f'REFUSED: interrupted-install folders in {dest_dir}: {", ".join(left)}; '
                        f'recover by hand (a .rollback- folder may be the only copy of the old app)', out, out)
    # 1. owner is playing? any process running out of the installed app (runq clones live elsewhere)
    try:
        pids = install_guard.running_pids(dest)
    except (OSError, RuntimeError) as e:
        return out_line('FAIL', 'install', game, f'REFUSED: cannot check for a running {name}: {e}', out, out)
    if pids:
        return out_line('FAIL', 'install', game, f'REFUSED: {name} is running (pids {" ".join(pids)}); the owner may be playing', out, out)
    # 2. install base rule
    if a.repo:
        sh(['git', '-C', a.repo, 'fetch', '-q', 'origin'])
        ref = a.integration if '/' in a.integration else 'origin/' + a.integration
        ok = sh(['git', '-C', a.repo, 'merge-base', '--is-ancestor', ref, a.head]).returncode == 0
        notes.append(f'base {"ok" if ok else "BEHIND"} ({ref} vs {a.head})')
        if not ok:
            fails.append(f'{a.head} does not contain {ref}: rebase first (install base rule)')
    else:
        fails.append('--repo WORKTREE required for the install base rule (the tree the app was built from)')
    # 3. new app: codesign, launchable, and same identity as the installed one
    cs = sh(['codesign', '--verify', '--deep', '--strict', new])
    notes.append(f'codesign rc {cs.returncode}')
    if cs.returncode:
        fails.append('codesign --verify --deep --strict failed on the new app: ' + cs.stderr.strip()[:120])
    manifest = install_guard.load_manifest(game)
    try:
        fails += install_guard.launch_problems(new, manifest)
        fails += install_guard.required_payload_problems(new, manifest)
    except (OSError, plistlib.InvalidFileException) as e:
        fails.append(f'new app or required payload unreadable: {e}')
    if os.path.isdir(dest):
        try:
            pn = plistlib.load(open(os.path.join(new, 'Contents', 'Info.plist'), 'rb'))
            po = plistlib.load(open(os.path.join(dest, 'Contents', 'Info.plist'), 'rb'))
            planned = 'bundle-id' in ((manifest or {}).get('allow_loss') or {})
            if pn.get('CFBundleIdentifier') != po.get('CFBundleIdentifier') and not planned:
                fails.append(f'bundle id {pn.get("CFBundleIdentifier")} != installed {po.get("CFBundleIdentifier")}: wrong game?')
        except (OSError, plistlib.InvalidFileException) as e:
            fails.append(f'Info.plist unreadable: {e}')
    # 3b. install guard: losses vs the installed app (refuse unless --allow-loss names each), the manifest's gates for this
    # build, and an md5 snapshot of the user files the manifest requires (in the folder the INSTALLED app uses)
    old = dest if os.path.isdir(dest) else None
    support_hashes = {}
    old_s = new_s = None
    try:
        old_s, new_s = (install_guard.support_name(old) if old else None), install_guard.support_name(new)
        if old:
            fork = not install_guard._plist(old).get('Metal360Game')   # strict globs only for the fork -> metal360 switch
            support_hashes = install_guard.required_support_files(support_dir(old_s) if old_s else None, manifest, fork)
            notes.append(f'{len(support_hashes)} user file(s) snapshotted in {support_dir(old_s) if old_s else "(none)"}')
    except (OSError, ValueError, plistlib.InvalidFileException) as e:
        fails.append(str(e))
    old_support, new_support = support_dir(old_s), support_dir(new_s)
    # 3c. the restore folder never overlaps what install reads or replaces; each attempt gets its own subfolder (review 12-08)
    restore_base = os.path.realpath(os.path.expanduser(a.restore_dir or os.path.join(out, 'restore')))
    for what, p in (('new app', new), ('installed app', dest), ('install folder', dest_dir),
                    ('old support folder', old_support), ('new support folder', new_support)):
        if p and overlaps(restore_base, os.path.realpath(p)):
            fails.append(f'REFUSED: --restore-dir {restore_base} overlaps the {what} {p}')
    # 3d. a support-folder change is resolved here, so dry run and commit agree: --migrate-support copies the data,
    # otherwise the manifest (or --allow-loss support-folder) must allow a fresh profile, which touches neither folder
    moving = bool(old_s and new_s and old_s != new_s)
    plan = 'migrate' if moving and a.migrate_support else 'fresh' if moving else ''
    if plan:
        notes.append(f'support folder {old_s} -> {new_s}: ' + ('data migrated into a staged copy, published with the app'
                     if plan == 'migrate' else f'fresh profile, {old_s} and {new_s} left as they are'))
    # the new support folder is staged (migration, carries from the old app) and published with the app swap; a fresh
    # profile touches neither folder, so nothing is carried into it (review 12-08 #6, #7)
    stage_support = bool(new_s and old and plan != 'fresh')
    if stage_support:
        left = install_guard.leftovers(new_support)
        if left:
            fails.append(f'REFUSED: interrupted-install folders beside {new_support}: {", ".join(left)}; recover by hand')
        if os.path.islink(new_support):
            fails.append(f'REFUSED: {new_support} is a symlink; the install does not stage or publish through it')
    if plan == 'migrate' and old_support and os.path.isdir(old_support):
        try:
            fails += install_guard.migration_conflicts(old_support, new_support)
        except (OSError, ValueError) as e:
            fails.append(f'migration check failed: {e}')
    try:
        for s in {old_support, new_support} - {None}:
            busy = install_guard.profile_pids(s)
            if busy:
                fails.append(f'REFUSED: {s} is in use (pids {" ".join(busy)}); the owner may be playing')
    except (OSError, RuntimeError) as e:
        fails.append(f'REFUSED: cannot check for processes using the support folders: {e}')
    allowed = {x for v in a.allow_loss for x in v.split(',') if x}
    try:
        lost = install_guard.losses(new, old, manifest)
        if old:
            # the stored list step 6 adds the old sets to, as it will be after step 4c; none when nothing is carried
            cache = stage_support and os.path.join(new_support, 'cache', 'shaders')
            if plan == 'migrate' and cache_carry(os.path.join(old_support, 'cache', 'shaders'), cache) == 'carry':
                cache = os.path.join(old_support, 'cache', 'shaders')
            lost.update(shader_seed_loss(new, old, cache and os.path.join(cache, 'shareable')))
        if a.migrate_support:
            lost.pop('support-folder', None)
        allowed |= install_guard.reviewed(lost, manifest)
        text = install_guard.report(new, old, lost, allowed)
        with open(os.path.join(out, 'install-diff.txt'), 'w') as f:
            f.write(text + '\n')
        print(text)
        unallowed = sorted(set(lost) - allowed)
        if unallowed:
            fails.append('REFUSED, would lose: ' + ', '.join(unallowed) + ' (name each in --allow-loss only if intended)')
        stale = sorted(allowed - set(lost))
        if stale:
            notes.append('--allow-loss names nothing lost: ' + ', '.join(stale))
        if manifest is None:
            notes.append(f'no games/{game}/install_manifest.toml (no required gates)')
        else:
            build = install_guard.fingerprint(new)
            miss = install_guard.missing_gates(game, build, manifest, install_guard.gate_records(RUNS, *a.runs))
            notes.append(f'build {build}')
            if miss:
                fails.append(f'no PASS record for build {build} of gate(s): {" ".join(miss)} (run them on this exact app first)')
    except (OSError, plistlib.InvalidFileException) as e:
        fails.append(f'install guard could not read the bundles: {e}')
    if fails:
        return out_line('FAIL', 'install', game, '; '.join(fails) + ' | ' + '; '.join(notes), out, out)
    if a.dry_run:
        return out_line('PASS', 'install', game, 'dry run, all checks passed, nothing copied | ' + '; '.join(notes), out, out)
    restore = os.path.join(restore_base, time.strftime('%Y%m%d-%H%M%S-') + str(os.getpid()), name)
    staged = os.path.join(dest_dir, f'.{name}.staged-{os.getpid()}')   # same folder as dest, so the commit is one rename
    # migration fills a staged copy of the new support folder beside it; it replaces the live one only with the app swap
    sup_staged = os.path.join(os.path.dirname(new_support), f'.{new_s}.staged-{os.getpid()}') if stage_support else None
    def verify(app):
        """'' when app is the new build, signed and launchable: the staged copy, before anything is published."""
        if sh(['codesign', '--verify', '--deep', '--strict', app]).returncode:
            return f'codesign failed on {app}'
        if sh(['diff', '-rq', new, app]).returncode:
            return f'{app} differs from {new}'
        return '; '.join(install_guard.launch_problems(app, manifest))

    def launchable(app):
        """The one check after the swap (a rename of the verified staged copy): instant, and blind to the owner's files,
        so a save made once the new build is live never fails the install (review 12-08e #1)."""
        return '; '.join(install_guard.launch_problems(app, manifest))

    def in_use():
        """Why a failed swap is left in place: the owner started the new build in the window, or this cannot be checked."""
        try:
            pids = install_guard.running_pids(dest) + [x for s in {old_support, new_support} - {None}
                                                       for x in install_guard.profile_pids(s)]
        except (OSError, RuntimeError) as e:
            return f'cannot check for processes: {e}'
        return pids and f'in use by pids {" ".join(sorted(set(pids)))}'

    def commit():
        # 4. restore copy of what is installed now (APFS clone; kept outside /tmp so the cleaner leaves it), proven equal;
        # a new folder per attempt, so an earlier attempt's recovery copies are never deleted
        os.makedirs(restore_base, exist_ok=True)
        os.mkdir(os.path.dirname(restore))
        if old:
            subprocess.run(['cp', '-cR', dest, restore], check=True)
            if sh(['diff', '-rq', dest, restore]).returncode:
                return 'restore copy differs from the installed app'
            notes.append(f'restore copy codesign rc {sh(["codesign", "--verify", "--deep", "--strict", restore]).returncode}')
            shutil.copy(os.path.join(out, 'install-diff.txt'), restore + '.install-diff.txt')
        # 5a. stage the new app beside the destination and verify it before any user data is touched (disk full fails here)
        subprocess.run(['cp', '-cR', new, staged], check=True)
        why = verify(staged)
        if why:
            return f'staged app verification failed: {why}'
        # 4b. user files still match the 3b snapshot; both support folders copied aside before anything changes them
        install_guard.verify_support_files(old_support, support_hashes)
        # the generations staging reads; publication refuses if either live folder changes after this (review 12-08d #2)
        live = {s: install_guard.snapshot(s) for s in {old_support, new_support} - {None}} if sup_staged else {}
        for s in sorted({x for x in (old_s, new_s) if x}):
            src = support_dir(s)
            if os.path.isdir(src):
                keep = os.path.join(os.path.dirname(restore), f'support-{s}')
                subprocess.run(['cp', '-cR', src, keep], check=True)
                dead = install_guard.pin_links(keep, src)   # a relative DLC link would point elsewhere from here
                if dead:
                    return f'save folder copy {keep}: links reach nothing: {", ".join(dead[:5])}'
                notes.append(f'save folder copy {keep}')
        if sup_staged:
            if os.path.isdir(new_support):
                subprocess.run(['cp', '-pcR', new_support, sup_staged], check=True)   # -p: migration compares mtimes
            else:
                os.makedirs(sup_staged)
        if plan == 'migrate':
            if os.path.isdir(old_support):
                install_guard.migrate_support(old_support, sup_staged)
                notes.append(f'support data migrated {old_s} -> {new_s} (old folder untouched; copy beside the restore copy)')
            install_guard.verify_support_files(sup_staged, support_hashes)
        # 4c. the staged new support folder gets the old app's shader cache when it has none or an older one (newest file
        # time), so the first start after the install does not compile every shader again; a replaced cache is moved
        # aside beside the 4b backup, nothing else in either folder is touched
        if plan == 'migrate':
            src, to = os.path.join(old_support, 'cache', 'shaders'), os.path.join(sup_staged, 'cache', 'shaders')
            why = cache_carry(src, to)
            if why == 'carry':
                install_guard.no_link(sup_staged, to)
            if why == 'carry' and os.path.exists(to):
                aside = os.path.join(os.path.dirname(restore), f'replaced-cache-{new_s}')
                shutil.move(to, aside)
                notes.append(f'older shader cache of {new_s} moved to {aside}')
            if why == 'carry':
                os.makedirs(os.path.dirname(to), exist_ok=True)
                subprocess.run(['cp', '-cR', src, to], check=True)
                notes.append(f'shader cache carried from {old_s} to {new_s}')
            elif why:
                notes.append(f'shader cache not carried: {why}')
        # 6. additive carries into the staged support folder, read from the proven restore copy of the old app; they go
        # live with the app swap, so a failed carry leaves the old app installed and a retry still reads its bundle
        # (review 12-08 #6; review 12-06: never into the live folder before a swap that may be refused or rolled back)
        if sup_staged:
            # 4d. patch/cheat files the old app carried in its bundle and the new one does not move to the player's patches
            # folder (<support>/patches, read by the Guide's Patches / Cheats page), so the owner keeps his cheats
            moved = patch_carry(restore, staged, os.path.join(sup_staged, 'patches'))
            notes.extend(f'patch file carried to {new_s}/patches: {n}' for n in moved)
            # 4d2. BO2 GSC mods the old app shipped move to <support>/mods (the Guide's Mods page)
            if game == 'bo2':
                note = mods_carry(restore, os.path.join(sup_staged, 'mods'))
                if note:
                    notes.append(note)
            # 4e. the shader list the old app shipped joins the new support folder's stored list (union, each record once),
            # so pipelines the old app knew are created at startup even when the new prebuild missed them
            merged = shader_list_union(restore, os.path.join(sup_staged, 'cache', 'shaders', 'shareable'), sup_staged)
            if merged:
                notes.append(merged.replace(sup_staged, new_support))
        # 5b. the owner's files are where they will be published (checked here, never after: a save made once the new
        # build is live is his), last process check, then the rename commit; a failure after the swap puts the old app
        # back unless the game is running, merging what it wrote meanwhile (review 12-08e #1)
        install_guard.verify_support_files(sup_staged or old_support, support_hashes)
        pids = install_guard.running_pids(dest)
        if pids:
            return f'REFUSED: {name} is running immediately before swap (pids {" ".join(pids)})'
        for s in {old_support, new_support} - {None}:
            pids = install_guard.profile_pids(s)
            if pids:
                return f'REFUSED: {s} is in use immediately before swap (pids {" ".join(pids)})'
        if sup_staged:
            # a save made since staging (the old app ran and exited) would be lost by publishing the staged folder
            moved = {s: install_guard.changed(snap, install_guard.snapshot(s)) for s, snap in live.items()}
            moved = {s: c for s, c in moved.items() if c}
            if moved:
                return 'REFUSED: ' + '; '.join(f'{s} changed after staging ({", ".join(c[:5])})' for s, c in moved.items()) \
                    + '; nothing published, run the install again'
            # the staged support folder goes in first and comes back out if the app swap or its verification fails; the
            # live folder it displaces is kept beside the restore copy
            install_guard.atomic_install(sup_staged, new_support,
                                         lambda _: install_guard.atomic_install(staged, dest, launchable, hold=in_use) or '',
                                         keep=os.path.join(os.path.dirname(restore), f'displaced-support-{new_s}')
                                         if os.path.isdir(new_support) else None, hold=in_use,
                                         rolled_back=os.path.join(os.path.dirname(restore), f'rolled-back-support-{new_s}'))
        else:
            install_guard.atomic_install(staged, dest, launchable, hold=in_use)
        return ''

    os.makedirs(dest_dir, exist_ok=True)
    kept = []   # a failed rollback may leave the only copy of a save made while the new build was live in sup_staged
    try:
        with install_guard.install_lock(dest_dir):
            why = commit()
    except install_guard.RollbackFailed as e:
        kept.append(e)
        return out_line('FAIL', 'install', game, f'{e} (restore copy {restore}) | ' + '; '.join(notes), out, out)
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as e:
        why = f'install aborted, installed app untouched: {e}'
    finally:
        for x in (staged, sup_staged):   # ours alone (pid-named); after a commit or a rollback the support one is gone
            if x and not kept:
                shutil.rmtree(x, ignore_errors=True)
    if why:
        return out_line('FAIL', 'install', game, f'{why} | ' + '; '.join(notes) + f' | restore: {restore}', out, out)
    # 6. nothing stray beside the installed app
    stray = install_guard.leftovers(dest) + [n for n in os.listdir(dest_dir) if 'previous' in n.lower() and game_word(game) in n.lower()]
    return out_line('FAIL' if stray else 'PASS', 'install', game,
                    f'{dest} verified (staged copy: codesign, identical to new, launchable, user files unchanged; launchable after the swap) leftovers {stray or "none"} | '
                    + '; '.join(notes) + f' | restore: {restore}', out, out)


def overlaps(a, b):
    return a == b or a.startswith(b.rstrip('/') + '/') or b.startswith(a.rstrip('/') + '/')


def newest_mtime(path):
    times = [os.path.getmtime(os.path.join(d, f)) for d, _, fs in os.walk(path) for f in fs]
    return max(times, default=0)


def valid_shader_cache(path):
    """Validate the carried shader-set pair and every prebuild index before accepting any cached data."""
    try:
        sys.path.insert(0, os.path.abspath(os.path.join(HERE, '..', '..', 'src')))
        from metal360 import prebuild
        root = pathlib.Path(path)
        sets = prebuild._set_files(root) or prebuild._set_files(root / 'shareable')
        if not sets:
            return False, 'shader set pair missing or incomplete'
        bad = prebuild.check_set(sets)   # known headers and whole records: a cut-short record hides what follows it
        if bad:
            return False, f'shader set malformed: {bad}'
        indexes = glob.glob(os.path.join(path, '**', 'index.tsv'), recursive=True)
        for index in indexes:
            base = os.path.dirname(index)
            # parsed like ShaderPrebuild::LoadIndex: 'shader\t<file>\t<vs|ps>\t<entry>', 'archive\t<name>\t<file>',
            # anything else (size lines, blanks) ignored; at least one shader or archive entry
            entries = 0
            for line in pathlib.Path(index).read_text(errors='replace').splitlines():
                fields = line.split('\t')
                artifact = fields[1] if fields[0] == 'shader' and len(fields) >= 4 else fields[2] if fields[0] == 'archive' and len(fields) >= 3 else None
                if artifact is None:
                    continue
                if not os.path.isfile(os.path.join(base, artifact)):
                    return False, 'shader prebuild index references missing artifact'
                entries += 1
            if not entries:
                return False, 'shader prebuild index malformed'
            version_tag = os.path.basename(base)
            if not version_tag or not os.listdir(base):
                return False, 'shader prebuild ABI/version directory inconsistent'
    except (OSError, ValueError, ImportError):
        return False, 'shader cache validation failed'
    return True, ''


def cache_carry(src, to):
    """'carry' when src's shader cache should replace to's (to missing, empty or older), else a reason or ''."""
    if not os.path.isdir(src):
        return ''
    valid, why = valid_shader_cache(src)
    if not valid:
        return f'no carry: {why}'
    if os.path.exists(to) and newest_mtime(to) >= newest_mtime(src):
        return f'{to} is as new as the old app\'s'
    return 'carry'


def patch_carry(old_app, new_app, to):
    """Copies Contents/Resources/patches/*.patch.toml of old_app that new_app does not bundle into to (never
    overwrites a file already there). Returns the names copied."""
    rel = os.path.join('Contents', 'Resources', 'patches')
    old, new = os.path.join(old_app, rel), os.path.join(new_app, rel)
    names = sorted(n for n in (os.listdir(old) if os.path.isdir(old) else []) if n.endswith('.patch.toml'))
    moved = []
    for n in names:
        if os.path.exists(os.path.join(new, n)) or os.path.lexists(os.path.join(to, n)):
            continue
        install_guard.no_link(os.path.dirname(to), os.path.join(to, n))   # to is <staged support>/patches
        os.makedirs(to, exist_ok=True)
        shutil.copy2(os.path.join(old, n), os.path.join(to, n))
        moved.append(n)
    return moved


def mods_carry(old_app, to):
    """One-time migration of legacy bundle-local GSC mods into persistent support storage."""
    marker = os.path.join(to, '.bundle-mods-migrated')
    if os.path.exists(marker):
        return ''
    install_guard.no_link(os.path.dirname(to), marker)   # to is <staged support>/mods
    old = os.path.join(old_app, 'Contents', 'MacOS', 'scripts')
    if os.path.isdir(old):
        os.makedirs(to, exist_ok=True)
        for name in os.listdir(old):
            src, dst = os.path.join(old, name), os.path.join(to, name)
            if os.path.lexists(dst):
                continue
            if os.path.isdir(src):
                shutil.copytree(src, dst)
            elif os.path.isfile(src):
                shutil.copy2(src, dst)
    os.makedirs(to, exist_ok=True)
    with open(marker, 'w', encoding='utf-8') as f:
        f.write('Migrated once from the previous bundle-local scripts folder.\n')
    return f'legacy mods migration recorded at {to}'


def _prebuild():
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'src'))
    from metal360 import prebuild
    return prebuild


def shader_seed_loss(new, old, storage):
    """{'shader-seed-records': why} when a shader set the old app ships (any supported folder) is neither contained,
    record for record, in the new app's shipped set nor addable by install step 4e to the stored set in storage (same
    title and format). storage is None when no carry runs (fresh profile): then only containment keeps a set. The
    manifests allow losing the old seed folders on exactly that assumption (review 12-08)."""
    prebuild = _prebuild()
    shipped = prebuild._set_files(prebuild.set_dir(pathlib.Path(new)))
    dirs = prebuild.app_set_dirs(pathlib.Path(old))
    good = [d for d in dirs if valid_shader_cache(str(d))[0]]
    bad = [f'{os.path.relpath(d, old)} (not a valid set)' for d in dirs if d not in good]
    # what step 4e merges into: the stored set, or the first valid old set when storage has none
    ref = storage and (prebuild._set_files(pathlib.Path(storage)) or (prebuild._set_files(good[0]) if good else None))
    for d in good:
        files = prebuild._set_files(d)
        if shipped and prebuild.same_format(files, shipped) and prebuild.contains(shipped, files):
            continue
        if not (ref and prebuild.same_format(files, ref)):
            bad.append(f'{os.path.relpath(d, old)} (not in the new app\'s set, ' +
                       ('other title or format than the stored set)' if ref else 'and no carry runs: fresh profile or no support folder)'))
    return {'shader-seed-records': 'old shipped shader set kept nowhere: ' + ', '.join(bad)} if bad else {}


def shader_list_union(old_app, storage, root=None):
    """Adds every shader set old_app ships to the stored set in storage (copies the first when storage has none) and
    proves each is contained in the result. root: the staged folder storage is in; no symlink below it is written
    through. Returns a note, or '' when the old app ships no set."""
    prebuild = _prebuild()
    dirs = prebuild.app_set_dirs(pathlib.Path(old_app))
    if not dirs:
        return ''
    notes, use = [], []
    for d in dirs:
        valid, why = valid_shader_cache(str(d))
        if not valid:
            notes.append(f'shader list {os.path.relpath(d, old_app)} not carried: no carry: {why}')
            continue
        use.append(d)
    ref = prebuild._set_files(pathlib.Path(storage)) or (prebuild._set_files(use[0]) if use else None)
    left = [d for d in use if not prebuild.same_format(prebuild._set_files(d), ref)]
    notes += [f'shader list {os.path.relpath(d, old_app)} not carried: other title or format than {storage}' for d in left]
    use = [d for d in use if d not in left]
    if use:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            merged = prebuild.merge_sets([pathlib.Path(storage), *use], pathlib.Path(tmp))
            for f in merged:   # storage is in the staged support folder: it goes live whole, with the app swap
                if root:
                    install_guard.no_link(root, os.path.join(storage, f.name))
            os.makedirs(storage, exist_ok=True)
            for f in merged:
                shutil.copy2(f, os.path.join(storage, f.name))
        stored = prebuild._set_files(pathlib.Path(storage))
        lost = [d for d in use if not (stored and prebuild.contains(stored, prebuild._set_files(d)))]
        if lost:
            raise ValueError(f'shader list union lost records of {", ".join(os.path.relpath(d, old_app) for d in lost)}')
        notes.append(f'shader list of the replaced app ({", ".join(os.path.relpath(d, old_app) for d in use)}) added to {storage}')
    return '; '.join(notes)


def game_word(game):
    return {'bo2': 'bo2', 'nfsmw': 'most wanted', 'fh1': 'forza', 'nfshp': 'hot pursuit', 'bo1': 'black ops',
            'nfsmw2012': 'most wanted 2012', 'halo3': 'halo 3', 'gears': 'gears of war', 'ac1': "assassin's creed",
            'fallout3': 'fallout 3', 'me2': 'mass effect 2'}[game]


def g_clone_prepare(a):
    """Prepare or reuse a persistent APFS clone keyed by build fingerprint."""
    if not a.app or not a.dest:
        sys.exit('gate: clone-prepare requires --app SRC.app --dest CLONE.app')
    try:
        res = fast_test.prepare_persistent_clone(a.app, a.dest)
    except (OSError, ValueError, plistlib.InvalidFileException) as e:
        return out_line('FAIL', 'clone-prepare', 'app', str(e), a.dest, a.out)
    action = 'reused' if res['reused'] else 'created'
    facts = f'{action} fp={res["fingerprint"]} warmed={res["warmed"]}'
    return out_line('PASS', 'clone-prepare', 'app', facts, res['clone_app'], a.out)


def g_dylib_swap(a):
    """Swap freshly built librex*.dylib files into a persistent clone and re-sign ad-hoc."""
    if not a.app or not a.sdk_build:
        sys.exit('gate: dylib-swap requires --app CLONE.app --sdk-build DIR')
    try:
        res = fast_test.swap_engine_dylibs(a.app, a.sdk_build, dry_run=bool(a.dry_run))
    except (OSError, RuntimeError, ValueError) as e:
        return out_line('FAIL', 'dylib-swap', 'app', str(e), a.app, a.out)
    names = ','.join(item['name'] for item in res['swapped'])
    mode = 'dry-run' if res['dry_run'] else 'swapped'
    facts = f'{mode} {len(res["swapped"])} dylib(s) ({names}) sha={res["engine_sha"][:12]}'
    return out_line('PASS', 'dylib-swap', 'app', facts, res['meta_path'], a.out)


def g_savepoints(a):
    """Manage golden (forced=0) savepoints: `gate.py savepoints list|register|get ...`."""
    root = os.path.expanduser(getattr(a, 'savepoints_dir', None) or SAVEPOINTS_DIR)
    pos = list(a.game or ())
    if not pos or pos[0] not in ('list', 'register', 'get'):
        sys.exit('gate: savepoints requires subcommand: list [GAME] | register GAME [SCENE FILE] | get GAME [SCENE]')
    action = pos[0]
    rest = pos[1:]
    if action == 'list':
        game = rest[0] if rest else None
        try:
            entries = fast_test.list_savepoint_fixtures(root, game=game)
        except ValueError as e:
            return out_line('FAIL', 'savepoints', game or 'all', str(e), root, a.out)
        for item in entries:
            print(f"{item.get('game')}\t{item.get('scene')}\t{item.get('build_fingerprint')}\t{item.get('engine_sha', 'unknown')}\t{item.get('savepoint')}", flush=True)
        return out_line('PASS', 'savepoints', game or 'all', f'listed {len(entries)} golden savepoint(s)', root, a.out)

    if not rest:
        sys.exit(f'gate: savepoints {action} requires GAME')
    game = rest[0]
    scene = getattr(a, 'scene', None) or (rest[1] if len(rest) >= 2 else None)
    if not scene:
        sys.exit(f'gate: savepoints {action} requires --scene NAME (or positional SCENE)')
    app = a.app or (installed_app(game) if game in GAMES else None)
    if not app or not os.path.isdir(app):
        return out_line('FAIL', 'savepoints', game, f'app not found for fingerprint: {app}', root, a.out)
    fp = install_guard.fingerprint(app)

    if action == 'register':
        src = getattr(a, 'file', None) or (rest[2] if len(rest) >= 3 else None)
        if not src:
            sys.exit('gate: savepoints register requires --file FILE.rexsp (or positional FILE)')
        try:
            dst = fast_test.register_savepoint_fixture(
                root, game, fp, scene, src, engine_sha=getattr(a, 'engine_sha', None) or 'unknown', forced=0
            )
        except (OSError, ValueError) as e:
            return out_line('FAIL', 'savepoints', game, str(e), root, a.out)
        return out_line('PASS', 'savepoints', game, f'registered scene={scene} fp={fp}', str(dst), a.out)

    # action == 'get'
    try:
        found = fast_test.find_matching_savepoint(
            root, game, fp, scene, engine_sha=getattr(a, 'engine_sha', None)
        )
    except ValueError as e:
        return out_line('FAIL', 'savepoints', game, str(e), root, a.out)
    if found is None:
        return out_line('FAIL', 'savepoints', game, f'no golden savepoint for scene={scene} fp={fp}', root, a.out)
    return out_line('PASS', 'savepoints', game, f'found scene={scene} fp={fp}', str(found), a.out)


# ----------------------------------------------------------------------------------------------- cli
def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--every', type=int, help='shot gate: one look every N s from --at to --until')
    p.add_argument('--until', type=int, default=240)
    p.add_argument('--max-black', type=int, default=10, help='shot timeline: longest black stretch allowed (s)')
    p.add_argument('gate', choices=['cache', 'fh1seed', 'carsel', 'check', 'boot', 'shot', 'drive', 'guide', 'all', 'open', 'set', 'speed', 'seed', 'install', 'speedrun', 'save', 'load', 'replay', 'play', 'dylib-swap', 'clone-prepare', 'savepoints'])
    p.add_argument('game', nargs='*')
    p.add_argument('--replay-tool', help='engine replay-gate executable (external trace store/config stays outside this repo)')
    p.add_argument('--only', help='replay trace selection, passed to replay-gate')
    p.add_argument('--app', help='app to test (default: the installed one); for install: the NEW app')
    p.add_argument('--identity', help='named package app identity to resolve (e.g. owner)')
    p.add_argument('--sdk-build', dest='sdk_build', help='dylib-swap: engine SDK build directory containing librex*.dylib')
    p.add_argument('--out')
    p.add_argument('--runs', action='append', default=[], help='install: more run dirs whose gate records count (default: the gates runs dir)')
    p.add_argument('--route')
    p.add_argument('--steps', type=os.path.abspath, help='play: a .steps file')
    p.add_argument('--reps', type=int, default=1, help='play: N fresh boots in one runq job')
    p.add_argument('--job-timeout', type=int, dest='job_timeout', help='runq job timeout in seconds (default per gate x reps)')
    p.add_argument('--at', type=float, help='shot/guide: guest seconds to run before looking')
    p.add_argument('--ff', type=float, default=0, help='guest time scale until the scene (2 is safe for routes); 0 = off')
    p.add_argument('--secs', type=float, default=45)
    p.add_argument('--ready-timeout', type=float, default=240, dest='ready_timeout')
    p.add_argument('--kinds-from', dest='kinds_from', help='kinds.txt of an earlier run: report new warning/error kinds')
    p.add_argument('--env', action='append', default=[])
    p.add_argument('--load-file', help='load gate: prove a fresh launch of this save point instead of save + in-place load')
    p.add_argument('--savepoint', help='golden savepoint scene name or .rexsp path to load at launch (sets REX_KERNEL_LOAD_SAVEPOINT)')
    p.add_argument('--savepoints-dir', dest='savepoints_dir', help='golden savepoints registry root (default: METAL360_SAVEPOINTS_DIR or ~/Games/Xbox360/bo2-build/savepoints)')
    p.add_argument('--clone', help='persistent clone directory or .app path (reuses or prepares clone; preserves dylib-swapped clones when --app is omitted)')
    p.add_argument('--scene', help='savepoints register/get: golden scene name (e.g. town4, freeroam)')
    p.add_argument('--file', help='savepoints register: source .rexsp file path')
    p.add_argument('--engine-sha', dest='engine_sha', help='savepoints register/get: engine git SHA metadata')
    p.add_argument('--headless-open', action='store_true', help='open: verify the Finder-style launch and quit off-screen')
    p.add_argument('--visible', action='store_true', help='allow a visible game window (sets REX_UI_WINDOW_MODE=normal instead of default hidden)')
    p.add_argument('--cpu-tier', dest='cpu_tier', help='per-process Apple Silicon CPU core tier: normal (default, P-cores), utility, or e-core (E-cores via taskpolicy -c); falls back to METAL360_CPU_TIER')
    p.add_argument('--no-seed', action='store_true', help='do not clone the owner profile into the run')
    p.add_argument('--a-seed-cache', dest='a_seed_cache', help='speed: side A starts with a clone of this cache/shaders folder')
    p.add_argument('--b-seed-cache', dest='b_seed_cache', help='speed: side B starts with a clone of this cache/shaders folder (a cold install that carried a cache, or a warm-up run)')
    p.add_argument('--seed-cache', dest='seed_cache', help=argparse.SUPPRESS)
    p.add_argument('--class', dest='klass', default='harness')
    p.add_argument('--solo', action='store_true', help='run as a runq solo job (other games frozen, Low Power)')
    p.add_argument('--now', action='store_true', help='run inline instead of through runq (debugging only)')
    p.add_argument('--inner', action='store_true', help=argparse.SUPPRESS)
    p.add_argument('--sub', help=argparse.SUPPRESS)   # all: the boot,guide,drive result dirs
    p.add_argument('--a'), p.add_argument('--b'), p.add_argument('--pairs', type=int, default=3), p.add_argument('--no-control-cache', action='store_true')
    p.add_argument('--repo'), p.add_argument('--head', default='HEAD'), p.add_argument('--integration', default='origin/main')
    p.add_argument('--allow-loss', action='append', default=[], dest='allow_loss', help='install: loss ids (from the diff) that are intended, comma-separated or repeated'), p.add_argument('--dest'), p.add_argument('--restore-dir', dest='restore_dir'), p.add_argument('--dry-run', action='store_true'), p.add_argument('--migrate-support', action='store_true', help='install: copy old support data into a changed support folder (refuses to overwrite newer data; both folders copied beside the restore copy first)')
    argv = sys.argv[1:]
    inner = '--inner' in argv
    if inner:
        argv.remove('--inner')
    a = p.parse_args(argv)
    if a.reps < 1:
        p.error('--reps must be at least 1')
    if a.reps != 1 and a.gate not in ('play', 'load'):
        p.error('--reps is only supported by the play and load gates')
    if a.job_timeout is not None and a.job_timeout < 1:
        p.error('--job-timeout must be at least 1')
    if a.gate == 'play' and not a.steps:
        p.error('play requires --steps FILE')
    if (a.every is not None and a.every <= 0) or a.max_black < 0:
        p.error('--every and --max-black take a positive number of seconds')
    try:
        a.cpu_tier = fast_test.resolve_cpu_tier(a.cpu_tier)
    except ValueError as e:
        p.error(str(e))
    global TESTED_APP, TESTED_BUILD, TESTED_CPU_TIER
    TESTED_CPU_TIER = a.cpu_tier
    TESTED_APP = os.path.abspath(a.app) if a.app and a.gate not in ('install', 'dylib-swap', 'clone-prepare', 'savepoints') else None
    # Hash the build before the game runs: files the run writes into the bundle made every run a "different build".
    TESTED_BUILD = _build_of(a.game) if TESTED_APP else None
    try:   # runq tests a per-job clone it edits; the build is the source app the job was given
        src = json.load(open(os.path.join(os.environ['RUNQ_OUT'], 'job.json'))).get('app') if os.environ.get('RUNQ_OUT') else None
        if src and os.path.isdir(src):
            TESTED_BUILD = install_guard.fingerprint(src)
    except (OSError, ValueError):
        pass
    if a.gate == 'open' and a.secs == 45:
        a.secs = 25
    if a.gate == 'set':
        a.games, a.game = a.game, None
        return g_set(a)
    if a.gate == 'replay':
        return g_replay(a)
    if a.gate == 'clone-prepare':
        return g_clone_prepare(a)
    if a.gate == 'dylib-swap':
        return g_dylib_swap(a)
    if a.gate == 'savepoints':
        return g_savepoints(a)
    if len(a.game) != 1 or a.game[0] not in GAMES:
        sys.exit(f'gate: GAME must be one of {" ".join(GAMES)}')
    a.game = a.game[0]
    if a.gate == 'speed':
        return g_speed(a)
    if a.gate == 'install':
        return g_install(a)
    if a.gate == 'play' and not os.path.isfile(a.steps):
        p.error(f'play step file does not exist: {a.steps}')
    if a.gate == 'check':
        return g_check(a)
    if a.gate == 'all':
        return all_inner(a) if inner else g_all(a)
    if inner:
        return run_inner(a)
    if a.gate == 'seed':
        return g_seed(a)
    return queue_gate(a)


if __name__ == '__main__':
    sys.exit(main())
