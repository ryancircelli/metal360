# SPDX-License-Identifier: 0BSD
"""Where a built app keeps its run-time shader caches: outside the signed .app bundle.

    ~/Library/Caches/metal360/<TITLE_ID>/<ENGINE_ABI>/

A signed bundle never changes after the build, so the shader libraries, binary archives and pipeline lists an app
compiles while it runs belong to the user's cache folder, one folder per title and engine ABI tag (an engine with
another ABI never reads a stale cache). METAL360_RUNTIME_CACHE overrides the root (tests, sandboxes); a root inside
an .app bundle is refused.
"""
from __future__ import annotations

import os
import re
from pathlib import Path

from .errors import Exit, Metal360Error

ENV_ROOT = "METAL360_RUNTIME_CACHE"
_TITLE_ID = re.compile(r"[0-9A-Fa-f]{8}")
_ABI = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")


def runtime_cache_root(home: Path | None = None, env: dict[str, str] | None = None) -> Path:
    """The root of every metal360 run-time cache (METAL360_RUNTIME_CACHE, else ~/Library/Caches/metal360)."""
    env = os.environ if env is None else env
    override = env.get(ENV_ROOT)
    root = Path(override).expanduser() if override else (home or Path.home()) / "Library" / "Caches" / "metal360"
    if inside_app_bundle(root):
        raise Metal360Error(f"The run-time cache root {root} is inside an app bundle; caches must live outside "
                            "signed apps.", Exit.USAGE)
    return root


def runtime_cache_dir(title_id: str, engine_abi: str, home: Path | None = None,
                      env: dict[str, str] | None = None) -> Path:
    """<root>/<TITLE_ID>/<ENGINE_ABI>/ for one title and engine ABI tag. Nothing is created here."""
    if not isinstance(title_id, str) or not _TITLE_ID.fullmatch(title_id):
        raise Metal360Error(f"Title id {title_id!r} is not 8 hexadecimal digits.", Exit.USAGE)
    if not isinstance(engine_abi, str) or not _ABI.fullmatch(engine_abi) or engine_abi.strip(".") == "":
        raise Metal360Error(f"Engine ABI tag {engine_abi!r} is not a plain folder name.", Exit.USAGE)
    return runtime_cache_root(home, env) / title_id.upper() / engine_abi


def inside_app_bundle(path: Path) -> bool:
    """True when path is an .app bundle or anything inside one."""
    return any(part.endswith(".app") for part in Path(path).parts)
