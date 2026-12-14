# SPDX-License-Identifier: 0BSD
"""Install guard: what an install would LOSE, and which gates must have passed on this exact build.

Used by gate.py install. Pure functions over app bundles (no game, no runq), so tests use fake bundles.
Incident 2026-11-26: a merge wave replaced Black Ops.app (bo1 + bo1_mp) with a build holding only bo1; nobody noticed for 31 h.
"""
import glob
import fnmatch, hashlib, json, os, plistlib, contextlib, fcntl, re, shutil

MANIFEST_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'games')
BUNDLE_MODES = ('diff', 'disposable')


def bundle_mode(manifest):
    """Return the manifest's bundle_mode ('diff' by default, or 'disposable').

    In 'disposable' mode all user state (saves, patches, mods, shader caches) lives outside the .app bundle,
    so install validation checks codesign, exact-build gates, and manifest-required files without diffing
    against the previous .app or requiring [allow_loss] lists."""
    mode = (manifest or {}).get('bundle_mode', 'diff')
    if mode not in BUNDLE_MODES:
        raise ValueError(f'unsupported bundle_mode {mode!r}; expected one of {", ".join(BUNDLE_MODES)}')
    return mode


def _files(app):
    """{relative path under Contents: abspath} for every file/symlink; Info.plist and the signature are compared separately."""
    out = {}
    base = os.path.join(app, 'Contents')
    for root, _, names in os.walk(base):
        for n in names:
            p = os.path.join(root, n)
            rel = os.path.relpath(p, base)
            if rel != 'Info.plist' and not rel.startswith('_CodeSignature'):
                out[rel] = p
    return out


def _dirs(app):
    """Directories at depth <= 2 under Contents (Resources/runtime, Resources/data, Frameworks/x ...) except the signature."""
    base = os.path.join(app, 'Contents')
    out = set()
    for d1 in os.listdir(base):
        p1 = os.path.join(base, d1)
        if os.path.isdir(p1) and d1 != '_CodeSignature':
            out.add(d1)
            out.update(f'{d1}/{d2}' for d2 in os.listdir(p1) if os.path.isdir(os.path.join(p1, d2)))
    return out


def _plist(app):
    with open(os.path.join(app, 'Contents', 'Info.plist'), 'rb') as f:
        return plistlib.load(f)


def required_paths(game, games_dir=MANIFEST_DIR):
    """The manifest's required_paths without tomllib (the inner gate may run on python 3.9): its one-line string array.
    A test checks this agrees with tomllib for every manifest."""
    try:
        text = open(os.path.join(games_dir, game, 'install_manifest.toml')).read()
    except OSError:
        return []
    m = re.search(r'^required_paths\s*=\s*(\[.*?\])', text, re.M)
    return json.loads(m[1]) if m else []


def fingerprint(app):
    """Content hash of what the gates run and prove: Contents/MacOS, Resources/runtime, the shipped shader set (the seed
    gate), the game's manifest required_paths (ME2's disc data), linked folders followed, plus the bundle id and
    save-folder name: the identity of a build, stable across copies. A repack that only changes Info.plist identity is
    a different build (other saves); so is one with other shader-set files or game data (review 12-08e #10)."""
    h = hashlib.sha256()
    info = _plist(app)
    for k in ('CFBundleIdentifier', 'Metal360SupportName'):
        h.update(f'{k}={info.get(k, "")}'.encode() + b'\0')
    game = info.get('Metal360Game')
    subs = ['MacOS', 'Resources/runtime', 'Resources/shader_seed', 'Resources/shader_prebuild']
    subs += required_paths(game) if isinstance(game, str) and game and '/' not in game else []
    for sub in dict.fromkeys(subs):
        base = os.path.join(app, 'Contents', sub)
        files = [('', base)] if os.path.isfile(base) else [(rel, p) for rel, kind, p in _walk(base, follow=True)
                                                           if kind == 'file'] if os.path.isdir(base) else []
        for rel, p in files:
            h.update(f'{sub}/{rel}'.encode() + b'\0')
            with open(p, 'rb') as f:
                for chunk in iter(lambda: f.read(1 << 20), b''):
                    h.update(chunk)
    return h.hexdigest()[:16]


