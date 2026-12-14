# SPDX-License-Identifier: 0BSD
"""CPU-frugal save-state-first test helpers for Metal360 gates.

Provides four offline building blocks used by gate.py and developer workflows:
  1. pick_free_port_offset: probes UDP bind availability on the engine's System Link port blocks.
  2. PersistentClone / prepare_persistent_clone: reuses one APFS app clone per build fingerprint.
  3. swap_engine_dylibs: swaps freshly built librex*.dylib files into a persistent clone and re-signs ad-hoc.
  4. Golden save-state registry: stores and validates one canonical .rexsp per (game, build_fingerprint, scene).
"""

from __future__ import annotations

import contextlib
import datetime
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
from typing import Callable, Optional, Sequence

import install_guard

_HARNESS_DIR = Path(__file__).resolve().parents[1]
if str(_HARNESS_DIR) not in sys.path:
    sys.path.insert(0, str(_HARNESS_DIR))
import process_guard  # noqa: E402

_SYSTEM_PREFIXES = ('/usr/lib/', '/System/', '/Library/Apple/')
_LOADER_RPATH = '@loader_path'
_FRAMEWORKS_RPATH = '@executable_path/../Frameworks'
_MACHO_MAGICS = (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xbe\xba\xfe\xca')

# Host UDP ports the engine binds relative to REX_NET_SYSTEM_PORT_OFFSET (rexglue-sdk src/xam/system_link.{h,cpp}):
#   solo process (no REX_INSTANCE): guest 3074 -> offset + 16, guest ports 1..1023 -> offset + port % 16,
#     i.e. offset + 0..16; the engine accepts an offset in 1024..65535-16.
#   numbered copies (REX_INSTANCE 0..15): copy i's 3074 block at offset + 16*i and its 1..1023 block at
#     offset + 16*16 + 16*i + 0..15, i.e. offset + 0 .. offset + 2*16*16 - 1; offset accepted in 1024..65535-512.
PORTS_PER_INSTANCE = 16
MAX_INSTANCES = 16
SOLO_PORTS = tuple(range(PORTS_PER_INSTANCE + 1))
MIN_PORT_OFFSET = 1024
FALLBACK_PORT_OFFSET = 50000
CLONE_META_FILENAME = '.metal360-clone.json'
DYLIB_SWAP_META_FILENAME = '.metal360-dylib-swap.json'
_SAFE_TOKEN_RE = re.compile(r'^[A-Za-z0-9._-]+$')
CPU_TIERS = ('normal', 'utility', 'e-core')
_CPU_TIER_QOS = {
    'normal': None,
    'utility': 'utility',
    'e-core': 'background',
}
TASKPOLICY_BIN = '/usr/bin/taskpolicy'
QUIET_FLAG_DEFAULT = '~/.config/metal360/quiet'


def is_quiet_mode(
    env: Optional[dict[str, str]] = None,
    flag_path: Optional[str | os.PathLike[str]] = None,
) -> bool:
    """True when METAL360_QUIET=1 or ~/.config/metal360/quiet exists, unless METAL360_QUIET=0."""
    environ = os.environ if env is None else env
    override = environ.get('METAL360_QUIET')
    if override == '0':
        return False
    if override == '1':
        return True
    flag = Path(flag_path) if flag_path is not None else Path(
        os.path.expanduser(environ.get('METAL360_QUIET_FILE') or QUIET_FLAG_DEFAULT)
    )
    return flag.exists()


def resolve_cpu_tier(
    cli_tier: Optional[str] = None,
    env: Optional[dict[str, str]] = None,
    flag_path: Optional[str | os.PathLike[str]] = None,
) -> str:
    """Resolve and validate the CPU core tier from CLI flag, METAL360_CPU_TIER env, or quiet-mode default."""
    if cli_tier is not None and str(cli_tier).strip() != '':
        raw = str(cli_tier).strip().lower()
    else:
        environ = os.environ if env is None else env
        env_tier = (environ.get('METAL360_CPU_TIER') or '').strip().lower()
        if env_tier:
            raw = env_tier
        elif is_quiet_mode(env=environ, flag_path=flag_path):
            raw = 'e-core'
        else:
            raw = 'normal'
    if raw not in _CPU_TIER_QOS:
        raise ValueError(f"invalid cpu tier {raw!r}; expected one of: {', '.join(CPU_TIERS)}")
    return raw


def wrap_cpu_tier(
    cmd: Sequence[str],
    cpu_tier: Optional[str] = None,
    *,
    env: Optional[dict[str, str]] = None,
    taskpolicy: str = TASKPOLICY_BIN,
) -> list[str]:
    """Prefix cmd with macOS `taskpolicy -c <qos>` for per-process core-tier pinning (CPU QoS only, never -b)."""
    tier = resolve_cpu_tier(cpu_tier, env=env)
    qos = _CPU_TIER_QOS[tier]
    cmd_list = [str(part) for part in cmd]
    if qos is None:
        return cmd_list
    return [taskpolicy, '-c', qos] + cmd_list


def _utc_now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def _write_json_atomic(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f'.{path.name}.tmp.{os.getpid()}')
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + '\n', encoding='utf-8')
    os.replace(tmp, path)


