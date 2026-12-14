#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Boot gate: launch one built game for a fixed time, scripted, muted and minimized, then decide pass or fail.

  boot_gate.py (--app PATH.app | --exe PATH) --route FILE.route [--out DIR] [--data DIR]
               [--pads sdk|game] [--port-offset N] [--baseline perf.tsv] [--strict] [--keep-running]

Exit codes: 0 pass, 1 regression, 2 setup error, 3 crash / ended early / no frames or perf log, 77 skipped.
Specification: harness/spec/boot-gate.md. Standard library only.
"""
import argparse
import datetime
import glob
import os
import plistlib
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROUTES_DIR = os.path.join(HERE, 'routes')
PERF_SUMMARY = os.path.join(HERE, 'perf_summary.py')
PORT_OFFSETS = list(range(50000, 63001, 1000))
REPORT_DIR = os.path.expanduser('~/Library/Logs/DiagnosticReports')
FAKE_SKIP_MARKER = '# harness-fake: skip'
ROUTE_KEYS = {'duration_s', 'allow_relaunch', 'PLACEHOLDER'}
SCRIPT_KEY = 'HID_VIRTUAL_PAD_SCRIPT'


class SetupError(Exception):
    pass


# ---------------------------------------------------------------- route parsing

class Route:
    def __init__(self):
        self.duration_s = 60.0
        self.allow_relaunch = False
        self.placeholder = False
        self.env = {}          # REX_* exported in every mode
        self.pad_env = {}      # PAD*/BUTTONS* lines, exported only in game pads mode
        self.has_script = False  # route contains input script lines


def _truthy(v):
    return v.strip().lower() in ('true', '1', 'yes', 'on')


def parse_route(text):
    r = Route()
    for raw in text.splitlines():
        line = raw.split('#', 1)[0].strip()
        if not line or '=' not in line:
            continue
        key, value = (s.strip() for s in line.split('=', 1))
        if not key:
            continue
        if key == 'duration_s':
            try:
                r.duration_s = float(value)
            except ValueError:
                raise SetupError(f'bad duration_s: {value!r}')
            if r.duration_s <= 0:
                raise SetupError(f'bad duration_s: {value!r}')
        elif key == 'allow_relaunch':
            r.allow_relaunch = _truthy(value)
        elif key == 'PLACEHOLDER':
            r.placeholder = _truthy(value)
        elif key == SCRIPT_KEY:
            r.has_script = True
        elif key.startswith('PAD') or key.startswith('BUTTONS'):
            r.has_script = True
            r.pad_env[key if key.startswith('REX_') else 'REX_' + key] = value
        elif key.startswith('REX_'):
            r.env[key] = value
        elif key == key.upper() and key not in ROUTE_KEYS:
            r.env['REX_' + key] = value
    return r


def load_route(arg):
    path = arg
    if os.sep not in arg and '/' not in arg and not os.path.exists(arg):
        name = arg[:-6] if arg.endswith('.route') else arg
        path = os.path.join(ROUTES_DIR, name + '.route')
    if not os.path.isfile(path):
        raise SetupError(f'route not found: {arg}')
    try:
        with open(path, encoding='utf-8') as f:
            text = f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise SetupError(f'route unreadable: {path}: {e}')
    return os.path.abspath(path), parse_route(text)


# ---------------------------------------------------------------- environment

def build_env(base, route, route_path, out, offset, pads):
    env = dict(base)
    env.update(route.env)
    if pads == 'game':
        env.update(route.pad_env)
        env.pop('REX_HID_VIRTUAL_PAD_SCRIPT', None)
    else:
        for k in route.pad_env:
            env.pop(k, None)
        if route.has_script:
            env['REX_HID_VIRTUAL_PAD_SCRIPT'] = route_path
        else:
            env.pop('REX_HID_VIRTUAL_PAD_SCRIPT', None)
    env.update({
        'REX_LOG_LEVEL': 'info',
        'REX_AUDIO_MUTE': 'true',
        'REX_WINDOW_START_MINIMIZED': 'true', 'REX_UI_SDL_START_MINIMIZED': 'true', 'REX_UI_FULLSCREEN': 'false',
        'REX_PERF_LOG': os.path.join(out, 'perf.tsv'),
        'REX_EXIT_ON_ERROR': 'true',
        'REX_NET_SYSTEM_PORT_OFFSET': str(offset),
        'SDL_WINDOW_ACTIVATE_WHEN_SHOWN': '0',
        'SDL_WINDOW_ACTIVATE_WHEN_RAISED': '0',
        'SDL_HINT_MAC_BACKGROUND_APP': '1',
        'METAL360_SUPPORT_DIR': os.path.join(out, 'support'),
        'METAL360_LOG_DIR': os.path.join(out, 'logs'),
    })
    return env


# ---------------------------------------------------------------- ports

def udp_port_free(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.bind(('0.0.0.0', port))
        return True
    except OSError:
        return False
    finally:
        s.close()


def find_free_port_offset(is_free=None, offsets=None):
    """Lowest offset whose UDP ports offset+1000 and offset+1001 are both free, or None."""
    is_free = is_free or udp_port_free
    for off in (offsets if offsets is not None else PORT_OFFSETS):
        if is_free(off + 1000) and is_free(off + 1001):
            return off
    return None


# ---------------------------------------------------------------- executable

def resolve_exe(app, exe):
    if bool(app) == bool(exe):
        raise SetupError('exactly one of --app / --exe is required')
    if exe:
        path = os.path.abspath(exe)
    else:
        plist = os.path.join(app, 'Contents', 'Info.plist')
        try:
            with open(plist, 'rb') as f:
                name = plistlib.load(f)['CFBundleExecutable']
        except (OSError, KeyError, ValueError, plistlib.InvalidFileException) as e:
            raise SetupError(f'cannot read CFBundleExecutable from {plist}: {e}')
        path = os.path.abspath(os.path.join(app, 'Contents', 'MacOS', name))
    if not os.path.isfile(path):
        raise SetupError(f'executable not found: {path}')
    return path


def is_fake_skip(path):
    try:
        with open(path, 'rb') as f:
            head = f.read(4096).decode('utf-8', 'replace')
    except OSError:
        return False
    return any(l.strip() == FAKE_SKIP_MARKER for l in head.splitlines())


def host_is_macos():
    return sys.platform == 'darwin'


# ---------------------------------------------------------------- process control

def kill_leftovers(exe):
    """SIGTERM, 2 s wait, SIGKILL for every process whose command line is exactly this executable."""
    try:
        out = subprocess.run(['ps', '-axo', 'pid=,args='], capture_output=True, text=True).stdout
    except OSError:
        return []
    pids = []
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        pid, args = int(parts[0]), parts[1]
        if pid != os.getpid() and (args == exe or args.startswith(exe + ' ')):
            pids.append(pid)
    for pid in pids:
        _signal(pid, signal.SIGTERM)
    if pids:
        time.sleep(2)
    for pid in pids:
        _signal(pid, signal.SIGKILL)
    return pids


def _signal(pid, sig):
    try:
        os.kill(pid, sig)
    except OSError:
        pass


def _killpg(proc, sig):
    try:
        os.killpg(proc.pid, sig)
    except OSError:
        pass


def stop_process(proc):
    _killpg(proc, signal.SIGTERM)
    try:
        proc.wait(10)
    except subprocess.TimeoutExpired:
        _killpg(proc, signal.SIGKILL)
        proc.wait()


def count_log_lines(out, text):
    logs = newest_logs(out)
    if not logs:
        return 0
    try:
        with open(logs[0], encoding='utf-8', errors='replace') as f:
            return sum(1 for l in f if text in l)
    except OSError:
        return 0


def newest_logs(out):
    logs = glob.glob(os.path.join(out, 'logs', '*.log'))
    return sorted(logs, key=os.path.getmtime, reverse=True)


def run_game(cmd, env, out, duration_s, keep_running, sleep=time.sleep, now=time.monotonic):
    """-> dict(crashed, reason, ended_by_log, end_on_log_missing, launch_time)"""
    launch_wall = time.time()
    with open(os.path.join(out, 'launch_time.txt'), 'w') as f:
        f.write(f'{launch_wall:.3f}\n')
    res = {'crashed': False, 'reason': '', 'ended_by_log': False, 'end_on_log_missing': False,
           'launch_time': launch_wall}
    stdout = open(os.path.join(out, 'stdout.txt'), 'wb')
    try:
        proc = subprocess.Popen(cmd, env=env, stdout=stdout, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, start_new_session=True)
    except OSError as e:
        stdout.close()
        res.update(crashed=True, reason=f'could not launch: {e}')
        return res
    end_text = env.get('END_ON_LOG')
    end_count = int(env.get('END_ON_LOG_COUNT', '1') or 1)
    grace = float(env.get('END_ON_LOG_GRACE_S', env.get('END_GRACE_S', '2')) or 2)
    start = now()
    ended_early = False
    while True:
        elapsed = now() - start
        remaining = duration_s - elapsed
        if remaining <= 0:
            break
        try:
            proc.wait(min(1.0, remaining))
        except subprocess.TimeoutExpired:
            pass
        elapsed = now() - start
        if proc.poll() is not None:
            if elapsed < duration_s - 5:
                ended_early = True
            break
        if end_text and count_log_lines(out, end_text) >= end_count:
            res['ended_by_log'] = True
            sleep(grace)
            break
    if end_text and not res['ended_by_log'] and count_log_lines(out, end_text) >= end_count:
        res['ended_by_log'] = True
    if end_text and not res['ended_by_log']:
        res['end_on_log_missing'] = True
    status = proc.poll()
    if status is None and not keep_running:
        stop_process(proc)
        status = None  # stopped by the gate: not a crash
    stdout.close()
    if status is not None:
        if ended_early:
            res.update(crashed=True, reason=f'ended early (status {status})')
        elif status < 0:
            res.update(crashed=True, reason=f'killed by signal {-status}')
        elif status != 0:
            res.update(crashed=True, reason=f'exit status {status}')
    return res


def scan_crash_reports(exe, launch_time, out, report_dir=None):
    report_dir = report_dir or REPORT_DIR
    base = os.path.basename(exe)
    found = []
    try:
        names = os.listdir(report_dir)
    except OSError:
        return found
    for n in names:
        p = os.path.join(report_dir, n)
        try:
            if base in n and os.path.isfile(p) and os.path.getmtime(p) > launch_time:
                shutil.copy2(p, out)
                found.append(n)
        except OSError:
            pass
    return found


def collect_artifacts(exe_dir, out):
    logs = newest_logs(out)
    game_log = os.path.join(out, 'game.log')
    if logs:
        shutil.copyfile(logs[0], game_log)
    else:
        open(game_log, 'w').close()
    dest = os.path.join(out, 'captures')
    pngs = 0
    for src in (os.path.join(exe_dir, 'captures'), os.path.join(out, 'logs', 'captures')):
        if os.path.isdir(src):
            shutil.copytree(src, dest, dirs_exist_ok=True)
    if os.path.isdir(dest):
        for _, _, files in os.walk(dest):
            pngs += sum(1 for f in files if f.lower().endswith('.png'))
    return game_log, pngs


# ---------------------------------------------------------------- log checks

def check_log(lines, allow_relaunch=False, strict=False):
    """-> (failures, known_defect_count)"""
    fails = []
    if not allow_relaunch and any('[relaunch] restarting' in l for l in lines):
        fails.append('relaunch: game restarted itself ([relaunch] restarting)')
    for pat in ('unregistered function', 'MISMATCH', 'lost wake'):
        n = sum(1 for l in lines if pat in l and 'mismatches 0' not in l)
        if n:
            fails.append(f'{n} line(s) matching "{pat}"')
    sig = 0
    for l in lines:
        if 'Window closing' in l or 'Title terminated' in l:
            break
        if 'signal delivery failed' in l:
            sig += 1
    if sig:
        fails.append(f'{sig} "signal delivery failed" line(s) before shutdown')
    prim = sum(1 for l in lines if 'does not support disabling primitive restart' in l)
    if prim > 1:
        fails.append(f'{prim} "does not support disabling primitive restart" lines (max 1)')
    known = sum(1 for l in lines if 'not in the library' in l)
    if known and strict:
        fails.append(f'{known} known-defect line(s) "not in the library" (--strict)')
    return fails, known


def decide_exit(crashed=False, no_perf=False, perf_rc=0, log_failed=False, required_missing=False):
    """Precedence: 3 (crash, no perf log, perf_summary error) over 1 (regression) over 0."""
    if crashed or no_perf or perf_rc == 2:
        return 3
    if log_failed or perf_rc == 1 or required_missing:
        return 1
    return 0


def run_perf_summary(perf, out, baseline):
    cmd = [sys.executable, '-I', PERF_SUMMARY, perf, '--json', os.path.join(out, 'summary.json')]
    if baseline:
        cmd += ['--baseline', baseline]
    p = subprocess.run(cmd, capture_output=True, text=True)
    text = p.stdout + (p.stderr or '')
    with open(os.path.join(out, 'summary.txt'), 'w') as f:
        f.write(text)
    return p.returncode, text


# ---------------------------------------------------------------- main

def build_parser():
    ap = argparse.ArgumentParser(prog='boot_gate.py', description=__doc__.split('\n')[0])
    ap.add_argument('--app')
    ap.add_argument('--exe')
    ap.add_argument('--route', required=True)
    ap.add_argument('--out')
    ap.add_argument('--data')
    ap.add_argument('--pads', choices=('sdk', 'game'), default='sdk')
    ap.add_argument('--port-offset', type=int)
    ap.add_argument('--baseline')
    ap.add_argument('--strict', action='store_true')
    ap.add_argument('--keep-running', action='store_true')
    ap.add_argument('--game-arg', action='append', default=[], help='extra game argument; {out} is the output dir')
    return ap


def finish(code, out):
    print(f'result: exit {code}  ({out})')
    return code


def main(argv=None):
    argv = sys.argv[1:] if argv is None else list(argv)
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as e:
        return e.code if isinstance(e.code, int) else 2
    out = args.out
    try:
        exe = resolve_exe(args.app, args.exe)
        route_path, route = load_route(args.route)
        if not out:
            stamp = datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
            name = os.path.basename(route_path)
            name = name[:-6] if name.endswith('.route') else name
            out = os.path.join(tempfile.gettempdir(), 'metal360-boot-gate', f'{name}-{stamp}')
        out = os.path.abspath(out)
        offset = args.port_offset
        if offset is None:
            offset = find_free_port_offset()
            if offset is None:
                raise SetupError('no free port offset in 50000..63000')
        os.makedirs(os.path.join(out, 'support'), exist_ok=True)
        os.makedirs(os.path.join(out, 'logs'), exist_ok=True)
    except SetupError as e:
        print(f'error: {e}', file=sys.stderr)
        return finish(2, out or '-')
    except OSError as e:
        print(f'error: {e}', file=sys.stderr)
        return finish(2, out or '-')

    if not host_is_macos() or is_fake_skip(exe):
        print('skipped: not a macOS host or fake game marked skip')
        return finish(77, out)

    if route.placeholder:
        print('note: route is a PLACEHOLDER, the input script is empty')
    env = build_env(os.environ, route, route_path, out, offset, args.pads)
    cmd = [exe]
    if args.exe:
        if args.data:
            cmd += [f'--game_data_root={os.path.join(args.data, "game")}',
                    f'--update_data_root={os.path.join(args.data, "update")}']
        cmd += [f'--user_data_root={os.path.join(out, "support")}',
                f'--log_file={os.path.join(out, "logs", "game.log")}']

    cmd += [g.replace('{out}', out) for g in args.game_arg]

    exe_dir = os.path.dirname(exe)
    kill_leftovers(exe)
    shutil.rmtree(os.path.join(exe_dir, 'captures'), ignore_errors=True)
    res = run_game(cmd, env, out, route.duration_s, args.keep_running)

    crashed = res['crashed']
    if crashed:
        print(f'FAIL: crash: {res["reason"]}')
    reports = scan_crash_reports(exe, res['launch_time'], out)
    if reports:
        crashed = True
        print(f'FAIL: crash report(s): {", ".join(reports)}')

    game_log, pngs = collect_artifacts(exe_dir, out)
    print(f'captures: {pngs} PNG')
    with open(game_log, encoding='utf-8', errors='replace') as f:
        lines = f.read().splitlines()
    fails, known = check_log(lines, route.allow_relaunch, args.strict)
    for m in fails:
        print(f'FAIL: {m}')
    print(f'known defects ("not in the library"): {known}')
    required_missing = res['end_on_log_missing']
    if required_missing:
        print(f'FAIL: required pattern never appeared in the log: {env.get("END_ON_LOG")}')

    perf = os.path.join(out, 'perf.tsv')
    if not os.path.isfile(perf):   # games that only write the SDK's own CSV
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import perf_csv
        src = perf_csv.newest_csv([os.path.join(exe_dir, 'logs'), os.path.join(out, 'logs'), exe_dir], res['launch_time'])
        if src and perf_csv.convert(src, perf, os.path.basename(args.route)):
            print(f'perf log converted from {os.path.basename(src)}')
    perf_rc, no_perf = 0, False
    if os.path.isfile(perf):
        perf_rc, text = run_perf_summary(perf, out, args.baseline)
        print(text, end='' if text.endswith('\n') else '\n')
    else:
        no_perf = True
        text = 'no perf log was produced\n'
        print(text, end='')
        with open(os.path.join(out, 'summary.txt'), 'w') as f:
            f.write(text)
    sj = os.path.join(out, 'summary.json')
    if not os.path.exists(sj):
        with open(sj, 'w') as f:
            f.write('{}\n')
    return finish(decide_exit(crashed, no_perf, perf_rc, bool(fails), required_missing), out)


if __name__ == '__main__':
    sys.exit(main())