def load_manifest(game, games_dir=MANIFEST_DIR):
    p = os.path.join(games_dir, game, 'install_manifest.toml')
    if not os.path.isfile(p):
        return None
    import tomllib  # here, not at the top: runq runs gate.py --inner under /usr/bin/python3 3.9 (no tomllib)
    with open(p, 'rb') as f:
        return tomllib.load(f)


def losses(new, old, manifest=None):
    """{loss id: why}. Ids are what --allow-loss names.

    When old is None (first install) or manifest declares bundle_mode = 'disposable', only manifest-required
    binaries/modes/paths are checked; no file/dir/plist diff against old is performed."""
    L = {}
    mode = bundle_mode(manifest)
    nf, nd, npl = _files(new), _dirs(new), _plist(new)
    if manifest:
        need = list(manifest.get('binaries', [])) + list(manifest.get('modes', {}).values())
        for b in need:
            if f'MacOS/{b}' not in nf:
                L[f'file:MacOS/{b}'] = f'manifest requires Contents/MacOS/{b}'
        for p in manifest.get('required_paths', []):
            if not os.path.exists(os.path.join(new, 'Contents', p)):
                L.setdefault(f'file:{p}', f'manifest requires Contents/{p}')
    if old is None or mode == 'disposable':
        return L
    of, od, opl = _files(old), _dirs(old), _plist(old)
    for rel in sorted(set(of) - set(nf)):
        kind = 'dylib' if rel.endswith('.dylib') or '.dylib' in rel else 'file'
        L.setdefault(f'file:{rel}', f'{kind} disappears')
    for d in sorted(od - nd):
        L[f'dir:{d}'] = 'folder disappears'
    if npl.get('CFBundleIdentifier') != opl.get('CFBundleIdentifier'):
        L['bundle-id'] = f'{opl.get("CFBundleIdentifier")} -> {npl.get("CFBundleIdentifier")} (moves saves and settings)'
    old_support, new_support = support_name(old), support_name(new)
    if old_support != new_support:
        L['support-folder'] = f'{old_support!r} -> {new_support!r} (support folder changed)'
    for k in sorted(set(opl) - set(npl)):
        L[f'plist-key:{k}'] = 'Info.plist key disappears'
    icon = 'Resources/AppIcon.icns'
    if icon in of and icon not in nf:
        L['file:' + icon] = 'AppIcon.icns missing'
    return L


def support_name(app):
    p = _plist(app)
    if p.get('BO2PackedBy'):
        # fork apps (bo2-360-nx tools/mac/app/launcher.c): RexSupportFolder unless absent or holding '/', else the
        # launcher's built-in g_folder "bo2-360-nx", whatever the bundle id is (BO2_SUPPORT_DIR env overrides not modelled)
        named = p.get('RexSupportFolder')
        return named if isinstance(named, str) and named and '/' not in named else 'bo2-360-nx'
    # metal360 apps: cmake/launcher.c falls back to Metal360Game when Metal360SupportName is absent
    return p.get('RexSupportFolder') or p.get('Metal360SupportName') or p.get('Metal360Game')


def legacy_support_names(app):
    """Legacy support folder names declared in Metal360LegacySupportNames (excluding unsafe or empty names)."""
    raw = _plist(app).get('Metal360LegacySupportNames')
    if not isinstance(raw, list):
        return []
    return [n for n in raw if isinstance(n, str) and n and '/' not in n and '\\' not in n and n not in ('.', '..')]


_HASHED = {}   # (path, dev, ino, size, mtime_ns, ctime_ns) -> md5: a file is read once per install unless it changes


