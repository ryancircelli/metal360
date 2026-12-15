# SPDX-License-Identifier: 0BSD
"""Additional game media and content installers, using only the shared format readers."""
from __future__ import annotations

import contextlib
import hashlib
import struct
from dataclasses import dataclass, field
from pathlib import Path

from . import identify, layout
from .errors import Exit, Metal360Error
from .formats import xex
from .formats.errors import FormatError
from .formats.stfs import CONTENT_MARKETPLACE, CONTENT_TITLE_UPDATE, HEADER_READ, MAGICS, read_stfs_header
from .formats.xdvdfs import Xdvdfs


class Source:
    """Stream files from a folder or image without extracting a whole installer disc."""
    def __init__(self, path: Path):
        self.path = Path(path)
        self.disc = None if self.path.is_dir() else Xdvdfs(self.path)
        if self.disc:
            try:
                self.files = {e.path: e for e in self.disc.walk() if not e.is_dir}
            except BaseException:
                self.disc.close()
                raise
        else:
            self.files = {p.relative_to(self.path).as_posix(): p for p in self.path.rglob('*') if p.is_file()}

    def close(self):
        if self.disc:
            self.disc.close()

    def read(self, name: str, limit: int) -> bytes:
        if self.disc:
            return self.disc.read_file(self.files[name], limit)
        with self.files[name].open('rb') as f:
            return f.read(limit)

    def digest(self, name: str) -> str:
        return self.disc.hash_file(self.files[name]) if self.disc else layout.sha256_file(self.files[name])

    def executable_digest(self) -> str:
        """Compare executables allowing only the execution-info disc-number byte to differ.

        All code, memory layout and other XEX metadata must still be byte-identical.
        The loaded boot header keeps its original number for the SDK's BootDisc().
        """
        name = next(n for n in self.files if n.lower() == 'default.xex')
        head = xex.read_header(lambda n: self.read(name, n))
        count = struct.unpack_from('>I', head, 20)[0]
        number_offset = next(struct.unpack_from('>I', head, 28 + i * 8)[0] + 18
                             for i in range(count)
                             if struct.unpack_from('>I', head, 24 + i * 8)[0] == 0x00040006)
        def chunks():
            if self.disc:
                yield from self.disc.iter_file(self.files[name])
            else:
                with self.files[name].open('rb') as f:
                    while data := f.read(4 << 20):
                        yield data
        h = hashlib.sha256()
        offset = 0
        for data in chunks():
            if offset <= number_offset < offset + len(data):
                at = number_offset - offset
                data = data[:at] + b'\0' + data[at + 1:]
            h.update(data)
            offset += len(data)
        return h.hexdigest()

    def copy(self, name: str, dest: Path):
        dest.parent.mkdir(parents=True, exist_ok=True)
        if self.disc:
            self.disc.copy_file(self.files[name], dest)
        else:
            layout.clone_or_copy(self.files[name], dest)


@contextlib.contextmanager
def source(path: Path):
    s = None
    try:
        s = Source(path)
        yield s
    except (OSError, FormatError) as e:
        raise Metal360Error(f'Cannot read additional disc {path}: {e}.', Exit.INPUT_REFUSED) from e
    finally:
        if s:
            s.close()


@dataclass
class Content:
    source: str
    file: str
    kind: str
    name: str


@dataclass
class Plan:
    games: list[identify.Identity] = field(default_factory=list)
    content: list[Content] = field(default_factory=list)
    installers: list[str] = field(default_factory=list)


