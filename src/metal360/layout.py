# SPDX-License-Identifier: 0BSD
"""Build stage 5 (design stage "lay out data"): game files, DLC and title
updates into <work>/data. Inputs are never modified or moved. Folder inputs and
STFS packages are placed with APFS clones (clonefile), never hard links; on a
volume without clone support files are copied and the caller is told."""

from __future__ import annotations

import ctypes
import ctypes.util
import hashlib
import json
import os
import shutil
import struct
from dataclasses import asdict, dataclass, field
from pathlib import Path

from metal360.errors import Exit, Metal360Error
from metal360.formats.errors import FormatError
from metal360.formats.stfs import (CONTENT_MARKETPLACE, CONTENT_TITLE_UPDATE, HEADER_READ,
                                   MAGICS, StfsHeader, StfsPackage, read_stfs_header)
from metal360.formats.xdvdfs import Xdvdfs

_libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.dylib", use_errno=True)
_clonefile = getattr(_libc, "clonefile", None)


def clone(src: Path, dst: Path) -> bool:
    """APFS clone src to dst (file or directory tree). False when the volume cannot clone."""
    if _clonefile is None:
        return False
    return _clonefile(os.fsencode(src), os.fsencode(dst), 0) == 0


def content_header(file_name: str, h: StfsHeader, title_id: int) -> bytes:
    """XCONTENT_AGGREGATE_DATA (0x148 bytes, big-endian) plus a host-order licence mask when non-zero."""
    mask = 0
    for _, bits, flags in h.licences:
        if flags:
            mask |= bits
    mask &= 0xFFFFFFFF
    name = h.display_name.encode("utf-16-be")[:254].ljust(256, b"\0")
    fname = file_name.encode("ascii", "replace")[:42].ljust(44, b"\0")  # 42 chars + 2 padding bytes
    out = struct.pack(">II", 1, CONTENT_MARKETPLACE) + name + fname + b"\0" * 4 + struct.pack(">QI", 0, title_id) + b"\0" * 4
    return out + struct.pack("<I", mask) if mask else out


