# SPDX-License-Identifier: 0BSD
"""Launcher metadata and private paths, independent of app names and bundle IDs."""
import os


def private_env(info, support, logs, headless=True):
    prefix = info.get('RexEnvPrefix') or ('METAL360' if 'Metal360Game' in info else 'BO2')
    env = {
        'REX_HEADLESS': 'true' if headless else 'false',
        # v0.11 environment lookup uses canonical settings, not command-line aliases.
        'REX_UI_SDL_START_MINIMIZED': 'true', 'REX_UI_FULLSCREEN': 'false',
        'REX_APU_MUTE': 'true', 'REX_APP_USER_ROOT': os.path.abspath(support),
        'REX_LOG_FILE_NAME': os.path.join(os.path.abspath(logs), 'game.log'),
        'REX_LOG_FILE': os.path.join(os.path.abspath(logs), 'game.log'),
    }
    for name in {prefix, 'METAL360'}:
        env.update({f'{name}_SUPPORT_DIR': os.path.abspath(support),
                    f'{name}_LOG_DIR': os.path.abspath(logs), f'{name}_NO_DIALOG': '1'})
    return env


# v0.11 reads REX_ + the canonical setting name (gpu.metal.* for Metal cvars); fork engines read the old names.
# None = no v0.11 setting at all (the script pad is REX_HID_DRIVERS=script + REX_HID_SCRIPT_FILE).
LEGACY_ENV = {
    'REX_AUDIO_MUTE': 'REX_APU_MUTE',
    'REX_WINDOW_START_MINIMIZED': 'REX_UI_SDL_START_MINIMIZED',
    'REX_GUEST_TIME_SCALE': 'REX_CLOCK_GUEST_TIME_SCALE',
    'REX_PATCH_LIBRARY': 'REX_RUNTIME_PATCH_LIBRARY',
    'REX_LOG_FILE': 'REX_LOG_FILE_NAME',
    'REX_METAL_SHADER_CONSTANT_OVERRIDES': 'REX_GPU_METAL_SHADER_CONSTANT_OVERRIDES',
    'REX_METAL_SHADER_CONSTANTS': 'REX_GPU_METAL_SHADER_CONSTANTS',
    'REX_METAL_FRAME_LOGGING': 'REX_GPU_METAL_FRAME_LOGGING',
    'REX_HID_VIRTUAL_PAD_GUEST_TIME': 'REX_HID_SCRIPT_GUEST_TIME',
    'REX_HID_VIRTUAL_PAD_SCRIPT': None,
    'REX_INPUT_LOG_STATE': None,
}


def canonical_env(info, env):
    """Metal360 apps get canonical setting names only (legacy value wins); fork apps keep theirs until the fork retires."""
    if 'Metal360Game' not in info:
        return env
    for old, new in LEGACY_ENV.items():
        if old in env:
            v = env.pop(old)
            if new:
                env[new] = v
    return env


def check_app(app, game=None, require_headless=False):
    """Reject a mismatched game or an engine that cannot guarantee off-screen startup."""
    from pathlib import Path
    import plistlib
    app = Path(app).expanduser().resolve()
    with (app / 'Contents/Info.plist').open('rb') as f:
        info = plistlib.load(f)
    actual = info.get('Metal360Game')
    if actual and game and actual != game:
        raise ValueError(f'wrong game: requested {game}, app metadata says {actual}')
    if require_headless and not headless_capable(app, info):
        raise ValueError(
            'app lacks headless_active / window_mode=offscreen capability marker; '
            'rebuild with the off-screen engine before testing'
        )
    return info


HEADLESS_MARKERS = (b'headless_active', b'window_mode=offscreen', b'REX_UI_WINDOW_MODE')


def headless_capable(app, info):
    return any(app_has_marker(app, info, marker) for marker in HEADLESS_MARKERS)


def app_has_marker(app, info, marker):
    """True when the game binary or an engine module contains the byte string `marker` (a capability line)."""
    from pathlib import Path
    binaries = Path(app) / 'Contents/MacOS'
    names = {info.get('CFBundleExecutable'), info.get('Metal360Game')}
    files = [binaries / name for name in names if name and '/' not in name]
    files += list(binaries.glob('*.dylib'))  # v0.11 may put the implementation in an engine module.
    for path in files:
        if not path.is_file():
            continue
        with path.open('rb') as f:
            previous = b''
            while block := f.read(256 * 1024):
                data = previous + block
                if marker in data:
                    return True
                previous = data[-len(marker):]
    return False


def prepare_headless_clone(app):
    """Set agent-only launch metadata on the queue clone; never alter the source bundle."""
    import json
    from pathlib import Path
    import plistlib
    if not os.environ.get('RUNQ_JOB') or not os.environ.get('RUNQ_OUT'):
        raise ValueError('headless startup requires a queue-owned app clone')
    root = Path(os.environ['RUNQ_OUT']).resolve()
    app = Path(app).resolve()
    clone_root = root / 'app'
    if clone_root not in app.parents:
        raise ValueError('refusing to edit app outside the queue clone directory')
    path = app / 'Contents/Info.plist'
    if app not in path.resolve().parents:
        raise ValueError('refusing Info.plist outside the queue clone')
    data = path.read_bytes()
    info = plistlib.loads(data)
    if info.get('LSUIElement') is not True:
        info['LSUIElement'] = True
        tmp = path.with_name(f'.Info.plist.{os.getpid()}.tmp')
        try:
            tmp.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY if data.startswith(b'bplist00') else plistlib.FMT_XML))
            os.replace(tmp, path)
        finally:
            tmp.unlink(missing_ok=True)
    (root / 'clone-policy.json').write_text(json.dumps({
        'app': str(app), 'runq_job': os.environ['RUNQ_JOB'], 'LSUIElement': True,
        'resigned': False,
    }, indent=2) + '\n')