def engine_udp_ports(instances: int = 0) -> tuple[int, ...]:
    """Ports (relative to REX_NET_SYSTEM_PORT_OFFSET) the engine may bind: solo (instances=0) or N numbered copies."""
    if instances <= 0:
        return SOLO_PORTS
    n = min(int(instances), MAX_INSTANCES)
    link = range(0, PORTS_PER_INSTANCE * n)
    privileged_base = PORTS_PER_INSTANCE * MAX_INSTANCES
    privileged = range(privileged_base, privileged_base + PORTS_PER_INSTANCE * n)
    return tuple(link) + tuple(privileged)


def _max_engine_offset(instances: int) -> int:
    span = PORTS_PER_INSTANCE if instances <= 0 else 2 * PORTS_PER_INSTANCE * MAX_INSTANCES
    return 65535 - span


def pick_free_port_offset(
    start: int = 30000,
    step: int = 1000,
    max_tries: int = 30,
    ports: Optional[Sequence[int]] = None,
    bind_host: str = '0.0.0.0',
    instances: int = 0,
    fallback: Optional[int] = FALLBACK_PORT_OFFSET,
) -> int:
    """Return a REX_NET_SYSTEM_PORT_OFFSET whose engine UDP ports (see engine_udp_ports) all bind right now.

    Only offsets the engine itself accepts are tried. When none is free, return `fallback` (a warning goes to
    stderr) so a gate never dies on an uncaught error; pass fallback=None to get a RuntimeError instead.
    """
    if step <= 0:
        raise ValueError('step must be positive')
    if max_tries < 1:
        raise ValueError('max_tries must be at least 1')
    rel_ports = tuple(ports) if ports is not None else engine_udp_ports(instances)
    max_rel = max(rel_ports) if rel_ports else 0
    max_offset = min(_max_engine_offset(instances), 65535 - max_rel)

    for attempt in range(max_tries):
        offset = start + attempt * step
        if offset < MIN_PORT_OFFSET or offset > max_offset:
            break
        with contextlib.ExitStack() as stack:
            free = True
            for rel in rel_ports:
                sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                try:
                    sock.bind((bind_host, offset + rel))
                except OSError:
                    free = False
                    break
            if free:
                return offset
    msg = f'no free UDP port offset found (start={start}, step={step}, max_tries={max_tries}, instances={instances})'
    if fallback is None:
        raise RuntimeError(msg)
    print(f'fast_test: WARNING {msg}; falling back to offset {fallback}', file=sys.stderr)
    return fallback


