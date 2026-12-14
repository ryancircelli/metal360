#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""Self-contained Finder entry point. Configuration is embedded by metal360."""
import json
import os
import plistlib
import shutil
import signal
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

CONFIG = __METAL360_CONFIG__


def noninteractive():
    return os.environ.get("METAL360_SPLIT_SCREEN_NONINTERACTIVE", "").lower() in ("1", "true", "yes")


def choose(items, prompt, title):
    if noninteractive():
        raise ValueError(f"{prompt.rstrip(':')} requires interactive mode")
    if len(items) == 1:
        return items[0]
    script = "on run argv\nset picked to choose from list (items 3 thru -1 of argv) with prompt (item 1 of argv) with title (item 2 of argv)\nif picked is false then return \"\"\nreturn item 1 of picked\nend run"
    result = subprocess.run(["/usr/bin/osascript", "-e", script, prompt, title, *items],
                            capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


def executable(app):
    info = plistlib.loads((Path(app) / "Contents/Info.plist").read_bytes())
    path = Path(app) / "Contents/MacOS" / info["CFBundleExecutable"]
    if not path.is_file() or not os.access(path, os.X_OK):
        raise ValueError("the selected metal360 app is missing its launcher executable")
    if not info.get("Metal360Game"):
        raise ValueError("the selected app is no longer a metal360 game app")
    return path


def stop(children):
    for child in children:
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.monotonic() + 10
    for child in children:
        if child.poll() is None:
            try:
                child.wait(timeout=max(.1, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()


def main():
    games = CONFIG["games"]
    if not games:
        raise ValueError("no metal360 game app is available")
    requested_app = os.environ.get("METAL360_SPLIT_SCREEN_GAME")
    app = str(Path(requested_app or CONFIG["default_game"]).expanduser().resolve())
    if app not in [str(Path(item["path"]).expanduser().resolve()) for item in games]:
        raise ValueError("the selected app is not in the generated metal360 game list")
    if len(games) > 1 and not requested_app and not noninteractive():
        labels = []
        counts = {}
        for item in games:
            counts[item["name"]] = counts.get(item["name"], 0) + 1
        for item in games:
            label = item["name"]
            if counts[label] > 1:
                label = f"{label} — {item['path']}"
            labels.append(label)
        chosen = choose(labels, "Choose a metal360 game:", "Split Screen")
        if not chosen:
            return 0
        app = games[labels.index(chosen)]["path"]
    count = CONFIG["copies"]
    if count is None:
        picked = choose([str(n) for n in range(2, 9)], "How many copies?", "Split Screen")
        if not picked:
            return 0
        count = int(picked)

    exe = executable(app)
    # A unique claims file prevents two separate launcher sessions from sharing pad claims.
    claim_dir = Path(tempfile.mkdtemp(prefix="metal360-pad-claims-"))
    claims = claim_dir / "rex-pad-claims-v1.txt"
    children = []
    def terminate(*_):
        stop(children)
        raise SystemExit(143)
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGINT, terminate)
    try:
        for index in range(count):
            env = os.environ.copy()
            env.update({
                "REX_INSTANCE": str(index),
                "REX_INSTANCE_COUNT": str(count),
                "REX_PAD_CLAIMS_FILE": str(claims),
                "REX_NET_SYSTEM_PORT_OFFSET": "30000",
                "REX_UI_FULLSCREEN": "false",
            })
            if index:
                env["REX_APU_MUTE"] = "true"
            children.append(subprocess.Popen([str(exe)], env=env, cwd=str(exe.parent), start_new_session=True))
            if index + 1 < count:
                time.sleep(2)
                if children[-1].poll() is not None:
                    raise RuntimeError(f"copy {index} exited during startup ({children[-1].returncode})")
        while all(child.poll() is None for child in children):
            time.sleep(.25)
        first = next(child for child in children if child.poll() is not None)
        stop(children)
        return first.returncode or 0
    finally:
        stop(children)
        shutil.rmtree(claim_dir, ignore_errors=True)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        if noninteractive():
            print(f"Split Screen: {exc}", file=sys.stderr)
        else:
            subprocess.run(["/usr/bin/osascript", "-e", "on run argv\ndisplay alert \"Split Screen\" message (item 1 of argv) as critical\nend run", str(exc)])
        sys.exit(1)
