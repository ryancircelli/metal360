#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Safely sync metal360's canonical runq clients into the installed queue spool.

Dry-run by default. Run with --apply only after the manager confirms that no solo or
live game job is running. This tool never restarts the queue daemon.
"""
from __future__ import annotations

import argparse
import base64
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'tools' / 'dev' / 'runq-home'
SYNC_FILES = ('runq', 'runq_live.py', 'live_session.py', 'boot_test.sh')
BACKUP_SUFFIX = '.pre-metal360-runq-home'
JOURNAL_NAME = '.metal360-runq-sync-journal.json'


def sha256(path: Path) -> str | None:
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return None


def load_json(path: Path, default):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default


def refuse_protected_markers(source: Path, target: Path) -> str | None:
    required = {
        'runq': ('force-low-power', 'power_mode_hands_off'),
        'live_session.py': ('REX_HID_SCRIPT_FILE',),
    }
    for name, markers in required.items():
        src = (source / name).read_text(errors='replace')
        installed_path = target / name
        installed = installed_path.read_text(errors='replace') if installed_path.is_file() else ''
        for marker in markers:
            if marker not in src:
                return f'{name} is missing protected marker {marker}'
            if marker in installed and marker not in src:
                return f'{name} would remove installed protected marker {marker}'
    return None


def plan_sync(source: Path, target: Path, baseline_path: Path, state_path: Path):
    baseline = load_json(baseline_path, {}).get('files', {})
    state = load_json(state_path, {}).get('files', {})
    reason = refuse_protected_markers(source, target)
    if reason:
        raise ValueError(f'sync refused: {reason}')
    copies = []
    for name in SYNC_FILES:
        src, dst = source / name, target / name
        if not src.is_file():
            raise ValueError(f'sync refused: missing source file {src}')
        current, wanted = sha256(dst), sha256(src)
        if current and current != wanted:
            expected = state.get(name) or baseline.get(name)
            if current != expected:
                raise ValueError(f'sync refused: installed {name} has edits not in repo/last sync '
                                 f'(installed {current}, expected {expected or "no approved baseline"})')
        copies.append((name, src, dst, current, wanted))
    buildq = target / 'buildq'
    buildq_backup = buildq.with_name(buildq.name + BACKUP_SUFFIX)
    if (buildq.exists() or buildq.is_symlink()) and not (buildq.is_symlink() and os.readlink(buildq) == 'runq'):
        if buildq_backup.exists():
            raise ValueError(f'sync refused: buildq is not the runq symlink and its backup already exists: {buildq_backup}')
    return copies


def atomic_copy(source: Path, target: Path):
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(prefix=f'.{target.name}.', dir=target.parent)
    os.close(fd)
    temp = Path(temp_name)
    try:
        shutil.copy2(source, temp)
        os.replace(temp, target)
    finally:
        temp.unlink(missing_ok=True)


def atomic_write(target: Path, data: bytes):
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(prefix=f'.{target.name}.', dir=target.parent)
    os.close(fd)
    temp = Path(temp_name)
    try:
        temp.write_bytes(data)
        os.replace(temp, target)
    finally:
        temp.unlink(missing_ok=True)


def encode_previous(path: Path):
    if not path.exists() and not path.is_symlink():
        return None
    if path.is_symlink():
        return {'symlink': os.readlink(path)}
    if path.is_file():
        return {'bytes': base64.b64encode(path.read_bytes()).decode('ascii'),
                'mode': path.stat().st_mode & 0o7777}
    raise ValueError(f'sync refused: cannot journal non-file path {path}')


def restore_previous(path: Path, previous):
    if previous is None:
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink(missing_ok=True)
        return
    if 'symlink' in previous:
        fd, temp_name = tempfile.mkstemp(prefix=f'.{path.name}.restore.', dir=path.parent)
        os.close(fd)
        temp = Path(temp_name)
        temp.unlink()
        try:
            temp.symlink_to(previous['symlink'])
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, temp_name = tempfile.mkstemp(prefix=f'.{path.name}.restore.', dir=path.parent)
        temp = Path(temp_name)
        try:
            with os.fdopen(fd, 'wb') as f:
                f.write(base64.b64decode(previous['bytes']))
                f.flush()
                os.fsync(f.fileno())
            os.chmod(temp, int(previous.get('mode', 0o600)))
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


def recover_interrupted_sync(target: Path, state_path: Path):
    journal_path = target.parent / JOURNAL_NAME
    if not journal_path.exists():
        return
    journal = json.loads(journal_path.read_text())
    if journal.get('version') != 2:
        # Legacy journals do not distinguish an unrecorded buildq backup from
        # an explicitly absent one, and omit the executable modes. Refuse
        # before changing any path rather than guessing or deleting data.
        raise ValueError(f'cannot safely recover legacy runq sync journal: {journal_path}')
    for name, previous in journal['files'].items():
        restore_previous(target / name, previous)
    restore_previous(target / 'buildq', journal['buildq'])
    restore_previous(target / ('buildq' + BACKUP_SUFFIX), journal.get('buildq_backup'))
    restore_previous(state_path, journal['state'])
    journal_path.unlink()


def sync(source: Path, target: Path, baseline_path: Path, state_path: Path, apply: bool):
    target.parent.mkdir(parents=True, exist_ok=True)
    lock_path = target.parent / '.metal360-runq-sync.lock'
    with lock_path.open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        recover_interrupted_sync(target, state_path)
        copies = plan_sync(source, target, baseline_path, state_path)
        for name, src, dst, current, wanted in copies:
            action = 'current' if current == wanted else ('would sync' if not apply else 'sync')
            print(f'{action}: {name} {current or "missing"} -> {wanted}')
        if not apply:
            print('dry run only; pass --apply to write (no daemon restart)')
            return

        buildq = target / 'buildq'
        journal_path = target.parent / JOURNAL_NAME
        journal = {
            'version': 2,
            'files': {name: encode_previous(dst) for name, _, dst, _, _ in copies},
            'buildq': encode_previous(buildq),
            'buildq_backup': encode_previous(buildq.with_name(buildq.name + BACKUP_SUFFIX)),
            'state': encode_previous(state_path),
        }
        atomic_write(journal_path, json.dumps(journal, sort_keys=True).encode() + b'\n')
        try:
            for _, src, dst, current, _ in copies:
                if dst.exists() and current != sha256(src):
                    backup = dst.with_name(dst.name + BACKUP_SUFFIX)
                    if not backup.exists():
                        shutil.copy2(dst, backup)
                atomic_copy(src, dst)
            # buildq is a symlink to runq, never a second copy of the scheduler.
            if buildq.is_symlink() and os.readlink(buildq) == 'runq':
                pass
            elif buildq.exists() or buildq.is_symlink():
                backup = buildq.with_name(buildq.name + BACKUP_SUFFIX)
                os.replace(buildq, backup)
                buildq.symlink_to('runq')
            else:
                buildq.symlink_to('runq')
            receipt_obj = {'files': {n: h for n, _, _, _, h in copies},
                           'repo_root': str(source.parent.parent.parent.resolve())}
            receipt = json.dumps(receipt_obj, indent=2).encode() + b'\n'
            atomic_write(state_path, receipt)
            check_env = dict(os.environ, RUNQ_SPOOL=str(target.parent))
            check = subprocess.run([sys.executable, '-I', str(target / 'live_session.py'), '--check-harness-import'],
                                   capture_output=True, text=True, env=check_env)
            if check.returncode:
                detail = (check.stderr or check.stdout).strip()
                raise ValueError(f'sync applied but installed live_session harness import failed: {detail}')
            print(check.stdout.strip())
            journal_path.unlink()
        except BaseException:
            recover_interrupted_sync(target, state_path)
            raise
        print(f'installed copies backed up with {BACKUP_SUFFIX}; buildq -> runq')
        print('queue daemon was not restarted')

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--dest', type=Path, default=Path(os.path.expanduser('~/Games/Xbox360/bo2-build/runq/bin')),
                    help='installed queue bin directory (defaults to the shared spool)')
    ap.add_argument('--source', type=Path, default=SOURCE, help='canonical source directory')
    ap.add_argument('--apply', action='store_true', help='write after validation; otherwise show the planned sync')
    ap.add_argument('--baseline', type=Path, default=SOURCE / 'install-baseline.json')
    ap.add_argument('--state', type=Path, help='last-sync receipt path (default: spool/.metal360-runq-sync.json)')
    args = ap.parse_args()
    state = args.state or args.dest.parent / '.metal360-runq-sync.json'
    try:
        sync(args.source.resolve(), args.dest.expanduser().resolve(), args.baseline.resolve(), state.expanduser(), args.apply)
    except (OSError, ValueError) as exc:
        raise SystemExit(str(exc))


if __name__ == '__main__':
    main()