def _clone_tree(src: Path, dst: Path) -> None:
    """Clone src directory to dst using APFS copy-on-write (cp -cR), falling back to shutil.copytree."""
    res = subprocess.run(['cp', '-cR', str(src), str(dst)], capture_output=True, text=True)
    if res.returncode != 0:
        if dst.exists():
            shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(src, dst, symlinks=True)


class PersistentClone:
    """Maintains ONE reusable APFS clone per app build fingerprint to avoid per-run XProtect scans."""

    def __init__(
        self,
        src_app: str | os.PathLike[str],
        clone_dir: str | os.PathLike[str],
        fingerprint_fn: Optional[Callable[[str], str]] = None,
    ) -> None:
        self.src_app = Path(os.path.abspath(os.path.expanduser(str(src_app))))
        raw_dest = Path(os.path.abspath(os.path.expanduser(str(clone_dir))))
        if raw_dest.name.endswith('.app'):
            self.clone_app = raw_dest
            self.meta_path = raw_dest.parent / CLONE_META_FILENAME
        else:
            self.clone_app = raw_dest / self.src_app.name
            self.meta_path = raw_dest / CLONE_META_FILENAME
        self._fingerprint_fn = fingerprint_fn or install_guard.fingerprint

    def read_metadata(self) -> Optional[dict]:
        if not self.meta_path.is_file():
            return None
        try:
            data = json.loads(self.meta_path.read_text(encoding='utf-8'))
            return data if isinstance(data, dict) else None
        except (OSError, ValueError):
            return None

    def _swap_meta_path(self) -> Path:
        return self.clone_app.parent / DYLIB_SWAP_META_FILENAME

    def _has_dylib_swap(self) -> bool:
        swap_path = self._swap_meta_path()
        if not swap_path.is_file():
            return False
        try:
            data = json.loads(swap_path.read_text(encoding='utf-8'))
            return isinstance(data, dict) and data.get('clone_app') == str(self.clone_app)
        except (OSError, ValueError):
            return True

    def prepare(self) -> dict:
        if not self.src_app.is_dir():
            raise FileNotFoundError(f'source app bundle does not exist: {self.src_app}')
        fp = self._fingerprint_fn(str(self.src_app))
        existing = self.read_metadata()
        can_reuse = (
            bool(existing)
            and self.clone_app.is_dir()
            and existing.get('fingerprint') == fp
            and existing.get('clone_app') == str(self.clone_app)
            and not existing.get('swapped')
            and not self._has_dylib_swap()
        )
        if can_reuse:
            try:
                clone_fp = self._fingerprint_fn(str(self.clone_app))
            except OSError:
                clone_fp = None
            can_reuse = clone_fp == fp
        if can_reuse:
            return {
                'clone_app': str(self.clone_app),
                'source_app': str(self.src_app),
                'fingerprint': fp,
                'created_at': existing.get('created_at', ''),
                'warmed': bool(existing.get('warmed', False)),
                'reused': True,
                'meta_path': str(self.meta_path),
            }

        self.clone_app.parent.mkdir(parents=True, exist_ok=True)
        staging = self.clone_app.with_name(f'.{self.clone_app.name}.staging.{os.getpid()}')
        if staging.exists():
            shutil.rmtree(staging)
        try:
            _clone_tree(self.src_app, staging)
            if self.clone_app.exists():
                shutil.rmtree(self.clone_app)
            os.replace(staging, self.clone_app)
        except BaseException:
            if staging.exists():
                shutil.rmtree(staging, ignore_errors=True)
            raise

        if self._has_dylib_swap():
            try:
                self._swap_meta_path().unlink()
            except OSError:
                pass

        meta = {
            'clone_app': str(self.clone_app),
            'source_app': str(self.src_app),
            'fingerprint': fp,
            'created_at': _utc_now_iso(),
            'warmed': False,
            'swapped': False,
        }
        _write_json_atomic(self.meta_path, meta)
        return {**meta, 'reused': False, 'meta_path': str(self.meta_path)}

    def mark_warmed(self) -> dict:
        existing = self.read_metadata()
        if not existing:
            raise FileNotFoundError(f'clone metadata missing: {self.meta_path}')
        existing['warmed'] = True
        existing['warmed_at'] = _utc_now_iso()
        _write_json_atomic(self.meta_path, existing)
        return existing


