#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""metal360 content-safety scanner.

Blocks game files, Microsoft/console executables, key material, personal
paths/emails/hostnames, signing material, recompiler
output, large binaries, title assets and missing/forbidden licence headers.
Policy: docs/content-safety.md. Runs as a pre-commit hook and in CI.

  scan.py PATH...                 scan these files (pre-commit passes staged files)
  scan.py --all                   scan every file tracked by git (and refuse a top-level packages/ folder)
  scan.py --history A..B          scan every blob added in a commit range
  options: --json, --root DIR, --key-hashes FILE, --asset-hashes FILE, --allow FILE

Exit: 0 clean, 1 findings, 2 usage error.

The scanner holds no key: rule S006 compares SHA-256 of every 16-byte window
against key-hashes.sha256. Its own patterns are written so this file never
matches its own rules."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

HERE = Path(__file__).resolve().parent
MAX_BYTES = 1 << 20  # S007: anything larger is refused unless allow-listed
MAX_SCAN = 4 << 20   # bytes read for content checks of an oversized file

BLOCKED_EXT = {
    ".xex", ".xexp", ".iso", ".xiso", ".god", ".stfs", ".xcp", ".xbe", ".bin", ".nand", ".ecc", ".kv",
    ".xdbf", ".xpr", ".xma", ".wmv", ".bik", ".rpf", ".big", ".xzp", ".xui", ".xur", ".pak", ".ff", ".sabs", ".sabl",
}
ASSET_EXT = {".png", ".jpg", ".jpeg", ".gif", ".bmp", ".tga", ".dds", ".icns", ".ico", ".wav", ".mp3", ".ogg",
             ".flac", ".aac", ".m4a", ".mp4", ".mov", ".ttf", ".otf"}
ASSET_ALLOWED_DIRS = ("docs/", "tests/fixtures/")
GENERATED_NAMES = [re.compile(p) for p in (
    r"(^|/)gaps\.toml$",
    r"_recomp[^/]*\.(cpp|cc|h)$",
    r"(^|/)ppc_[^/]*\.(cpp|cc|h)$",
    r"(^|/)generated/",
)]
SOURCE_EXT = {".py", ".sh", ".c", ".cc", ".cpp", ".h", ".hpp", ".m", ".mm", ".swift", ".cmake", ".metal"}
SOURCE_NAMES = {"CMakeLists.txt"}
ALLOWED_SPDX = {"0BSD", "MIT", "BSD-3-Clause", "BSD-2-Clause", "Apache-2.0", "Zlib", "ISC"}
SPDX_RE = re.compile(r"SPDX-License-Identifier:\s*([A-Za-z0-9.+-]+(?:\s+(?:OR|AND|WITH)\s+[A-Za-z0-9.+-]+)*)")

# Magic numbers, built so this file does not contain them verbatim.
MAGIC_XEX = (b"XE" + b"X2", b"XE" + b"X1")
MAGIC_STFS = (b"CO" + b"N ", b"LI" + b"VE", b"PI" + b"RS")
MAGIC_XBE = b"XB" + b"EH"
DISC_MAGIC = b"MICROSOFT*" + b"XBOX*MEDIA"
DISC_PARTITIONS = (0, 0x18300000, 0x0FD90000, 0x02080000)  # plain, XGD1, XGD2, XGD3
DISC_SECTOR = 32 * 2048

GENERATED_TEXT = [re.compile(p, re.M) for p in (
    r"\bPPC_" r"FUNC(?:_IMPL)?\s*\(",
    r"\b__imp__sub_[0-9A-F]{8}\b",
    r"//\s*recompiled from\b",
    r"/\*\s*8[0-9A-F]{7}:\s",
    r"^\s*8[0-9A-F]{7}:\s+[0-9a-f]{8}\s+[a-z]",   # address: word mnemonic (disassembly listing)
)]
SUB_TOKEN = re.compile(r"\bsub_8[0-9A-F]{7}\b")
SUB_LIMIT = 200
HEX_RUN = re.compile(r"(?:0x[0-9A-Fa-f]{2}[\s,]*){16,}|[0-9A-Fa-f]{32,}")
KEYWORD_LINE = re.compile(r"key|aes|rsa|secret", re.I)

