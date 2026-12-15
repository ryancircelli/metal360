# SPDX-License-Identifier: 0BSD
"""Prerequisite checks (`metal360 doctor`, and the first step of `build`).

Each check returns a Check with a pass flag and, when it fails, one sentence
telling the user exactly what to install or run. The probes go through a small
Host object so tests can fake every tool without touching the machine."""

from __future__ import annotations

import os
import platform
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

MIN_MACOS = (15, 0)  # the build targets macOS 15 (compile.py, bundle.py, the SDK's Metal shaders)
MIN_CMAKE = (3, 25)
MIN_PYTHON = (3, 11)
MIN_FREE_GB = 20  # game data is APFS-cloned, not copied; the build objects are removed after a build


@dataclass
class Check:
    name: str
    ok: bool
    detail: str
    fix: str = ""
    required: bool = True


@dataclass
class Host:
    """Everything doctor asks of the machine. Tests replace the callables."""

    system: Callable[[], str] = platform.system
    machine: Callable[[], str] = platform.machine
    mac_ver: Callable[[], str] = lambda: platform.mac_ver()[0]
    which: Callable[[str], str | None] = shutil.which
    python: tuple[int, int] = field(default_factory=lambda: sys.version_info[:2])

    def run(self, argv: list[str]) -> tuple[int, str]:
        try:
            p = subprocess.run(argv, capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as e:
            return 127, str(e)
        return p.returncode, (p.stdout + p.stderr).strip()

    def free_gb(self, path: Path) -> float:
        probe = path
        while not probe.exists() and probe != probe.parent:
            probe = probe.parent
        return shutil.disk_usage(probe).free / 1e9


def _version_tuple(text: str) -> tuple[int, ...]:
    m = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", text)
    if not m:
        return ()
    return tuple(int(x) for x in m.groups() if x is not None)


def check_os(h: Host) -> Check:
    if h.system() != "Darwin":
        return Check("macOS", False, h.system(), "metal360 runs on macOS only.")
    ver = _version_tuple(h.mac_ver() or "0.0")
    label = ".".join(map(str, ver)) or "unknown"
    if ver[:2] < MIN_MACOS:
        return Check("macOS", False, label, f"metal360 needs macOS {MIN_MACOS[0]} or newer.")
    return Check("macOS", True, label)


def check_cpu(h: Host) -> Check:
    m = h.machine()
    if m != "arm64":
        return Check("Apple silicon", False, m, "metal360 builds for Apple silicon Macs only.")
    return Check("Apple silicon", True, m)


def check_xcode(h: Host) -> Check:
    code, out = h.run(["xcode-select", "-p"])
    fix = (
        "Full Xcode is required for the Metal shader compiler. Install Xcode, then run: "
        "sudo xcode-select -s /Applications/Xcode.app"
    )
    if code != 0:
        return Check("Xcode", False, "not installed", fix)
    if "CommandLineTools" in out:
        return Check("Xcode", False, "only Command Line Tools selected", fix)
    code, metal = h.run(["xcrun", "-f", "metal"])
    if code != 0:
        return Check("Xcode", False, "metal compiler not found", fix)
    return Check("Xcode", True, out)


def check_xcode_licence(h: Host) -> Check:
    code, _ = h.run(["xcodebuild", "-license", "check"])
    if code != 0:
        return Check("Xcode licence", False, "not accepted", "Accept the Xcode licence: sudo xcodebuild -license accept")
    return Check("Xcode licence", True, "accepted")


def check_cmake(h: Host) -> Check:
    if not h.which("cmake"):
        return Check("CMake", False, "missing", "CMake 3.25+ is required: brew install cmake")
    _, out = h.run(["cmake", "--version"])
    ver = _version_tuple(out)
    if ver[:2] < MIN_CMAKE:
        return Check("CMake", False, out.splitlines()[0] if out else "unknown",
                     "CMake 3.25+ is required: brew upgrade cmake")
    return Check("CMake", True, ".".join(map(str, ver)))


def check_tool(name: str, exe: str, fix: str) -> Callable[[Host], Check]:
    def check(h: Host) -> Check:
        path = h.which(exe)
        return Check(name, bool(path), path or "missing", "" if path else fix)

    return check


def check_python(h: Host) -> Check:
    label = ".".join(map(str, h.python))
    if tuple(h.python) < MIN_PYTHON:
        return Check("Python", False, label, "Python 3.11+ is required: brew install python")
    return Check("Python", True, label)


def check_disk(h: Host, work_dir: Path) -> Check:
    gb = h.free_gb(work_dir)
    if gb < MIN_FREE_GB:
        return Check("Disk space", False, f"{gb:.0f} GB free",
                     f"The work dir needs about {MIN_FREE_GB} GB free; {gb:.0f} GB is free at {work_dir}.")
    return Check("Disk space", True, f"{gb:.0f} GB free")


def check_dxc(h: Host) -> Check:
    path = h.which("dxc")
    if not path:
        sdk = os.environ.get("VULKAN_SDK")
        if sdk and Path(sdk, "bin", "dxc").exists():
            path = str(Path(sdk, "bin", "dxc"))
    fix = "" if path else "This package needs dxc. Install the Vulkan SDK from https://vulkan.lunarg.com/sdk/home#mac"
    return Check("dxc", bool(path), path or "missing", fix, required=False)


def default_work_dir() -> Path:
    return Path.home() / "Library" / "Caches" / "metal360"


def run_checks(h: Host | None = None, work_dir: Path | None = None, extras: tuple[str, ...] = ()) -> list[Check]:
    h = h or Host()
    work_dir = work_dir or default_work_dir()
    checks = [check_os(h), check_cpu(h)]
    darwin = checks[0].ok
    if darwin:
        checks += [check_xcode(h), check_xcode_licence(h)]
    checks += [
        check_cmake(h),
        check_tool("Ninja", "ninja", "Ninja is required: brew install ninja")(h),
        check_tool("git", "git", "git is required: xcode-select --install")(h),
        check_python(h),
        check_disk(h, work_dir),
    ]
    if "dxc" in extras:
        c = check_dxc(h)
        c.required = True
        checks.append(c)
    return checks


def dep_checks(root: Path, cache_root: Path) -> list[Check]:
    """State of the pinned SDK and the code generator built from it. Informational: `metal360 build` fetches
    and builds what is missing, so neither is a failure."""
    from metal360 import pins
    from metal360.pipeline import hostbuild
    try:
        pin = pins.load(root / "deps" / "pins.toml")["rexglue-sdk"]
    except Exception as e:  # a broken pin file is reported by `metal360 deps status`
        return [Check("rexglue-sdk", False, str(e), "", required=False)]
    fetched = pin.is_fetched(cache_root)
    built = hostbuild.built_path(cache_root, pin.commit)
    return [
        Check("rexglue-sdk", fetched, f"{pin.commit[:8]} " + ("fetched" if fetched else "not fetched"),
              "" if fetched else "It is fetched automatically by `metal360 build`, or now with: metal360 deps fetch", required=False),
        Check("code generator", bool(built), str(built) if built else "not built (built automatically by `metal360 build`)", "", required=False),
    ]


def all_required_ok(checks: list[Check]) -> bool:
    return all(c.ok for c in checks if c.required)
