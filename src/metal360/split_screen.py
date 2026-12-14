# SPDX-License-Identifier: 0BSD
"""Build and run a small, self-contained app for multi-instance metal360 games."""
from __future__ import annotations

import os
import plistlib
import shutil
import stat
import subprocess
import tempfile
from pathlib import Path

from .errors import Exit, Metal360Error

MIN_COPIES = 2
MAX_COPIES = 8
PORT_OFFSET = 30000


def instance_environment(index: int, count: int, claims_file: Path, port_offset: int = PORT_OFFSET) -> dict[str, str]:
    """Return the v0.11 engine environment for one copy."""
    if not MIN_COPIES <= count <= MAX_COPIES or not 0 <= index < count:
        raise ValueError("copy count must be 2..8 and index must be within the copy count")
    env = {
        "REX_INSTANCE": str(index),
        "REX_INSTANCE_COUNT": str(count),
        "REX_PAD_CLAIMS_FILE": str(claims_file),
        "REX_NET_SYSTEM_PORT_OFFSET": str(port_offset),
        "REX_UI_FULLSCREEN": "false",
    }
    if index:
        env["REX_APU_MUTE"] = "true"
    return env


def app_executable(app: Path) -> tuple[Path, str]:
    app = app.expanduser().resolve()
    try:
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        executable = info["CFBundleExecutable"]
        path = app / "Contents/MacOS" / executable
    except (OSError, KeyError, plistlib.InvalidFileException, TypeError) as exc:
        raise Metal360Error(f"Not a readable app bundle: {app}.", Exit.USAGE) from exc
    if not app.is_dir() or not path.is_file() or not os.access(path, os.X_OK):
        raise Metal360Error(f"App has no executable Contents/MacOS/{executable}: {app}.", Exit.USAGE)
    if not (info.get("Metal360Game") and info.get("Metal360SupportName")):
        raise Metal360Error(f"Not a metal360 game app (missing Metal360Game metadata): {app}.", Exit.USAGE)
    return path, str(info.get("CFBundleDisplayName") or info.get("CFBundleName") or app.stem)


def installed_metal360_apps(selected: Path) -> list[tuple[Path, str]]:
    """List available game choices, including the selected app, without legacy bundles."""
    found: dict[Path, str] = {}
    candidates = [selected]
    candidates.extend((Path.home() / "Games/Launchers").glob("*.app"))
    for path in candidates:
        try:
            _, name = app_executable(path)
        except Metal360Error:
            continue
        found[path.resolve()] = name
    return sorted(found.items(), key=lambda item: item[1].casefold())


def create_launcher(game: Path, output: Path, copies: int | None) -> Path:
    """Create a self-contained Finder launcher bundle."""
    if copies is not None and not MIN_COPIES <= copies <= MAX_COPIES:
        raise Metal360Error("Copy count must be from 2 to 8.", Exit.USAGE)
    _, name = app_executable(game)
    output = output.expanduser().resolve()
    if output.suffix != ".app":
        raise Metal360Error(f"Launcher output must end in .app: {output}.", Exit.USAGE)
    if output.exists():
        raise Metal360Error(f"Launcher output already exists: {output}.", Exit.INSTALL)

    resource = Path(__file__).with_name("resources") / "split_screen_launcher.py"
    script = resource.read_text(encoding="utf-8")
    candidates = installed_metal360_apps(game)
    payload = {
        "copies": copies,
        "default_game": str(game.expanduser().resolve()),
        "games": [{"path": str(path), "name": label} for path, label in candidates],
    }
    script = script.replace("__METAL360_CONFIG__", repr(payload))

    output.parent.mkdir(parents=True, exist_ok=True)
    temp = Path(tempfile.mkdtemp(prefix=f".{output.stem}.", suffix=".app", dir=output.parent))
    try:
        contents = temp / "Contents"
        macos, resources = contents / "MacOS", contents / "Resources"
        macos.mkdir(parents=True)
        resources.mkdir()
        executable = macos / output.stem
        executable.write_text(script, encoding="utf-8")
        executable.chmod(executable.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        plist = {
            "CFBundleName": output.stem, "CFBundleDisplayName": output.stem,
            "CFBundleExecutable": output.stem, "CFBundleIdentifier": f"io.metal360.launcher.{output.stem.lower().replace(' ', '-')}",
            "CFBundlePackageType": "APPL", "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleVersion": "1.0.0", "CFBundleShortVersionString": "1.0.0",
            "LSMinimumSystemVersion": "13.0", "LSUIElement": True,
            "Metal360SourceGame": str(game.expanduser().resolve()), "Metal360GameName": name,
        }
        (contents / "Info.plist").write_bytes(plistlib.dumps(plist))
        subprocess.run(["/usr/bin/codesign", "--force", "--deep", "--sign", "-", str(temp)],
                       check=True, capture_output=True, text=True)
        os.replace(temp, output)
    finally:
        if temp.exists():
            shutil.rmtree(temp)
    return output