def prepare_persistent_clone(
    src_app: str | os.PathLike[str],
    clone_dir: str | os.PathLike[str],
    fingerprint_fn: Optional[Callable[[str], str]] = None,
) -> dict:
    """Prepare or reuse a persistent APFS clone for src_app under clone_dir."""
    return PersistentClone(src_app, clone_dir, fingerprint_fn=fingerprint_fn).prepare()


def _detect_engine_sha(sdk_build_dir: Path) -> str:
    """Resolve the git HEAD SHA of the engine repo associated with sdk_build_dir, or 'unknown'."""
    candidates = [sdk_build_dir]
    cmake_cache = sdk_build_dir / 'CMakeCache.txt'
    if cmake_cache.is_file():
        try:
            for line in cmake_cache.read_text(encoding='utf-8', errors='replace').splitlines():
                if line.startswith('CMAKE_HOME_DIRECTORY:INTERNAL='):
                    candidates.insert(0, Path(line.split('=', 1)[1].strip()))
                    break
        except OSError:
            pass
    for repo in candidates:
        if not repo.is_dir():
            continue
        res = subprocess.run(
            ['git', '-C', str(repo), 'rev-parse', 'HEAD'],
            capture_output=True,
            text=True,
        )
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    return 'unknown'


def _discover_engine_dylibs(sdk_build_dir: Path) -> list[Path]:
    """Find built librex*.dylib files in sdk_build_dir, deduplicated by filename (newest mtime wins)."""
    by_name: dict[str, Path] = {}
    for p in sorted(sdk_build_dir.rglob('librex*.dylib')):
        if not p.is_file() or p.is_symlink():
            continue
        prev = by_name.get(p.name)
        if prev is None or p.stat().st_mtime > prev.stat().st_mtime:
            by_name[p.name] = p
    return [by_name[name] for name in sorted(by_name)]


def _existing_bundle_dylibs(clone_app: Path) -> dict[str, Path]:
    """Return {filename: dst_path} for librex*.dylib files already present in clone_app."""
    existing: dict[str, Path] = {}
    for sub in ('Frameworks', 'MacOS'):
        d = clone_app / 'Contents' / sub
        if not d.is_dir():
            continue
        for p in sorted(d.glob('librex*.dylib')):
            if p.is_file() and not p.is_symlink() and p.name not in existing:
                existing[p.name] = p
    return existing


def _is_macho(path: Path) -> bool:
    try:
        with open(path, 'rb') as f:
            return f.read(4) in _MACHO_MAGICS
    except OSError:
        return False


