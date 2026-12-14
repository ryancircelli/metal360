# SPDX-License-Identifier: 0BSD
"""Code the recompiler left out. Between two generated functions the image can hold code nobody registered
(a tail-call stub, a jump pad); the game reaches it through a call, a branch or a stored pointer and then
dies with "call to invalid or unregistered function". A gap is derived when the bytes between a function's
last instruction and the next function start are not padding and something points at the gap start."""

from __future__ import annotations

import re
import struct
from pathlib import Path

from .derive import Derivation, _hex
from .model import Image, recomp_sources

FUNC_RE = re.compile(r"^DEFINE_REX_FUNC\((\w+)\)")
CALL_RE = re.compile(r"sub_([0-9A-Fa-f]{8})\(ctx, base\)")
BRANCH_RE = re.compile(r"// (?:bl?|b[a-z]+)\S* (?:cr\d,)?0x([0-9A-Fa-f]{8})\s*$")
MAP_RE = re.compile(r"^\s*\{ 0x([0-9A-Fa-f]{8}), \w+ \}", re.M)
# Primary opcodes of PowerPC instructions that compile-time code uses; anything else cannot be code.
CODE_OPCODES = frozenset({4, 7, 8, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 23, 24, 25, 26, 27, 28, 29,
                          31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51,
                          52, 53, 54, 55, 56, 58, 59, 60, 62, 63})
TERMINATORS = (0x4E800020, 0x4E800420)  # blr, bctr
ERR_RE = re.compile(r"// (?:ERROR: (?:conditional )?branch to unknown address|FATAL: unresolved function) 0x([0-9A-Fa-f]{8})")
PADDING_WORDS = (0, 0x60000000)  # zero fill and nop


def derive_gaps(codegen_dir: Path, img: Image | None) -> Derivation:
    """Code the SDK's own discovery never reached: a 4-aligned code address that something points at (a stored
    pointer in the image, or a call/branch in generated code), that is neither a registered entry nor a label inside
    a generated function, and that follows a word which ends code (blr, bctr, plain jump) or padding."""
    if img is None or img.bytes is None:
        return Derivation("gaps", "underivable", "the image bytes are not available (codegen left no image.bin)")
    data, base = img.bytes, img.image_base
    mapped: set[int] = set()
    labels: set[int] = set()
    refs: set[int] = set()
    label_re = re.compile(r"^loc_([0-9A-Fa-f]{8}):", re.M)
    for p in codegen_dir.glob("*_init.cpp"):
        mapped.update(int(m.group(1), 16) for m in MAP_RE.finditer(p.read_text(encoding="utf-8", errors="replace")))
    count: dict[int, int] = {}   # function -> generated instruction lines
    for p in recomp_sources(codegen_dir):
        text = p.read_text(encoding="utf-8", errors="replace")
        cur = None
        for line in text.split("\n"):
            m = FUNC_RE.match(line)
            if m:
                n = m.group(1)
                cur = int(n[4:], 16) if n.startswith("sub_") else None
                if cur is not None:
                    count[cur] = 0
            elif cur is not None and line.startswith("\t// ") and not ERR_RE.search(line):
                count[cur] += 1
        labels.update(int(m.group(1), 16) for m in label_re.finditer(text))
        for line in text.split("\n"):
            m = BRANCH_RE.search(line)
            if m and line.startswith("\t// "):
                refs.add(int(m.group(1), 16))
        refs.update(int(c.group(1), 16) for c in CALL_RE.finditer(text))
    for off in range(0, len(data) - 3, 4):
        v = struct.unpack_from(">I", data, off)[0]
        if img.in_code(v) and v % 4 == 0 and not img.in_code(img.image_base + off):
            refs.add(v)
    starts = sorted(mapped)
    # Code right after a function's last instruction that nothing points at statically (reached by a computed
    # target) is also unregistered: the function's own end is where the generated body stops.
    refs.update(a + 4 * n for a, n in count.items() if n)
    rows: dict[int, dict] = {}
    for t in sorted(refs):
        if t in mapped or t in labels or not img.in_code(t) or not img.in_image(t - 4):
            continue
        nxt = min((m for m in starts if m > t), default=t + 4)
        prev = struct.unpack_from(">I", data, t - 4 - base)[0]
        if not (prev in PADDING_WORDS or _ends_function(prev, t - 4, nxt)):
            continue
        end = t
        while end < nxt:
            w = struct.unpack_from(">I", data, end - base)[0]
            if (w >> 26) not in CODE_OPCODES and w not in PADDING_WORDS:
                break
            end += 4
            if _ends_function(w, end - 4, nxt):
                break
        if end == t or struct.unpack_from(">I", data, t - base)[0] in PADDING_WORDS:
            continue
        last = struct.unpack_from(">I", data, end - 4 - base)[0]
        owner = max((m for m in starts if m < t), default=None)
        if owner is not None and last >> 26 == 18 and last & 3 == 0:
            off = last & 0x03FFFFFC
            if off & 0x02000000:
                off -= 0x04000000
            if owner <= end - 4 + off < t:
                # the region jumps back into the function above: it is that function's tail, so the function
                # grows over it and the jump stays a local branch
                t = owner
        rows[t] = {"address": _hex(t), "end": _hex(max(end, int(rows[t]["end"], 16) if t in rows else 0)), "referenced": True}
    return Derivation("gaps", "derived", data={"functions": [rows[a] for a in sorted(rows)], "count": len(rows)})


def _ends_function(w: int, at: int, limit: int) -> bool:
    """True when word w at address at ends a function; a plain jump forward into the region (before limit) does not."""
    if w in TERMINATORS:
        return True
    if w >> 26 == 18 and w & 3 == 0:
        off = w & 0x03FFFFFC
        if off & 0x02000000:
            off -= 0x04000000
        if w & 2:
            return True
        return not (0 < off and at + off < limit)
    return False


def render_gaps_toml(d: Derivation) -> str:
    """Every region is a standalone entry that ends where the next entry starts: the SDK's own discovery grows a
    function over the blocks it reaches, so entries only have to mark the starts. (Parent-scoped chunks make the
    SDK emit gotos to labels that live in another function.)"""
    out = ["# SPDX-License-Identifier: 0BSD", "# Generated by metal360 (analysis/gaps.json). Do not edit.", "[functions]"]
    rows = sorted((int(r["address"], 16), int(r["end"], 16)) for r in d.data["functions"] if r["referenced"])
    for i, (a, e) in enumerate(rows):
        if i + 1 < len(rows) and rows[i + 1][0] < e:
            e = rows[i + 1][0]
        if e > a:
            out.append(f'"0x{a:08X}" = {{ end = 0x{e:08X} }}')
    return "\n".join(out) + "\n"
