# SPDX-License-Identifier: 0BSD
"""Stage 4b: the host `rexglue` code generator, built from the pinned SDK when no prebuilt one matches the pin.
Cached by pin commit under <cache>/codegen/<commit>/. Goes through buildq (the shared build queue) when the
machine has one, plain cmake otherwise."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

from ..errors import Exit, Metal360Error

STAMP_VERSION = "1"  # bump when the configure flags below change, so older cached builds are rebuilt
QUIET_FLAG_DEFAULT = "~/.config/metal360/quiet"
QUIET_BUILD_PARALLEL = 4
TASKPOLICY_BIN = "/usr/bin/taskpolicy"


def is_quiet_mode(env=None, flag_path=None) -> bool:
    """True when METAL360_QUIET=1 or ~/.config/metal360/quiet exists, unless METAL360_QUIET=0."""
    environ = os.environ if env is None else env
    override = environ.get("METAL360_QUIET")
    if override == "0":
        return False
    if override == "1":
        return True
    flag = Path(flag_path) if flag_path is not None else Path(
        os.path.expanduser(environ.get("METAL360_QUIET_FILE") or QUIET_FLAG_DEFAULT)
    )
    return flag.exists()


def quiet_build_exec(cmd: list[str], *, env=None, flag_path=None, taskpolicy: str = TASKPOLICY_BIN) -> tuple[list[str], dict[str, str] | None]:
    """Wrap a build command in `taskpolicy -c background` (E-cores only) + parallel cap when quiet mode is active."""
    environ = os.environ if env is None else env
    if not is_quiet_mode(env=environ, flag_path=flag_path):
        return list(cmd), None
    wrapped = [taskpolicy, "-c", "background"] + list(cmd)
    run_env = dict(environ)
    if not run_env.get("CMAKE_BUILD_PARALLEL_LEVEL"):
        run_env["CMAKE_BUILD_PARALLEL_LEVEL"] = str(QUIET_BUILD_PARALLEL)
    return wrapped, run_env


def quiet_build_jobs(jobs: int | None, *, env=None, flag_path=None) -> int | None:
    """Cap build -j parallelism to 4 in quiet mode unless CMAKE_BUILD_PARALLEL_LEVEL is explicitly set."""
    environ = os.environ if env is None else env
    if not is_quiet_mode(env=environ, flag_path=flag_path):
        return jobs
    if environ.get("CMAKE_BUILD_PARALLEL_LEVEL"):
        return jobs
    return min(jobs, QUIET_BUILD_PARALLEL) if jobs else QUIET_BUILD_PARALLEL


def out_dir(cache_root: Path, commit: str) -> Path:
    return cache_root / "codegen" / commit


def built_path(cache_root: Path, commit: str) -> Path | None:
    """The cached code generator for this pin, if one was built."""
    d = out_dir(cache_root, commit)
    exe = d / "bin" / "rexglue"
    stamp = d / ".built"
    if exe.is_file() and stamp.is_file() and stamp.read_text().strip() == f"{commit} {STAMP_VERSION}":
        return exe
    return None


def buildq_path() -> str | None:
    env = os.environ.get("BUILDQ")
    if env:
        return env if Path(env).is_file() else None
    return shutil.which("buildq")


def ccache_cmake_args(existing_args=(), env=None, which=None) -> list[str]:
    """Return CMake ccache launcher flags when ccache is available and not disabled or already configured."""
    environ = os.environ if env is None else env
    if environ.get("METAL360_NO_CCACHE") == "1":
        return []
    if environ.get("CMAKE_C_COMPILER_LAUNCHER") or environ.get("CMAKE_CXX_COMPILER_LAUNCHER"):
        return []
    if any(
        str(arg).startswith(("-DCMAKE_C_COMPILER_LAUNCHER=", "-DCMAKE_CXX_COMPILER_LAUNCHER="))
        for arg in existing_args
    ):
        return []
    if not (which or shutil.which)("ccache"):  # resolve at call time so patching shutil.which works
        return []
    return [
        "-DCMAKE_C_COMPILER_LAUNCHER=ccache",
        "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache",
    ]


def build(sdk_dir: Path, commit: str, cache_root: Path, jobs: int | None = None, run=None) -> Path:
    """Configure and build the `rexglue` target of the pinned SDK. Exit 5 on failure."""
    d = out_dir(cache_root, commit)
    build_dir = d / "build"
    build_dir.mkdir(parents=True, exist_ok=True)
    log = d / "build.log"
    queue = buildq_path()
    wrap = [queue, "-t", "1", "--"] if queue else []
    eff_jobs = quiet_build_jobs(jobs)
    cfg = ["cmake", "-S", str(sdk_dir), "-B", str(build_dir), "-G", "Ninja", "-DCMAKE_BUILD_TYPE=Release",
           "-DCMAKE_OSX_ARCHITECTURES=arm64", "-DREXGLUE_BUILD_PADTEST=OFF"]
    cfg += ccache_cmake_args(cfg)
    steps = [
        wrap + cfg,
        wrap + ["cmake", "--build", str(build_dir), "--target", "rexglue"] + (["-j", str(eff_jobs)] if eff_jobs and not queue else []),
    ]
    print(f"metal360: building the rexglue code generator for SDK {commit[:8]} "
          f"({'through buildq' if queue else 'with cmake'}; this takes a few minutes the first time). Log: {log}")
    with open(log, "ab") as lf:
        for cmd in steps:
            exec_cmd, run_env = quiet_build_exec(cmd)
            kw = {"stdout": lf, "stderr": subprocess.STDOUT}
            if run_env is not None:
                kw["env"] = run_env
            r = (run or subprocess.run)(exec_cmd, **kw)
            if r.returncode != 0:
                raise Metal360Error(f"Building the rexglue code generator failed (exit {r.returncode}); see {log}.", Exit.DEPENDENCY)
    # the SDK's own CMake config writes the binary under <sdk>/out/<preset>, not into build_dir
    found = next((c for root in (build_dir, sdk_dir / "out") for c in root.rglob("rexglue")
                  if c.is_file() and os.access(c, os.X_OK)), None)
    if not found:
        raise Metal360Error(f"The rexglue code generator build finished but produced no rexglue binary; see {log}.", Exit.DEPENDENCY)
    (d / "bin").mkdir(exist_ok=True)
    shutil.copy2(found, d / "bin" / "rexglue")
    (d / ".built").write_text(f"{commit} {STAMP_VERSION}\n")
    return d / "bin" / "rexglue"