def _fix_dylib_macho(path: Path, in_frameworks: bool, dylib_name: Optional[str] = None) -> None:
    """Rewrite a swapped Mach-O dylib's install name, dependencies, and rpaths like metal360/bundle.py."""
    name = dylib_name or path.name
    otool_l = subprocess.run(['otool', '-L', str(path)], capture_output=True, text=True)
    if otool_l.returncode != 0:
        raise RuntimeError(f'otool -L failed for {path}: {(otool_l.stderr or otool_l.stdout).strip()}')
    dep_lines = [l.strip().split(' (')[0] for l in otool_l.stdout.splitlines()[1:]]
    if dep_lines:
        dep_lines = dep_lines[1:]  # skip the dylib's own install name
    for dep in dep_lines:
        if dep.startswith(_SYSTEM_PREFIXES) or dep.startswith('@rpath/'):
            continue
        base = Path(dep).name
        subprocess.run(['install_name_tool', '-change', dep, f'@rpath/{base}', str(path)],
                       capture_output=True, text=True)

    otool_cmds = subprocess.run(['otool', '-l', str(path)], capture_output=True, text=True)
    if otool_cmds.returncode == 0:
        lines = otool_cmds.stdout.splitlines()
        for i, line in enumerate(lines):
            if line.strip() == 'cmd LC_RPATH' and i + 2 < len(lines):
                m = re.search(r'path (.+) \(offset', lines[i + 2])
                if m:
                    subprocess.run(['install_name_tool', '-delete_rpath', m.group(1), str(path)],
                                   capture_output=True, text=True)

    wanted_rpaths = [_LOADER_RPATH] if in_frameworks else [_LOADER_RPATH, _FRAMEWORKS_RPATH]
    for rpath in wanted_rpaths:
        subprocess.run(['install_name_tool', '-add_rpath', rpath, str(path)],
                       capture_output=True, text=True)
    subprocess.run(['install_name_tool', '-id', f'@rpath/{name}', str(path)],
                   capture_output=True, text=True)


def swap_engine_dylibs(
    clone_app: str | os.PathLike[str],
    sdk_build_dir: str | os.PathLike[str],
    dry_run: bool = False,
    codesign_runner: Optional[Callable[[list[str]], subprocess.CompletedProcess]] = None,
    running_pids_fn: Optional[Callable[[str | os.PathLike[str]], set[int]]] = None,
    macho_fixer: Optional[Callable[[Path, bool, str], None]] = None,
) -> dict:
    """Swap freshly built librex*.dylib files that already exist in clone_app and re-sign ad-hoc.

    Refuses if clone_app is currently running, copies atomically via temp file + os.replace,
    rewrites Mach-O rpaths/install names, and marks clone metadata as swapped.
    """
    app_path = Path(os.path.abspath(os.path.expanduser(str(clone_app))))
    build_path = Path(os.path.abspath(os.path.expanduser(str(sdk_build_dir))))
    if not app_path.is_dir():
        raise FileNotFoundError(f'clone app bundle does not exist: {app_path}')
    if not build_path.is_dir():
        raise FileNotFoundError(f'SDK build directory does not exist: {build_path}')

    pid_checker = running_pids_fn or process_guard.app_processes
    running = pid_checker(str(app_path))
    if running:
        pids_str = ','.join(str(p) for p in sorted(running))
        raise RuntimeError(f'refusing to swap dylibs while clone app is running (pids={pids_str}): {app_path}')

    dylibs = _discover_engine_dylibs(build_path)
    if not dylibs:
        raise FileNotFoundError(f'no librex*.dylib files found in {build_path}')

    bundle_dylibs = _existing_bundle_dylibs(app_path)
    plan = []
    for src in dylibs:
        dst = bundle_dylibs.get(src.name)
        if dst is None:
            continue
        plan.append({'name': src.name, 'src': str(src), 'dst': str(dst)})
    if not plan:
        raise FileNotFoundError(
            f'no built librex*.dylib from {build_path} matches existing bundle dylibs in {app_path}'
        )

    engine_sha = _detect_engine_sha(build_path)
    timestamp = _utc_now_iso()
    meta_path = app_path.parent / DYLIB_SWAP_META_FILENAME

    if dry_run:
        return {
            'dry_run': True,
            'clone_app': str(app_path),
            'sdk_build_dir': str(build_path),
            'engine_sha': engine_sha,
            'timestamp': timestamp,
            'swapped': plan,
            'codesigned': False,
            'meta_path': str(meta_path),
        }

    runner = codesign_runner or (lambda cmd: subprocess.run(cmd, capture_output=True, text=True))

    for item in plan:
        dst = Path(item['dst'])
        in_frameworks = dst.parent.name == 'Frameworks'
        tmp = dst.with_name(f'.{dst.name}.swap.{os.getpid()}')
        try:
            shutil.copy2(item['src'], tmp)
            if macho_fixer is not None:
                macho_fixer(tmp, in_frameworks, dst.name)
            elif _is_macho(tmp):
                _fix_dylib_macho(tmp, in_frameworks, dylib_name=dst.name)
            os.replace(tmp, dst)
        except BaseException:
            if tmp.exists():
                try:
                    tmp.unlink()
                except OSError:
                    pass
            raise
        res = runner(['codesign', '--force', '--sign', '-', str(dst)])
        if res.returncode != 0:
            raise RuntimeError(f'codesign failed for {dst}: {(res.stderr or res.stdout).strip()}')

    bundle_res = runner(['codesign', '--force', '--sign', '-', str(app_path)])
    if bundle_res.returncode != 0:
        raise RuntimeError(
            f'codesign failed for {app_path}: {(bundle_res.stderr or bundle_res.stdout).strip()}'
        )

    record = {
        'clone_app': str(app_path),
        'sdk_build_dir': str(build_path),
        'engine_sha': engine_sha,
        'timestamp': timestamp,
        'swapped': plan,
    }
    _write_json_atomic(meta_path, record)

    # Mark persistent clone metadata as swapped so PersistentClone.prepare() never reports it as unmodified "reused".
    clone_meta_path = app_path.parent / CLONE_META_FILENAME
    if clone_meta_path.is_file():
        try:
            clone_meta = json.loads(clone_meta_path.read_text(encoding='utf-8'))
            if isinstance(clone_meta, dict) and clone_meta.get('clone_app') == str(app_path):
                clone_meta['swapped'] = True
                clone_meta['swapped_engine_sha'] = engine_sha
                clone_meta['swapped_at'] = timestamp
                _write_json_atomic(clone_meta_path, clone_meta)
        except (OSError, ValueError):
            pass

    return {
        **record,
        'dry_run': False,
        'codesigned': True,
        'meta_path': str(meta_path),
    }