# Public-repo hygiene (S011-S015). Patterns are assembled from pieces so this file never matches itself.
_HOME = "/Us" "ers/" "ryanc"
PERSONAL_PATH = re.compile(rf"{_HOME}(?![\w])|(?<![\w.])/(?:private/)?tm" r"p/bo" r"2(?=[/-])")
PERSONAL_PATH_EXEMPT = re.compile(r"(^|/)(tests?/|test_[^/]*$)")  # fixtures may name paths
TAILNET = re.compile(r"[A-Za-z0-9-]+\.ts" r"\.net\b")
PERSONAL_EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@gmail" r"\.com\b", re.I)
SIGNING_EXT = {".mobileprovision", ".provisionprofile", ".p12", ".pfx", ".cer", ".pem", ".key", ".p8"}
TEAM_ID = re.compile(r"(?i:development_team|team[_-]?id(?:entifier)?)\b[^\n]{0,40}?"
                     r"(?<![A-Z0-9])(?=[A-Z0-9]*\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{10}(?![A-Z0-9])")
PRIVATE_REPO = re.compile(r"github\.com[/:][\w.-]+/[\w.-]+-private(?:\.git)?\b")
SAFETY_DIR = "tools/safety/"


@dataclass(frozen=True)
class Finding:
    path: str
    rule: str
    message: str

    def __str__(self) -> str:
        return f"{self.path}:{self.rule}:{self.message}"


@dataclass
class Config:
    key_hashes: frozenset[str]
    asset_hashes: frozenset[str]
    allow: list[dict]

    def allowed(self, path: str, rule: str, sha256: str) -> bool:
        return any(a.get("path") == path and a.get("rule") == rule and a.get("sha256") == sha256 for a in self.allow)


def _read_hash_list(path: Path) -> frozenset[str]:
    if not path.is_file():
        return frozenset()
    out = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.split("#", 1)[0].strip()
        if line:
            out.add(line.split()[0].lower())
    return frozenset(out)


def load_config(key_hashes: Path, asset_hashes: Path, allow: Path) -> Config:
    allow_list: list[dict] = []
    if allow.is_file():
        allow_list = list(tomllib.loads(allow.read_text(encoding="utf-8")).get("allow", []))
    return Config(_read_hash_list(key_hashes), _read_hash_list(asset_hashes), allow_list)


def _is_text(data: bytes) -> bool:
    if b"\0" in data[:8192]:
        return False
    try:
        data[:MAX_SCAN].decode("utf-8")
    except UnicodeDecodeError as e:
        return e.start > len(data[:MAX_SCAN]) - 4  # truncated multibyte at the cut
    return True


def _windows_hit(blob: bytes, hashes: frozenset[str]) -> bool:
    if not hashes or len(blob) < 16:
        return False
    for i in range(len(blob) - 15):
        if hashlib.sha256(blob[i:i + 16]).hexdigest() in hashes:
            return True
    return False


def _hex_blobs(text: str):
    for m in HEX_RUN.finditer(text):
        digits = re.sub(r"0x|[\s,]", "", m.group(0))
        if len(digits) % 2:
            digits = digits[:-1]
        try:
            yield bytes.fromhex(digits)
        except ValueError:
            continue