def _md5(path):
    st = os.stat(path)
    key = (os.path.realpath(path), st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
    if key not in _HASHED:
        h = hashlib.md5()
        with open(path, 'rb') as f:
            for chunk in iter(lambda: f.read(1 << 20), b''):
                h.update(chunk)
        _HASHED[key] = h.hexdigest()
    return _HASHED[key]


def _walk(root, follow):
    """(relative path, kind, abspath) for every entry under root: kind 'dir', 'file' or 'link:<target>'. follow: also
    walk what linked folders hold (a link loop raises ValueError). A file kind follows a link to a file."""
    for top, dirs, names in os.walk(root, followlinks=follow):
        up, real = top, os.path.realpath(top)
        while follow and up != root:
            up = os.path.dirname(up)
            if os.path.realpath(up) == real:
                raise ValueError(f'support folder link loop at {os.path.relpath(top, root)}')
        dirs.sort()
        for n in sorted(dirs + names):
            p = os.path.join(top, n)
            rel = os.path.relpath(p, root)
            if os.path.islink(p):
                yield rel, 'link:' + os.readlink(p), p
            if n in dirs and not os.path.islink(p):
                yield rel, 'dir', p
            elif os.path.isfile(p) and (follow or not os.path.islink(p)):
                yield rel, 'file', p


LINK = ' (link)'   # snapshot key suffix of a symlink itself; the plain key holds the md5 of the file it reaches


def required_support_files(support, manifest, strict=True):
    """md5 of every file under support outside the top-level cache/ (the shader cache, which install rewrites), files
    in linked folders included (review 12-08d #1: the owner's BO2 DLC folder is a link), plus 'link:<target>' for each
    symlink. strict (installed app is a fork app): no support folder, or a manifest glob matching no file, is an error:
    it means the guard is looking at the wrong folder. Not strict (installed app is metal360): an unplayed game has no
    saves yet."""
    pats = (manifest or {}).get('required_support_files', [])
    if not (support and os.path.isdir(support)):
        if pats and strict:
            raise ValueError(f'support folder not found: {support or "(app names none)"}')
        return {}
    for pattern in pats if strict else []:
        if not any(os.path.isfile(p) for p in glob.glob(os.path.join(support, pattern), recursive=True)):
            raise ValueError(f'required support file missing: {pattern}')
    expected = {}
    for rel, kind, path in _walk(support, follow=True):
        if rel == 'cache' or rel.startswith('cache/'):
            continue
        if kind.startswith('link:'):
            expected[rel + LINK] = kind
        elif kind == 'file':
            expected[rel] = _md5(path)
    return expected


def verify_support_files(support, expected):
    for rel, digest in expected.items():
        path = os.path.join(support, rel.removesuffix(LINK))
        if rel.endswith(LINK):
            ok = os.path.islink(path) and os.readlink(path) == digest[5:]
        else:
            ok = os.path.isfile(path) and _md5(path) == digest
        if not ok:
            raise ValueError(f'required support file missing or changed: {rel}')


def snapshot(root):
    """{relative path: kind or md5} of everything under root, cache included, links recorded and not followed: the
    generation of a live support folder that its staged copy was made from (review 12-08d #2)."""
    if not (root and os.path.isdir(root)):
        return {}
    return {rel: _md5(p) if kind == 'file' else kind for rel, kind, p in _walk(root, follow=False)}


def changed(before, after):
    """Paths added, removed or changed between two snapshots."""
    return sorted(k for k in set(before) | set(after) if before.get(k) != after.get(k))


def no_link(root, path):
    """Raises ValueError when path, or a folder between root and it, is a symlink: an install writes into or deletes
    from its staged copies only, never through a link to somewhere else (review 12-08d #1)."""
    rel = os.path.relpath(path, root)
    parts = rel.split(os.sep)
    for i in range(len(parts)):
        p = os.path.join(root, *parts[:i + 1])
        if os.path.islink(p):
            raise ValueError(f'{os.path.join(*parts[:i + 1])} in {root} is a symlink; the install does not write '
                             f'through it (move or remove the link, or install without that change)')
    return path


def migration_conflicts(src, dst):
    """Why src's user data (not the top-level cache/) cannot be copied into dst: a newer, different file at the same
    path, or a symlink on any path the copy would write."""
    newer, links = [], []
    for rel, kind, s in _walk(src, follow=False):
        if rel == 'cache' or rel.startswith('cache/'):
            continue
        d = os.path.join(dst, rel)
        try:
            no_link(dst, d)
        except ValueError:
            links.append(rel)
            continue
        if kind == 'file' and os.path.isfile(d) and os.path.getmtime(d) > os.path.getmtime(s) and not _same(s, d):
            newer.append(rel)
    out = []
    if newer:
        out.append(f'migration would copy over newer data in {dst}: {", ".join(sorted(newer)[:5])}')
    if links:
        out.append(f'migration would write through a symlink in {dst}: {", ".join(links[:5])}')
    return out


def migrate_support(src, dst):
    """Copy src's user data (not the top-level cache/: install step 4c carries that) into dst. Refuses (nothing copied)
    when dst holds a different, newer file at the same path or a symlink where the copy would write."""
    why = migration_conflicts(src, dst)
    if why:
        raise ValueError('; '.join(why))
    skip = lambda d, names: ['cache'] if d == src else []
    shutil.copytree(src, dst, dirs_exist_ok=True, copy_function=shutil.copy2, symlinks=True, ignore=skip)


def _build_record(app):
    """Parse the JSON Metal360Build build record from Info.plist, or {} if absent/invalid."""
    raw = _plist(app).get('Metal360Build')
    if isinstance(raw, dict):
        return raw
    if isinstance(raw, str):
        try:
            parsed = json.loads(raw)
            return parsed if isinstance(parsed, dict) else {}
        except ValueError:
            return {}
    return {}


def _is_explicit_base_disc_build(app):
    """True only when Metal360Build explicitly records a base-disc build with no DLC and no title update."""
    rec = _build_record(app)
    return rec.get('has_dlc') is False and rec.get('has_title_update') is False


def required_payload_problems(app, manifest):
    """Validate the payload independently of the losses an install may allow."""
    problems = []
    contents = os.path.join(app, 'Contents')
    required = (manifest or {}).get('required_payload_sha256', {})
    if not required:
        return problems
    # Only skip payload verification when the manifest explicitly allows a base-disc variant (e.g. Fallout 3
    # without GOTY DVD2), the app's Metal360Build record explicitly declares no DLC/title-update, AND none of
    # the optional payload files are present. Never silently pass 0-of-N missing files for GOTY or other games.
    if ((manifest or {}).get('optional_payload_if_base')
            and _is_explicit_base_disc_build(app)
            and not any(os.path.lexists(os.path.join(contents, rel)) for rel in required)):
        return problems
    for rel, expected in required.items():
        path = os.path.join(contents, rel)
        if not os.path.isfile(path) or os.path.realpath(path) != os.path.join(os.path.realpath(contents), rel):
            problems.append(f'required payload file missing or linked: Contents/{rel}')
            continue
        with open(path, 'rb') as f:
            actual = hashlib.file_digest(f, 'sha256').hexdigest()
        if actual != expected:
            problems.append(f'required payload SHA-256 mismatch: Contents/{rel}')
    return problems


def launch_problems(app, manifest=None):
    """Why app cannot start: main executable (and manifest's non-dylib binaries) missing or not executable."""
    macos = os.path.join(app, 'Contents', 'MacOS')
    names = [_plist(app).get('CFBundleExecutable') or '(no CFBundleExecutable)']
    names += [b for b in (manifest or {}).get('binaries', []) if not b.endswith('.dylib')]
    return [f'Contents/MacOS/{n} missing or not executable' for n in dict.fromkeys(names)
            if not (os.path.isfile(os.path.join(macos, n)) and os.access(os.path.join(macos, n), os.X_OK))]


def leftovers(dest):
    """Hidden staging/rollback siblings of dest left by an interrupted install (never deleted automatically)."""
    parent, base = os.path.split(dest)
    return sorted(n for n in (os.listdir(parent) if os.path.isdir(parent) else [])
                  if n.startswith(f'.{base}.staged-') or n.startswith(f'.{base}.rollback-'))


@contextlib.contextmanager
def install_lock(dest_dir):
    """Exclusive non-blocking flock on the destination folder itself, so no lock file is left behind."""
    fd = os.open(dest_dir, os.O_RDONLY)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise RuntimeError(f'another install holds the lock on {dest_dir}')
        yield
    finally:
        os.close(fd)   # closing the only descriptor releases the flock


def running_pids(dest, run=None):
    """PIDs running from dest/Contents/MacOS: literal command-line match (launcher scripts, names with spaces or
    brackets) plus the real executable path. Fails closed: raises when processes cannot be listed."""
    import subprocess
    prefixes = {os.path.join(p, 'Contents', 'MacOS') + '/' for p in (os.path.abspath(dest), os.path.realpath(dest))}
    r = (run or subprocess.run)(['ps', '-axww', '-o', 'pid=,command='], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError('cannot list processes')
    pids = {int(line.split(None, 1)[0]) for line in r.stdout.splitlines() if any(p in line for p in prefixes)}
    if run is None:
        import sys
        sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        from process_guard import app_processes
        pids |= app_processes(dest)
    pids.discard(os.getpid())
    return sorted(str(p) for p in pids)


def profile_pids(support, run=None):
    """PIDs using the support folder: the path in their command line (the metal360 launcher passes
    --user_data_root=<support> to the game) or a file open under it (lsof). Fails closed like running_pids."""
    import subprocess
    if not (support and os.path.isdir(support)):
        return []
    run = run or subprocess.run
    paths = {os.path.abspath(support), os.path.realpath(support)}
    r = run(['ps', '-axww', '-o', 'pid=,ppid=,command='], capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError('cannot list processes')
    rows = [line.split(None, 2) for line in r.stdout.splitlines() if len(line.split(None, 2)) == 3]
    # the shells that started this install may name the folder (md5 of a save before the install): not users of it
    parent, mine, pid = {int(p): int(pp) for p, pp, _ in rows}, set(), os.getpid()
    while pid > 1 and pid not in mine:
        mine.add(pid)
        pid = parent.get(pid, 0)
    pids = {int(p) for p, _, cmd in rows if int(p) not in mine
            and any(re.search(re.escape(x) + r'(/|\s|$)', cmd) for x in paths)}
    try:
        r = run(['lsof', '-t', '+D', support], capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f'cannot list files open in {support}: lsof timed out')
    if r.returncode not in (0, 1):   # 1: nothing open
        raise RuntimeError(f'cannot list files open in {support}: {r.stderr.strip()[:120]}')
    pids |= {int(x) for x in r.stdout.split() if x.isdigit()}
    pids.discard(os.getpid())
    return sorted(str(p) for p in pids)


class RollbackFailed(RuntimeError):
    pass


class RollbackHeld(RollbackFailed):
    """A failed swap left in place because the new build or its profile is in use: nothing rolled back under the game."""


def pin_links(copy, origin=None):
    """A recovery copy lives in another folder: each relative symlink in copy that reaches outside the tree (a DLC folder
    linked to shared storage) is rewritten to the absolute path it reaches from origin, the folder its links were made
    for (default: copy itself, before it moves), so the copy reaches the same payload (review 12-08e #4). Returns the
    links that reach something from origin and nothing in the copy."""
    origin = origin or copy
    inside = os.path.realpath(origin) + os.sep
    bad = []
    for rel, kind, p in list(_walk(copy, follow=False)):
        if not kind.startswith('link:'):
            continue
        at = os.path.join(origin, rel)
        target = os.path.realpath(at)
        if not os.path.isabs(kind[5:]) and not target.startswith(inside):
            os.remove(p)
            os.symlink(target, p)
        if os.path.exists(at) and not os.path.exists(p):
            bad.append(rel)
    return bad


def keep_copy(tree, keep):
    """Move tree to keep (a recovery folder elsewhere) with its outward relative links pinned first."""
    pin_links(tree)
    shutil.move(tree, keep)


def _stats(root):
    """{relative path: kind, or (inode, size, mtime) of a file}: enough to see what anything wrote since."""
    return {rel: kind if kind != 'file' else (lambda s: (s.st_ino, s.st_size, s.st_mtime_ns))(os.lstat(p))
            for rel, kind, p in _walk(root, follow=False)}


def keep_newer(rolled, live, before, keep):
    """After a published generation is rolled back (now at rolled, the old one back at live): every file written into it
    since publication (before: its _stats then) is copied into live, outside the top-level cache/, and a live file it
    replaces is saved under keep.replaced; then the whole rolled-back generation moves to keep. A save made while the new
    build was live is never deleted or hidden (review 12-08e #1). Returns the merged paths."""
    after = _stats(rolled)
    merged = []
    for rel in sorted(k for k, v in after.items() if isinstance(v, tuple) and v != before.get(k)
                      and k.split(os.sep)[0] != 'cache'):
        dst = no_link(live, os.path.join(live, rel))
        if os.path.lexists(dst):
            os.makedirs(os.path.dirname(os.path.join(keep + '.replaced', rel)), exist_ok=True)
            shutil.copy2(dst, os.path.join(keep + '.replaced', rel))
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(os.path.join(rolled, rel), dst + '.install-merge')
        os.replace(dst + '.install-merge', dst)
        merged.append(rel)
    keep_copy(rolled, keep)
    return merged


def atomic_install(staged, dest, verify, keep=None, hold=None, rolled_back=None):
    """Same-folder rename commit. On any failure the new app goes back to `staged` and the old app back to dest;
    if that is impossible, RollbackFailed names where the old app is. Never deletes anything it did not create.
    keep: where the replaced tree goes after a good commit (a support folder's displaced generation), else deleted.
    hold(): why a published tree must not be rolled back (the game is using it): RollbackHeld, both left in place; an
    inner swap's RollbackHeld holds this one too. rolled_back: where a rolled-back generation goes, after keep_newer
    merges what was written into it while it was live."""
    parent, base = os.path.split(dest)
    parked = os.path.join(parent, f'.{base}.rollback-{os.getpid()}')
    if os.path.lexists(parked):
        raise RuntimeError(f'{parked} already exists (interrupted install?): recover it by hand')
    had_old = os.path.lexists(dest)
    before = _stats(staged) if rolled_back else None
    if had_old:
        os.rename(dest, parked)
    placed = False
    try:
        os.rename(staged, dest)
        placed = True
        why = verify(dest)
        if why:
            raise RuntimeError(f'post-swap verification failed: {why}')
    except BaseException as e:
        held = placed and ('the swap inside it was kept' if isinstance(e, RollbackHeld) else hold and hold())
        if held:
            raise RollbackHeld(f'{e}; {dest} NOT ROLLED BACK ({held}); the one it replaced is at '
                               f'{parked if had_old else "(none)"}') from e
        try:
            if placed:
                os.rename(dest, staged)
            if had_old:
                os.rename(parked, dest)
        except OSError as r:
            raise RollbackFailed(f'{e}; ROLLBACK FAILED ({r}): the old app is at {parked}') from e
        if placed and rolled_back:
            try:
                merged = keep_newer(staged, dest, before, rolled_back)
            except (OSError, ValueError) as r:
                raise RollbackFailed(f'{e}; rolled back, but what was written into {dest} while it was live is only in '
                                     f'{staged} ({r}): merge it by hand') from e
            if merged:
                raise RuntimeError(f'{e}; rolled back; {len(merged)} file(s) written while it was live merged into {dest} '
                                   f'({", ".join(merged[:5])}); the rolled-back folder is {rolled_back}') from e
        raise
    if had_old and keep:
        keep_copy(parked, keep)
    elif had_old:
        shutil.rmtree(parked, ignore_errors=True)   # restore copy under the run dir stays the durable recovery point


def reviewed(L, manifest):
    """Loss ids the game's manifest allows: [allow_loss] maps an fnmatch pattern to why the loss is intended."""
    pats = (manifest or {}).get('allow_loss') or {}
    return {i for i in L if any(fnmatch.fnmatchcase(i, p) for p in pats)}


def report(new, old, L, allowed):
    """One-screen text: what is lost (and whether allowed), what is added or changed."""
    nf = _files(new)
    of = _files(old) if old else {}
    added = sorted(set(nf) - set(of))
    changed = [r for r in sorted(set(nf) & set(of)) if not _same(nf[r], of[r])]
    lines = [f'install diff: {old or "(nothing installed)"} -> {new}']
    lines += [f'  {"ALLOWED" if i in allowed else "LOST   "} {i}: {why}' for i, why in sorted(L.items())] or ['  no losses']
    lines.append(f'  added {len(added)} file(s), changed {len(changed)} file(s)')
    lines += [f'    + {r}' for r in added[:8]] + (['    + ...'] if len(added) > 8 else [])
    return '\n'.join(lines)


def _same(a, b):
    try:
        return os.path.getsize(a) == os.path.getsize(b) and open(a, 'rb').read() == open(b, 'rb').read()
    except OSError:
        return False


def gate_records(*runs_dirs):
    """Every gate.json one to three levels under each runs dir (queued `all` writes <run>/attempt-N/<gate>/gate.json): dicts
    with verdict/gate/game/build (older records have no build and never match)."""
    out = []
    for runs_dir in runs_dirs:
        for pat in ('*/gate.json', '*/*/gate.json', '*/*/*/gate.json'):   # <run>/attempt-N/<gate> for queued `all`
            for p in sorted(glob.glob(os.path.join(runs_dir, pat))):
                try:
                    with open(p) as f:
                        out.append(json.load(f))
                except (OSError, ValueError):
                    pass
    return out


def missing_gates(game, build, manifest, records):
    """Gates the manifest lists that have no PASS record for this exact build."""
    ok = {r.get('gate') for r in records if r.get('game') == game and r.get('verdict') == 'PASS' and r.get('build') == build}
    return [g for g in (manifest or {}).get('gates', []) if g not in ok]


def verify_codesign(app, run=None):
    """Run `codesign --verify --deep --strict` on app. Returns None when valid, else an error message."""
    import subprocess
    runner = run or subprocess.run
    r = runner(['codesign', '--verify', '--deep', '--strict', app], capture_output=True, text=True)
    if r.returncode != 0:
        detail = (r.stderr or r.stdout or '').strip()
        return f'codesign verification failed: {detail or f"exit {r.returncode}"}'
    return None


def validate_disposable_install(game, new, manifest, records, *, run=None):
    """Validate an install when bundle_mode = 'disposable': checks codesign, exact-build gates,
    manifest-required binaries/modes/paths, required payload SHA-256s, and launchability without diffing
    against a previous .app or requiring [allow_loss] entries. Returns a list of failure strings ([] = pass)."""
    if bundle_mode(manifest) != 'disposable':
        raise ValueError("validate_disposable_install requires manifest bundle_mode = 'disposable'")
    fails = []
    fails.extend(launch_problems(new, manifest))
    for loss_id, why in sorted(losses(new, None, manifest).items()):
        fails.append(f'missing required bundle entry {loss_id}: {why}')
    fails.extend(required_payload_problems(new, manifest))
    cs_err = verify_codesign(new, run=run)
    if cs_err:
        fails.append(cs_err)
    build = fingerprint(new)
    miss = missing_gates(game, build, manifest, records)
    if miss:
        fails.append(f'missing PASS gates for exact build {build}: {", ".join(miss)}')
    return fails