def _validate_token(label: str, value: str) -> str:
    if not value or not _SAFE_TOKEN_RE.match(value) or value in ('.', '..'):
        raise ValueError(f'invalid {label}: {value!r}')
    return value


def savepoint_fixture_path(
    root: str | os.PathLike[str],
    game: str,
    fingerprint: str,
    scene: str,
) -> Path:
    """Canonical .rexsp path for one golden save state per (game, build_fingerprint, scene)."""
    g = _validate_token('game', game)
    fp = _validate_token('fingerprint', fingerprint)
    sc = _validate_token('scene', scene)
    return Path(os.path.abspath(os.path.expanduser(str(root)))) / g / f'{sc}-{fp}.rexsp'


def savepoint_meta_path(rexsp_path: str | os.PathLike[str]) -> Path:
    """Sidecar .json metadata path for a golden savepoint .rexsp file."""
    return Path(rexsp_path).with_suffix('.json')


def register_savepoint_fixture(
    root: str | os.PathLike[str],
    game: str,
    fingerprint: str,
    scene: str,
    src_rexsp: str | os.PathLike[str],
    engine_sha: str = 'unknown',
    forced: int = 0,
    captured_at: Optional[str] = None,
) -> Path:
    """Store one canonical golden .rexsp and its sidecar metadata .json (requires forced == 0)."""
    if forced != 0:
        raise ValueError(f'refusing to register non-golden savepoint with forced={forced}')
    src = Path(os.path.abspath(os.path.expanduser(str(src_rexsp))))
    if not src.is_file():
        raise FileNotFoundError(f'savepoint file does not exist: {src}')
    dst = savepoint_fixture_path(root, game, fingerprint, scene)
    dst.parent.mkdir(parents=True, exist_ok=True)
    if src != dst:
        shutil.copy2(src, dst)
    meta = {
        'game': game,
        'scene': scene,
        'build_fingerprint': fingerprint,
        'engine_sha': engine_sha,
        'captured_at': captured_at or _utc_now_iso(),
        'forced': 0,
        'savepoint': str(dst),
    }
    _write_json_atomic(savepoint_meta_path(dst), meta)
    return dst