def plan(boot: identify.Identity, paths: list[Path], keys=None) -> Plan:
    """Classify from headers before copying or building anything; never run an installer."""
    result = Plan()
    numbers = {boot.disc_number}
    boot_code_digest = None
    for path in paths:
        if not path.exists():
            raise Metal360Error(f'--disc {path} does not exist.', Exit.INPUT_REFUSED)
        with source(path) as src:
            packages = []
            installer = any(n.lower() == 'expansioninstaller.ini' for n in src.files)
            for name in sorted(src.files):
                low = name.lower()
                if not (low.startswith('content/') or low in ('title_update.bin', '$titleupdate')):
                    continue
                head = src.read(name, HEADER_READ)
                if head[:4] not in MAGICS:
                    continue
                h = read_stfs_header(head)
                if h.title_id == boot.title_id and h.content_type in (CONTENT_MARKETPLACE, CONTENT_TITLE_UPDATE):
                    kind = 'dlc' if h.content_type == CONTENT_MARKETPLACE else 'title-update'
                    packages.append(Content(str(path.resolve()), name, kind, h.display_name))
            try:
                ident = identify.read_identity(path)
            except Metal360Error:
                if not packages:
                    raise
                ident = None
            if packages and (installer or ident is None or ident.title_id != boot.title_id or ident.disc_count <= 1):
                result.content.extend(packages)
                result.installers.append(str(path.resolve()))
                continue
            if ident is None or ident.title_id != boot.title_id:
                found = ident.title_id if ident else 'no title ID'
                raise Metal360Error(f'--disc {path} is title {found}, not {boot.title_id}, and contains no matching add-ons.',
                                    Exit.INPUT_REFUSED)
            n = ident.disc_number
            if not 1 <= n <= ident.disc_count or ident.disc_count != boot.disc_count:
                raise Metal360Error(f'--disc {path} has disc {n}/{ident.disc_count}; boot disc is '
                                    f'{boot.disc_number}/{boot.disc_count}. Disc numbering must agree.', Exit.INPUT_REFUSED)
            if n in numbers:
                raise Metal360Error(f'--disc {path} duplicates disc number {n}.', Exit.INPUT_REFUSED)
            if ident.executable_sha256 != boot.executable_sha256:
                if boot_code_digest is None:
                    with source(Path(boot.input)) as boot_src:
                        boot_code_digest = boot_src.executable_digest()
                same_code = src.executable_digest() == boot_code_digest
                if not same_code and keys:
                    same_code = _same_image(Path(boot.input), path, keys())
            else:
                same_code = True
            if not same_code:
                raise Metal360Error(f'--disc {path} disc {n} has a different default.xex '
                                    f'({ident.executable_sha256}); this SDK cannot hand off a disc swap to a separately '
                                    'recompiled executable yet. Supply discs with identical executables or update the SDK.',
                                    Exit.INPUT_REFUSED)
            numbers.add(n)
            result.games.append(ident)
    return result


MAX_IMAGE_DIFF = 4  # shortcut: a few data bytes (e.g. a disc-number string) may differ; upgrade to a per-package allow-list


def _same_image(boot_path: Path, other: Path, keys) -> bool:
    """Decrypted executables with identical layout, differing in at most MAX_IMAGE_DIFF bytes."""
    from .formats import xex_image
    images = []
    for p in (boot_path, other):
        with source(p) as src:
            name = next(n for n in src.files if n.lower() == 'default.xex')
            data = b''.join(src.disc.iter_file(src.files[name])) if src.disc else src.files[name].read_bytes()
        images.append(xex_image.extract_image(data, keys))
    a, b = images
    return len(a) == len(b) and sum(x != y for x, y in zip(a, b)) <= MAX_IMAGE_DIFF


def extract_content(plan: Plan, directory: Path) -> tuple[list[Path], list[Path]]:
    """Only the selected STFS files are staged, with unique names across installer discs."""
    dlc, updates = [], []
    for i, item in enumerate(plan.content):
        # Each package keeps its original filename (the content manager uses it).
        dest = directory / str(i) / Path(item.file).name
        with source(Path(item.source)) as src:
            if not dest.is_file() or layout.sha256_file(dest) != src.digest(item.file):
                dest.unlink(missing_ok=True)
                src.copy(item.file, dest)
        (dlc if item.kind == 'dlc' else updates).append(dest)
    return dlc, updates


def fingerprints(plan: Plan) -> list[dict]:
    """Include assets, not just XEX hashes, so replacing a data disc invalidates layout."""
    records = []
    for ident in plan.games:
        with source(Path(ident.input)) as src:
            hashes = {n: src.digest(n) for n in sorted(src.files)}
        records.append({'identity': ident.to_json(), 'files': hashes})
    return records


def conflicts(data: Path, boot_number: int, games: list[identify.Identity]) -> list[dict]:
    """Describe overlapping paths with different bytes; each disc retains its own files."""
    seen = {}
    for number, folder in [(boot_number, data / 'game')] + [(i.disc_number, data / f'disc{i.disc_number}') for i in games]:
        for path in folder.rglob('*'):
            if path.is_file():
                seen.setdefault(path.relative_to(folder).as_posix().lower(), []).append((number, path))
    differences = []
    for name, entries in sorted(seen.items()):
        if len(entries) < 2:
            continue
        hashes = {str(n): layout.sha256_file(p) for n, p in entries}
        if len(set(hashes.values())) > 1:
            differences.append({'path': name, 'sha256_by_disc': hashes})
    return differences