def clone_or_copy(src: Path, dst: Path) -> bool:
    """Returns True if cloned, False if copied."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    if clone(src, dst):
        return True
    if src.is_dir():
        shutil.copytree(src, dst)
    else:
        shutil.copy2(src, dst)
    return False


def sha256_file(path: Path, chunk: int = 4 << 20) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while buf := f.read(chunk):
            h.update(buf)
    return h.hexdigest()


@dataclass
class PackageRecord:
    path: str
    sha256: str
    kind: str            # "dlc" or "title-update"
    title_id: str
    name: str
    version: int
    base_version: int
    content_type: int
    media_id: str = ""
    licence_entries: int = 0
    placed_as: str = ""


@dataclass
class Selection:
    dlc: list[PackageRecord] = field(default_factory=list)
    title_update: PackageRecord | None = None
    notes: list[str] = field(default_factory=list)   # skipped/superseded, one sentence each
    cloned: bool = True


def _stfs_candidates(path: Path) -> tuple[list[Path], bool]:
    """A package file, or the STFS files in a folder (and one level of subfolders). Second item: explicit file."""
    if path.is_file():
        return [path], True
    if not path.is_dir():
        raise Metal360Error(f"{path} does not exist.", Exit.INPUT_REFUSED)
    found = []
    for child in sorted(path.iterdir()):
        if child.is_file():
            found.append(child)
        elif child.is_dir():
            found += [c for c in sorted(child.iterdir()) if c.is_file()]
    return found, False


def _peek_header(path: Path) -> StfsHeader | None:
    try:
        with open(path, "rb") as f:
            head = f.read(HEADER_READ)
    except OSError:
        return None
    if head[:4] not in MAGICS:
        return None
    try:
        return read_stfs_header(head)
    except FormatError:
        return None


def select_packages(title_id: str, dlc_paths: list[Path], update_paths: list[Path], strict: bool) -> Selection:
    """Read headers only and decide what to lay out. Refusals are Metal360Error (exit 4)."""
    sel = Selection()
    found: list[tuple[Path, StfsHeader, str]] = []
    for kind, paths in (("dlc", dlc_paths), ("title-update", update_paths)):
        for p in paths:
            cands, explicit = _stfs_candidates(Path(p))
            ok = 0
            for c in cands:
                h = _peek_header(c)
                if h is None:
                    if explicit:
                        raise Metal360Error(f"{c} is not an STFS package (CON, LIVE or PIRS).", Exit.INPUT_REFUSED)
                    continue
                ok += 1
                found.append((c, h, kind))
            if not explicit and ok == 0:
                raise Metal360Error(f"{p} contains no STFS packages.", Exit.INPUT_REFUSED)

    def skip(msg: str) -> None:
        if strict:
            raise Metal360Error(msg + " (refused because of --strict).", Exit.INPUT_REFUSED)
        sel.notes.append(msg + ".")

    seen_hashes: set[str] = set()
    updates: list[PackageRecord] = []
    for path, h, kind in found:
        if h.title_id != title_id:
            what = "title update" if kind == "title-update" else "DLC"
            skip(f"{path.name} is {what} for title {h.title_id}, not {title_id}; skipped")
            continue
        want = CONTENT_TITLE_UPDATE if kind == "title-update" else CONTENT_MARKETPLACE
        if h.content_type != want:
            label = "a title update" if h.content_type == CONTENT_TITLE_UPDATE else f"content type {h.content_type:08X}"
            skip(f"{path.name} is {label}, not {'a title update' if want == CONTENT_TITLE_UPDATE else 'marketplace DLC'}; skipped")
            continue
        digest = sha256_file(path)
        if digest in seen_hashes:
            skip(f"{path.name} duplicates a package already given; skipped")
            continue
        seen_hashes.add(digest)
        rec = PackageRecord(str(path), digest, kind, h.title_id, h.display_name or path.name, h.version,
                            h.base_version, h.content_type, h.media_id, len(h.licences))
        (updates if kind == "title-update" else sel.dlc).append(rec)
    if updates:
        # Design says "highest base version wins"; a package's own version is what orders updates, base version breaks ties.
        updates.sort(key=lambda r: (r.version, r.base_version), reverse=True)
        sel.title_update = updates[0]
        for r in updates[1:]:
            sel.notes.append(f"{Path(r.path).name} (version {r.version}) is older than {Path(updates[0].path).name} "
                             f"(version {updates[0].version}); not used.")
    return sel


def _stamp(ident, sel: Selection, extra_media=None) -> str:
    h = hashlib.sha256()
    h.update(json.dumps({"exe": ident.executable_sha256, "title": ident.title_id,
                         "dlc": [r.sha256 for r in sel.dlc],
                         "tu": sel.title_update.sha256 if sel.title_update else None,
                         "input": ident.input, "kind": ident.kind, "extra_media": extra_media}, sort_keys=True).encode())
    return h.hexdigest()


def _lay_game(input_path: Path, kind: str, game_dir: Path) -> bool:
    if kind == "folder":
        return clone_or_copy(input_path, game_dir)
    game_dir.mkdir(parents=True)
    with Xdvdfs(input_path) as disc:
        for e in disc.walk():
            target = game_dir / e.path
            if e.is_dir:
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                disc.copy_file(e, target)
    return True


def lay_out(ident, sel: Selection, work: Path, media=None) -> dict:
    """Build <work>/data/{game,content,update}; returns the layout record (also written to data.json).

    Skipped when data.json carries the same stamp. Built beside the old tree and swapped in."""
    data, record_path = work / "data", work / "data.json"
    from . import discs
    media = media or discs.Plan()
    extra_media = discs.fingerprints(media)
    stamp = _stamp(ident, sel, extra_media)
    if record_path.is_file() and data.is_dir():
        try:
            old = json.loads(record_path.read_text())
            if old.get("stamp") == stamp:
                old["skipped"] = True
                return old
        except (OSError, ValueError):
            pass
    tmp = work / "data.tmp"
    try:
        if tmp.exists():
            shutil.rmtree(tmp)
        tmp.mkdir(parents=True)
        cloned = _lay_game(Path(ident.input), ident.kind, tmp / "game")
        for disc in media.games:
            cloned = _lay_game(Path(disc.input), disc.kind, tmp / f"disc{disc.disc_number}") and cloned
        differing_files = discs.conflicts(tmp, ident.disc_number, media.games) if media.games else []
        tid = ident.title_id
        for rec in sel.dlc:
            src = Path(rec.path)
            # The SDK's content manager lists and mounts each package as an unpacked folder.
            dest = tmp / "content" / "0000000000000000" / tid / f"{CONTENT_MARKETPLACE:08X}" / src.name
            try:
                with StfsPackage(src) as pkg:
                    pkg.extract(dest)
                    header = content_header(src.name, pkg.header, int(tid, 16))
            except FormatError as e:
                raise Metal360Error(f"{src.name}: {e}; it cannot be used as DLC.", Exit.INPUT_REFUSED) from e
            hdr = tmp / "content" / "0000000000000000" / tid / "Headers" / f"{CONTENT_MARKETPLACE:08X}" / (src.name + ".header")
            hdr.parent.mkdir(parents=True, exist_ok=True)
            hdr.write_bytes(header)
            rec.placed_as = str(dest.relative_to(tmp))
        (tmp / "update").mkdir(exist_ok=True)
        if sel.title_update:
            try:
                with StfsPackage(Path(sel.title_update.path)) as pkg:
                    written = pkg.extract(tmp / "update")
            except FormatError as e:
                raise Metal360Error(f"{Path(sel.title_update.path).name}: {e}; it cannot be used as a title update.",
                                    Exit.INPUT_REFUSED) from e
            # The SDK applies <exe>p when it loads <exe>, in codegen and at run time, so the update's
            # executable patches go beside the game's executables or the update's code is never used.
            for f in written:
                if f.suffix.lower() == ".xexp":
                    clone_or_copy(f, tmp / "game" / f.relative_to(tmp / "update"))
            sel.title_update.placed_as = "update"
        record = {"stamp": stamp, "title_id": tid, "cloned": cloned,
                  "dlc": [asdict(r) for r in sel.dlc],
                  "title_update": asdict(sel.title_update) if sel.title_update else None,
                  "notes": sel.notes, "skipped": False,
                  "boot_disc": ident.disc_number, "discs": extra_media,
                  "install_discs": media.installers, "disc_conflicts": differing_files}
        if data.exists():
            shutil.rmtree(data)
        os.replace(tmp, data)
        record_path.write_text(json.dumps(record, indent=2))
        return record
    except Metal360Error:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    except FormatError as e:
        shutil.rmtree(tmp, ignore_errors=True)
        raise Metal360Error(f"{ident.input}: {e}; this is not a game metal360 can read.", Exit.INPUT_REFUSED) from e
    except OSError as e:
        shutil.rmtree(tmp, ignore_errors=True)
        raise Metal360Error(f"Could not write {work}: {e.strerror}.", Exit.INSTALL) from e