def find_matching_savepoint(
    root: str | os.PathLike[str],
    game: str,
    fingerprint: str,
    scene: str,
    engine_sha: Optional[str] = None,
) -> Optional[Path]:
    """Return the canonical .rexsp path if it exists and matches exact fingerprint, forced==0, and optional engine_sha."""
    dst = savepoint_fixture_path(root, game, fingerprint, scene)
    meta_file = savepoint_meta_path(dst)
    if not dst.is_file() or not meta_file.is_file():
        return None
    try:
        meta = json.loads(meta_file.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    if not isinstance(meta, dict):
        return None
    if meta.get('game') != game or meta.get('scene') != scene:
        return None
    if meta.get('build_fingerprint') != fingerprint:
        return None
    if meta.get('forced') != 0:
        return None
    if engine_sha is not None and meta.get('engine_sha') != engine_sha:
        return None
    return dst


def list_savepoint_fixtures(
    root: str | os.PathLike[str],
    game: Optional[str] = None,
) -> list[dict]:
    """List valid golden (forced==0) savepoint fixtures registered under root (optionally filtered by game)."""
    base = Path(os.path.abspath(os.path.expanduser(str(root))))
    if not base.is_dir():
        return []
    game_dirs = [base / _validate_token('game', game)] if game else sorted(p for p in base.iterdir() if p.is_dir())
    entries: list[dict] = []
    for gdir in game_dirs:
        if not gdir.is_dir():
            continue
        for meta_file in sorted(gdir.glob('*.json')):
            try:
                meta = json.loads(meta_file.read_text(encoding='utf-8'))
            except (OSError, ValueError):
                continue
            if not isinstance(meta, dict) or meta.get('forced') != 0:
                continue
            sp_path = Path(meta.get('savepoint') or meta_file.with_suffix('.rexsp'))
            if not sp_path.is_file():
                continue
            entries.append(meta)
    return entries


def resolve_savepoint(
    spec: str | os.PathLike[str],
    *,
    root: str | os.PathLike[str],
    game: Optional[str] = None,
    fingerprint: Optional[str] = None,
    engine_sha: Optional[str] = None,
) -> Path:
    """Resolve a savepoint path or registered scene name for (game, fingerprint)."""
    raw = os.path.expanduser(str(spec))
    candidate = Path(raw)
    if candidate.is_file():
        return Path(os.path.abspath(raw))
    if os.sep in raw or raw.endswith(('.rexsp', '.sp')):
        raise FileNotFoundError(f'savepoint file does not exist: {raw}')
    if not game or not fingerprint:
        raise FileNotFoundError(
            f'cannot resolve golden savepoint name {spec!r} without game and build fingerprint'
        )
    found = find_matching_savepoint(root, game, fingerprint, str(spec), engine_sha=engine_sha)
    if found is None:
        raise FileNotFoundError(
            f'no matching golden savepoint for game={game} scene={spec!r} fingerprint={fingerprint} in {root}'
        )
    return found


def is_swapped_clone(clone_path: str | os.PathLike[str]) -> Optional[Path]:
    """If clone_path (a .app or parent dir) holds a dylib-swapped persistent clone, return its .app path."""
    raw = Path(os.path.abspath(os.path.expanduser(str(clone_path))))
    meta_path = (raw.parent if raw.name.endswith('.app') else raw) / DYLIB_SWAP_META_FILENAME
    if not meta_path.is_file():
        return None
    try:
        meta = json.loads(meta_path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    if not isinstance(meta, dict):
        return None
    app_str = meta.get('clone_app')
    if not app_str:
        return None
    app = Path(app_str)
    if raw.name.endswith('.app') and app != raw:
        return None
    return app if app.is_dir() else None