def scan_blob(path: str, data: bytes, cfg: Config, size: int | None = None) -> list[Finding]:
    """Scan one file's bytes. `path` is repo-relative with forward slashes."""
    size = len(data) if size is None else size
    findings: list[Finding] = []
    sha = hashlib.sha256(data).hexdigest()
    p = PurePosixPath(path)
    ext = p.suffix.lower()

    def add(rule: str, msg: str) -> None:
        if not cfg.allowed(path, rule, sha):
            findings.append(Finding(path, rule, msg))

    head = data[:16]
    if head.startswith(MAGIC_XEX):
        add("S001", "Xbox 360 executable (XEX); game files never go in the repo")
    if head[:4] in MAGIC_STFS:
        add("S002", "Xbox 360 STFS package (DLC/title update/save); never commit")
    for base in DISC_PARTITIONS:
        off = base + DISC_SECTOR
        if len(data) >= off + len(DISC_MAGIC) and data[off:off + len(DISC_MAGIC)] == DISC_MAGIC:
            add("S003", "Xbox disc image; never commit")
            break
    if head.startswith(MAGIC_XBE):
        add("S004", "Xbox executable (XBE); never commit")
    elif head.startswith(b"MZ") and len(data) >= 0x40:
        pe = int.from_bytes(data[0x3C:0x40], "little")
        if 0 < pe < len(data) - 4 and data[pe:pe + 4] == b"PE\0\0":
            add("S004", "Windows/Xbox PE executable; never commit")

    if ext in BLOCKED_EXT:
        add("S005", f"blocked file type {ext}")
    for rx in GENERATED_NAMES:
        if rx.search(path):
            add("S005", "file name of recompiler output; generated code is never committed")
            break

    text = data.decode("utf-8", "replace") if _is_text(data) else None
    if cfg.key_hashes:
        hit = _windows_hit(data[:MAX_SCAN], cfg.key_hashes)
        if not hit and text is not None:
            hit = any(_windows_hit(b, cfg.key_hashes) for b in _hex_blobs(text))
        if hit:
            add("S006", "known console key material; never commit keys")
    if text is not None:
        for n, line in enumerate(text.splitlines(), 1):
            if KEYWORD_LINE.search(line) and re.search(r"(?<![0-9A-Fa-f])[0-9A-Fa-f]{32}(?![0-9A-Fa-f])", line) \
                    and not re.search(r"[0-9a-f]{40,}", line):
                add("S006", f"line {n}: 128-bit hex value next to a key word; keys never go in the repo "
                            "(allow-list it in tools/safety/allow.toml if it is not a key)")
                break

    if size > MAX_BYTES and text is None:
        add("S007", f"binary file of {size} bytes (> {MAX_BYTES}); large binaries need an allow.toml entry")
    elif size > MAX_BYTES:
        add("S007", f"file of {size} bytes (> {MAX_BYTES}); split it or allow-list it")

    if text is not None:
        for rx in GENERATED_TEXT:
            if rx.search(text):
                add("S008", "looks like recompiler output or a disassembly listing")
                break
        else:
            if len(SUB_TOKEN.findall(text)) > SUB_LIMIT:
                add("S008", f"more than {SUB_LIMIT} sub_8xxxxxxx symbols; looks like recompiler output")

    if sha in cfg.asset_hashes:
        add("S009", "matches a known game asset hash")
    elif ext in ASSET_EXT and not path.startswith(ASSET_ALLOWED_DIRS):
        add("S009", f"{ext} media outside docs/ or tests/fixtures/; game assets never go in the repo")

    if ext in SIGNING_EXT:
        add("S014", f"signing material ({ext}); certificates and profiles never go in the repo")
    if text is not None and not path.startswith(SAFETY_DIR):
        def first(rx: re.Pattern) -> int | None:
            for n, line in enumerate(text.splitlines(), 1):
                if rx.search(line):
                    return n
            return None
        n = None if PERSONAL_PATH_EXEMPT.search(path) else first(PERSONAL_PATH)
        if n:
            add("S011", f"line {n}: personal workstation path; use a relative path or an env var")
        if n := first(TAILNET):
            add("S012", f"line {n}: Tailscale hostname; never publish a tailnet name")
        if n := first(PERSONAL_EMAIL):
            add("S013", f"line {n}: personal email address; use a noreply address")
        exempt = PERSONAL_PATH_EXEMPT.search(path)  # test fixtures spell out IDs and repo URLs
        if not exempt and (n := first(TEAM_ID)):
            add("S014", f"line {n}: Apple signing team ID; read it from the environment")
        if not exempt and (n := first(PRIVATE_REPO)):
            add("S015", f"line {n}: reference to a private repository")

    if (ext in SOURCE_EXT or p.name in SOURCE_NAMES) and text is not None:
        first = "\n".join(text.splitlines()[:5])
        m = SPDX_RE.search(first)
        if not m:
            add("S010", "missing SPDX-License-Identifier in the first 5 lines")
        else:
            ids = set(re.split(r"\s+(?:OR|AND|WITH)\s+", m.group(1)))
            bad = sorted(ids - ALLOWED_SPDX)
            if bad:
                add("S010", f"licence {', '.join(bad)} is not allowed in this repository")
    return findings


