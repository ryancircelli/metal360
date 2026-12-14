# SPDX-License-Identifier: 0BSD
"""deps/pins.toml: the exact commits of the forks metal360 consumes.

This module parses and validates the pin file, reports cache state and fetches
each pin by commit into the cache (docs/DESIGN.md section 2)."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from metal360.errors import Exit, Metal360Error

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
STATUSES = {"bootstrap", "ready"}
REQUIRED = ("repo", "commit", "status", "licence", "notice")


@dataclass(frozen=True)
class Pin:
    name: str
    repo: str
    commit: str
    status: str
    licence: str
    notice: str
    branch: str = ""
    game_api: int | None = None

    def cache_dir(self, cache_root: Path) -> Path:
        return cache_root / "deps" / self.name / self.commit

    def is_fetched(self, cache_root: Path) -> bool:
        return (self.cache_dir(cache_root) / STAMP).is_file()


def parse(text: str, origin: str = "deps/pins.toml") -> dict[str, Pin]:
    try:
        data = tomllib.loads(text)
    except tomllib.TOMLDecodeError as e:
        raise Metal360Error(f"{origin} is not valid TOML: {e}.", Exit.DEPENDENCY) from e
    if data.get("schema") != 1:
        raise Metal360Error(f"{origin} has schema {data.get('schema')!r}; this metal360 reads schema 1.", Exit.DEPENDENCY)
    pins: dict[str, Pin] = {}
    for name, entry in data.items():
        if name == "schema":
            continue
        if not isinstance(entry, dict):
            raise Metal360Error(f"{origin}: '{name}' must be a table.", Exit.DEPENDENCY)
        missing = [k for k in REQUIRED if k not in entry]
        if missing:
            raise Metal360Error(f"{origin}: pin '{name}' is missing {', '.join(missing)}.", Exit.DEPENDENCY)
        if not SHA_RE.match(str(entry["commit"])):
            raise Metal360Error(f"{origin}: pin '{name}' commit must be a full 40-character lowercase SHA.", Exit.DEPENDENCY)
        if entry["status"] not in STATUSES:
            raise Metal360Error(f"{origin}: pin '{name}' status must be one of {sorted(STATUSES)}.", Exit.DEPENDENCY)
        if not str(entry["repo"]).startswith("https://"):
            raise Metal360Error(f"{origin}: pin '{name}' repo must be an https URL.", Exit.DEPENDENCY)
        pins[name] = Pin(
            name=name,
            repo=entry["repo"],
            commit=entry["commit"],
            status=entry["status"],
            licence=entry["licence"],
            notice=entry["notice"],
            branch=entry.get("branch", ""),
            game_api=entry.get("game_api"),
        )
    if "rexglue-sdk" not in pins:
        raise Metal360Error(f"{origin} has no rexglue-sdk pin.", Exit.DEPENDENCY)
    return pins


def load(path: Path) -> dict[str, Pin]:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as e:
        raise Metal360Error(f"Cannot read {path}: {e.strerror}.", Exit.DEPENDENCY) from e
    return parse(text, str(path))


def notice_sections(notice_text: str) -> set[str]:
    """Section titles of NOTICE ('== name ==' lines), lowercased."""
    return {m.group(1).strip().lower() for m in re.finditer(r"^== (.+?) ==$", notice_text, re.M)}


def missing_notices(pins: dict[str, Pin], notice_text: str) -> list[str]:
    sections = notice_sections(notice_text)
    return [p.name for p in pins.values()
            if not any(s == p.notice.lower() or s.startswith(p.notice.lower() + " ") for s in sections)]


STAMP = ".metal360-verified"


def _git(args: list[str], cwd: Path, git: str = "git") -> subprocess.CompletedProcess:
    # No terminal prompt: a missing credential must fail with a message, not hang a build. Credentials come
    # from the user's own git configuration (keychain, gh, ssh agent); metal360 never sees or stores them.
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0"}
    return subprocess.run([git, *args], cwd=cwd, env=env, capture_output=True, text=True)


def _head(d: Path, git: str) -> str:
    r = _git(["rev-parse", "HEAD"], d, git)
    return r.stdout.strip() if r.returncode == 0 else ""


def fetch(pin: Pin, cache_root: Path, reverify: bool = False, git: str = "git") -> str:
    """Make the pin's exact commit present in the cache. Returns "cached" (reused, nothing contacted) or
    "fetched". Raises Metal360Error (exit 5) if it cannot be fetched or does not verify."""
    parts = urlsplit(pin.repo)
    if parts.username or parts.password:
        raise Metal360Error(f"Pin '{pin.name}' repo must not contain credentials; metal360 uses your own git login.",
                            Exit.DEPENDENCY)
    dest = pin.cache_dir(cache_root)
    if pin.is_fetched(cache_root):
        if not reverify or _head(dest, git) == pin.commit:
            return "cached"
        shutil.rmtree(dest)  # stamped but wrong: ours to replace
    elif dest.exists():
        raise Metal360Error(f"{dest} exists but was never verified; remove it and run `metal360 deps fetch` again.",
                            Exit.DEPENDENCY)
    tmp = dest.with_name(dest.name + ".part")
    if tmp.exists():
        shutil.rmtree(tmp)
    tmp.mkdir(parents=True)

    def fail(what: str, r: subprocess.CompletedProcess | None = None) -> Metal360Error:
        detail = (r.stderr.strip().splitlines() or [""])[-1] if r else ""
        shutil.rmtree(tmp, ignore_errors=True)
        return Metal360Error(
            f"Pinned {pin.name} commit {pin.commit[:8]} {what} from {pin.repo}. If the repository is private, check "
            f"that `git ls-remote {pin.repo}` works with your own git login (for GitHub: gh auth login)."
            + (f" git said: {detail}" if detail else ""), Exit.DEPENDENCY)

    for step in (["init", "-q"], ["fetch", "-q", "--depth", "1", pin.repo, pin.commit],
                 ["checkout", "-q", "--detach", "FETCH_HEAD"]):
        r = _git(step, tmp, git)
        if r.returncode != 0:
            raise fail("could not be fetched" if step[0] != "init" else "could not be set up", r)
    if _head(tmp, git) != pin.commit:
        raise fail("did not verify (the fetched commit differs)")
    if (tmp / ".gitmodules").is_file():
        r = _git(["submodule", "update", "-q", "--init", "--depth", "1"], tmp, git)
        if r.returncode != 0:
            raise fail("has submodules that could not be fetched", r)
    (tmp / STAMP).write_text(pin.commit + "\n")
    tmp.replace(dest)
    return "fetched"


def fetch_all(all_pins: dict[str, Pin], cache_root: Path, reverify: bool = False, only: str | None = None,
              git: str = "git") -> dict[str, str]:
    return {n: fetch(p, cache_root, reverify, git) for n, p in all_pins.items() if only in (None, n)}