def _git(root: Path, *args: str, binary: bool = False):
    p = subprocess.run(["git", "-C", str(root), *args], capture_output=True, check=True)
    return p.stdout if binary else p.stdout.decode()


def scan_paths(root: Path, paths: list[str], cfg: Config) -> list[Finding]:
    out: list[Finding] = []
    for rel in paths:
        f = root / rel
        if not f.is_file() or f.is_symlink():
            continue
        size = f.stat().st_size
        with f.open("rb") as fh:
            data = fh.read(MAX_SCAN)
        out += scan_blob(PurePosixPath(Path(rel).as_posix()).as_posix(), data, cfg, size)
    return out


def scan_history(root: Path, rng: str, cfg: Config) -> list[Finding]:
    """Every blob added or modified in the commits of `rng`."""
    out: list[Finding] = []
    seen: set[str] = set()
    log = _git(root, "log", "--format=%H", rng)
    for commit in log.split():
        diff = _git(root, "diff-tree", "-r", "--no-commit-id", "--diff-filter=AMR", "--root", commit)
        for line in diff.splitlines():
            meta, _, rel = line.partition("\t")
            parts = meta.split()
            if len(parts) < 4 or parts[1] == "120000" or parts[1] == "160000":
                continue
            blob = parts[3]
            if blob in seen:
                continue
            seen.add(blob)
            size = int(_git(root, "cat-file", "-s", blob).strip())
            data = _git(root, "cat-file", "blob", blob, binary=True)[:MAX_SCAN]
            out += [Finding(f"{rel}@{commit[:10]}", f.rule, f.message) for f in scan_blob(rel, data, cfg, size)]
    return out


def check_no_packages_dir(root: Path) -> list[Finding]:
    """S016: Metal360 has no per-game packages. A top-level packages/ folder is a workaround; fix the core instead."""
    if (root / "packages").exists():
        return [Finding("packages", "S016", "a top-level packages/ folder is not allowed: Metal360 builds every game "
                        "generically, so fix the bug in src/metal360 (or add a compat/ or opt-in patches/ entry) "
                        "instead of adding a per-game package")]
    return []


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="metal360 content-safety scanner")
    ap.add_argument("paths", nargs="*")
    ap.add_argument("--all", action="store_true", help="scan every tracked file")
    ap.add_argument("--history", metavar="RANGE", help="scan every blob added in a git range, e.g. v0.1.0..HEAD")
    ap.add_argument("--root", type=Path, default=Path.cwd())
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--key-hashes", type=Path, default=HERE / "key-hashes.sha256")
    ap.add_argument("--asset-hashes", type=Path, default=HERE / "known-assets.sha256")
    ap.add_argument("--allow", type=Path, default=HERE / "allow.toml")
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        return 0 if e.code == 0 else 2
    if not (args.paths or args.all or args.history):
        print("scan.py: give paths, --all or --history.", file=sys.stderr)
        return 2
    cfg = load_config(args.key_hashes, args.asset_hashes, args.allow)
    root = args.root.resolve()
    try:
        findings: list[Finding] = []
        if args.all:
            findings += check_no_packages_dir(root)
            findings += scan_paths(root, _git(root, "ls-files", "-z").split("\0")[:-1], cfg)
        if args.history:
            findings += scan_history(root, args.history, cfg)
        if args.paths:
            rels = []
            for p in args.paths:
                ap_ = Path(p)
                rels.append(str(ap_.resolve().relative_to(root)) if ap_.is_absolute() else p)
            findings += scan_paths(root, rels, cfg)
    except subprocess.CalledProcessError as e:
        print(f"scan.py: git failed: {e.stderr.decode().strip()}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps([f.__dict__ for f in findings], indent=2))
    else:
        for f in findings:
            print(f)
        if findings:
            print(f"\n{len(findings)} finding(s). Policy: docs/content-safety.md", file=sys.stderr)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
