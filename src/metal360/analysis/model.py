# SPDX-License-Identifier: 0BSD
"""Reads the C++ the recompiler emits and extracts the per-function facts every derivation needs.

Written from the shape of the generated code (the `// mnemonic` comment before each instruction's lines, the
`ctx.rN` register accessors, the REX_LOAD_*/REX_STORE_* macros, labels, gotos, calls) and nothing else. One scan
of each source file produces a `Func` record per guest function; the derivations in the sibling modules only
look at those records, so a scan is the single expensive step and runs in parallel per file."""

from __future__ import annotations

import re
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

FUNC_RE = re.compile(r"^DEFINE_REX_FUNC\((sub_([0-9A-Fa-f]+)|[A-Za-z_][A-Za-z_0-9]*)\)")
LABEL_RE = re.compile(r"^(loc_[0-9A-Fa-f]+):")
GOTO_RE = re.compile(r"goto (loc_[0-9A-Fa-f]+);")
COMMENT_RE = re.compile(r"^\t// (\S+)")
CALL_RE = re.compile(r"^\t(?:REX_MUSTTAIL return )?(__imp__)?([A-Za-z_][A-Za-z_0-9]*)\(ctx, base\);")
LR_RE = re.compile(r"^\tctx\.lr = (0x[0-9A-Fa-f]+);")
LOAD_RE = re.compile(r"REX_LOAD_(U8|U16|U32|U64|MM_U32)\((ctx\.r(\d+)\.u32 \+ (-?\d+)|ea)\)")
STORE_RE = re.compile(r"REX_STORE_(U8|U16|U32|U64|MM_U32)\((ctx\.r(\d+)\.u32 \+ (-?\d+)|ea),\s*(?:ctx\.)?r(\d+)\.")  # value: ctx.rN or a local rN
CMPLW_RE = re.compile(r"\.[Cc]ompare<(?:uint32_t|u32)>\((?:ctx\.)?r(\d+)\.u32, (?:ctx\.)?r(\d+)\.u32")  # rexglue emits cr6.Compare<u32>(...)
PHYS_BASE = 0xE0000000   # guest base of the 64 KB-page physical range
ASSIGN_RE = re.compile(r"^\tctx\.r(\d+)\.(?:s64|u64|s32|u32) = (.*);$")
LOADDEST_RE = re.compile(r"^\t(?:ctx\.)?([rf])(\d+)\.[a-z0-9]+ = REX_LOAD_")
STOREFP_RE = re.compile(r"REX_STORE_(?:U64|U32)\((?:ctx\.r(\d+)\.u32 \+ (-?\d+)|ea),\s*(?:ctx\.)?f(\d+)\.")
MR_RE = re.compile(r"^ctx\.r(\d+)\.[su]64$")
EA_STWU_RE = re.compile(r"^\tea = (-?\d+) \+ ctx\.r1\.u32;")
SP_ADJ_RE = re.compile(r"^\tctx\.r1\.s64 = ctx\.r1\.s64 \+ (-?\d+);")
INT_RE = re.compile(r"^-?\d+$")
LOCAL_ASSIGN_RE = re.compile(r"^\tr(\d+)\.[su](?:32|64) = (.*);$")   # codegen keeps some registers in locals: `r11.s64 = ...;`
LOCAL_INT_RE = re.compile(r"^(-?(?:\d+|0[xX][0-9A-Fa-f]+))(?:u|ul|ull|l|ll)?$", re.I)
ADD_RE = re.compile(r"^ctx\.r(\d+)\.[su]64 \+ (-?\d+)$")
OR_RE = re.compile(r"^ctx\.r(\d+)\.u64 \| (\d+)$")

SYNC_MNEMONICS = frozenset({"sync", "lwsync", "eieio", "isync", "ptesync"})
NONVOLATILE = tuple(range(14, 32))


@dataclass
class Func:
    addr: int
    name: str
    calls: list[str] = field(default_factory=list)          # direct callees: "sub_XXXXXXXX" or import "Name"
    call_sites: list[tuple[int, str]] = field(default_factory=list)   # (return address, callee) in order
    indirect_sites: list[int] = field(default_factory=list)  # return address of bctrl; 0 for a tail bctr
    barrier_count: int = 0
    sync_barriers: list[int] = field(default_factory=list)   # barrier ordinals directly after sync-class ops
    atomics: int = 0                                         # lwarx/stwcx. pairs seen
    loops: list[dict] = field(default_factory=list)          # {label, barrier, calls, loads, stores, atomic}
    consts: set[int] = field(default_factory=set)            # constants materialised in registers (lis/addi/ori)
    switch_count: int = 0
    frame_sizes: list[int] = field(default_factory=list)     # stack frame sizes (stwu r1, -N(r1))
    access: dict[str, int] = field(default_factory=dict)     # access class -> count
    sj_store_regs: set[tuple[str, int]] = field(default_factory=set)     # r14..r31 stored relative to r3 (jmp_buf save)
    sj_load_regs: set[tuple[str, int]] = field(default_factory=set)      # r14..r31 loaded relative to r3 (jmp_buf restore)
    has_frame: bool = False
    thread_creates: list[tuple[int, int | None]] = field(default_factory=list)  # (call addr, stack size or None)
    nv_log: list[int] = field(default_factory=list)          # r14..r31 writes, in order
    setjmp_sites: list[tuple[int, int]] = field(default_factory=list)  # (return address, len(nv_log)) at ppc_setjmp
    call_nvpos: list[int] = field(default_factory=list)      # len(nv_log) at each direct call
    read_first: list[int] = field(default_factory=list)      # registers read before any write (non-argument)
    phys_compares: int = 0                                   # unsigned register compares against 0xE0000000
    lines: int = 0


IMAGE_BOUNDS: tuple[int, int] | None = None   # set per scan; (low, high) of the executable image


def _classify_base(reg: int, consts: dict[int, int]) -> str:
    if reg == 1:
        return "stack"
    if reg == 13:
        return "thread"
    if reg in consts:
        if IMAGE_BOUNDS is None or IMAGE_BOUNDS[0] <= consts[reg] < IMAGE_BOUNDS[1]:
            return "static"
        return "static_other"
    return "unknown"


def scan_text(text: str) -> list[Func]:
    """Scans the text of one generated source file."""
    funcs: list[Func] = []
    cur: Func | None = None
    consts: dict[int, int] = {}
    labels: dict[str, int] = {}
    loop_state: list[dict] = []       # open candidate loops by label
    last_mnemonic = ""
    last_lr = 0
    alias: set[int] = {3}
    written: set[int] = set()
    read_first: set[int] = set()

    def close(func: Func):
        # r1 (sp), r3-r10 (arguments) and r13 (thread pointer) arrive initialised; any other register read before
        # a write is a read of the caller's leftover value.
        func.read_first = sorted(read_first - {1, 3, 4, 5, 6, 7, 8, 9, 10, 13})

    for raw in text.splitlines():
        if raw.startswith("DEFINE_REX_FUNC("):
            if cur is not None:
                close(cur)
                funcs.append(cur)
            m = FUNC_RE.match(raw)
            name = m.group(1) if m else raw[16:-2]
            cur = Func(addr=int(m.group(2), 16) if m and m.group(2) else 0, name=name)
            consts, labels, loop_state = {}, {}, []
            written, read_first = set(), set()
            last_mnemonic, last_lr = "", 0
            alias = {3}
            continue
        if cur is None:
            continue
        cur.lines += 1
        if raw.startswith("loc_"):
            m = LABEL_RE.match(raw)
            if m:
                consts = {}
                labels[m.group(1)] = cur.barrier_count
                loop_state.append({"label": m.group(1), "barrier": cur.barrier_count, "calls": 0, "loads": 0,
                                   "stores": 0, "atomic": 0, "closed": False})
                continue
        s = raw
        if "REX_GUEST_BARRIER();" in s:
            if last_mnemonic in SYNC_MNEMONICS:
                cur.sync_barriers.append(cur.barrier_count)
            cur.barrier_count += 1
            continue
        m = COMMENT_RE.match(s)
        if m:
            last_mnemonic = m.group(1)
            if last_mnemonic == "lwarx" or last_mnemonic == "ldarx":
                cur.atomics += 1
                for ls in loop_state:
                    ls["atomic"] += 1
            continue
        if "REX_CALL_INDIRECT_FUNC" in s:
            cur.indirect_sites.append(last_lr if last_mnemonic == "bctrl" else 0)
            for ls in loop_state:
                ls["calls"] += 1
            continue
        m = LR_RE.match(s)
        if m:
            last_lr = int(m.group(1), 16)
            continue
        if "ppc_setjmp(" in s:
            cur.setjmp_sites.append((last_lr, len(cur.nv_log)))
            continue
        m = CALL_RE.match(s)
        if m:
            callee = m.group(2)
            cur.calls.append(callee)
            cur.call_sites.append((last_lr, callee))
            cur.call_nvpos.append(len(cur.nv_log))
            for ls in loop_state:
                ls["calls"] += 1
            if callee == "ExCreateThread":
                size = consts.get(4)
                cur.thread_creates.append((last_lr, size))
            consts.pop(3, None)
            continue
        g = GOTO_RE.search(s)
        if g:
            tgt = g.group(1)
            if tgt in labels:   # backward branch: the labelled region up to here is a loop
                for ls in loop_state:
                    if ls["label"] == tgt and not ls["closed"]:
                        ls["closed"] = True
                        cur.loops.append({k: ls[k] for k in ("label", "barrier", "calls", "loads", "stores", "atomic")})
            continue
        cm = CMPLW_RE.search(s)
        if cm and PHYS_BASE in (consts.get(int(cm.group(1))), consts.get(int(cm.group(2)))):
            cur.phys_compares += 1
        lv = LOCAL_ASSIGN_RE.match(s)
        if lv:   # locals only feed the compare detector above; a non-constant write forgets the register
            iv = LOCAL_INT_RE.match(lv.group(2))
            if iv:
                consts[int(lv.group(1))] = int(iv.group(1), 16 if "x" in iv.group(1).lower() else 10) & 0xFFFFFFFF
            else:
                consts.pop(int(lv.group(1)), None)
        if "switch (" in s:
            cur.switch_count += 1
            continue
        # memory
        if "REX_LOAD_" in s or "REX_STORE_" in s:
            lm = LOAD_RE.search(s)
            sm = STORE_RE.search(s)
            if sm:
                reg = int(sm.group(3)) if sm.group(3) is not None else None
                cls = _classify_base(reg, consts) if reg is not None else "unknown"
                cur.access[cls] = cur.access.get(cls, 0) + 1
                if reg in alias and 14 <= int(sm.group(5)) <= 31:
                    cur.sj_store_regs.add(("r", int(sm.group(5))))
                if reg != 1:
                    for ls in loop_state:
                        ls["stores"] += 1
            elif (fm := STOREFP_RE.search(s)):
                reg = int(fm.group(1)) if fm.group(1) is not None else None
                cls = _classify_base(reg, consts) if reg is not None else "unknown"
                cur.access[cls] = cur.access.get(cls, 0) + 1
                if reg in alias and 14 <= int(fm.group(3)) <= 31:
                    cur.sj_store_regs.add(("f", int(fm.group(3))))
            elif lm:
                reg = int(lm.group(3)) if lm.group(3) is not None else None
                cls = _classify_base(reg, consts) if reg is not None else "unknown"
                cur.access[cls] = cur.access.get(cls, 0) + 1
                if reg != 1:
                    for ls in loop_state:
                        ls["loads"] += 1
                if reg in alias:
                    dm = LOADDEST_RE.match(s)
                    if dm and 14 <= int(dm.group(2)) <= 31:
                        cur.sj_load_regs.add((dm.group(1), int(dm.group(2))))
            am = ASSIGN_RE.match(s)
            if am:
                r = int(am.group(1))
                consts.pop(r, None)
                written.add(r)
                alias.discard(r) if r != 3 else None
                if r >= 14:
                    cur.nv_log.append(r)
            continue
        m = EA_STWU_RE.match(s)
        if m:
            n = int(m.group(1))
            if n < 0:
                cur.frame_sizes.append(-n)
                cur.has_frame = True
            continue
        am = ASSIGN_RE.match(s)
        if am:
            reg = int(am.group(1))
            rhs = am.group(2)
            for rm in re.finditer(r"ctx\.r(\d+)\.", rhs):
                r = int(rm.group(1))
                if r != reg and r not in written:
                    read_first.add(r)
                elif r == reg and r not in written and not OR_RE.match(rhs):
                    read_first.add(r)
            written.add(reg)
            if reg >= 14:
                cur.nv_log.append(reg)
            mr = MR_RE.match(rhs)
            if mr and int(mr.group(1)) in alias and reg != 3:
                alias.add(reg)
            elif reg in alias:
                alias.discard(reg)
            if INT_RE.match(rhs):
                v = int(rhs) & 0xFFFFFFFF
                consts[reg] = v
                cur.consts.add(v)
            else:
                a = ADD_RE.match(rhs)
                o = OR_RE.match(rhs)
                if a and int(a.group(1)) in consts:
                    v = (consts[int(a.group(1))] + int(a.group(2))) & 0xFFFFFFFF
                    consts[reg] = v
                    cur.consts.add(v)
                elif o and int(o.group(1)) in consts:
                    v = (consts[int(o.group(1))] | int(o.group(2))) & 0xFFFFFFFF
                    consts[reg] = v
                    cur.consts.add(v)
                else:
                    consts.pop(reg, None)
            continue
    if cur is not None:
        close(cur)
        funcs.append(cur)
    return funcs


def _scan_file(args: tuple[str, tuple[int, int] | None]) -> list[Func]:
    global IMAGE_BOUNDS
    IMAGE_BOUNDS = args[1]
    return scan_text(Path(args[0]).read_text(encoding="utf-8", errors="replace"))


def recomp_sources(codegen_dir: Path) -> list[Path]:
    """The generated recompiled-function sources, in a stable order."""
    files = [p for p in codegen_dir.iterdir() if p.is_file() and re.search(r"_recomp\.\d+\.cpp$", p.name)]
    return sorted(files, key=lambda p: (len(p.name), p.name))


def scan_codegen(codegen_dir: Path, jobs: int = 0, bounds: tuple[int, int] | None = None) -> list[Func]:
    """All functions of a generated tree, sorted by address then name (deterministic). `bounds` is the image
    (low, high) used to tell static addresses inside the image from other constants."""
    files = [(str(f), bounds) for f in recomp_sources(codegen_dir)]
    if jobs == 1 or len(files) < 4:
        parts = [_scan_file(f) for f in files]
    else:
        with ProcessPoolExecutor(max_workers=jobs or None) as ex:
            parts = list(ex.map(_scan_file, files, chunksize=2))
    funcs = [f for part in parts for f in part]
    funcs.sort(key=lambda f: (f.addr, f.name))
    return funcs


@dataclass
class Image:
    """What the codegen output says about the executable image (from its generated header)."""
    image_base: int
    image_size: int
    code_base: int
    code_size: int
    bytes: bytes | None = None

    def in_code(self, a: int) -> bool:
        return self.code_base <= a < self.code_base + self.code_size

    def in_image(self, a: int) -> bool:
        return self.image_base <= a < self.image_base + self.image_size


_DEF_RE = re.compile(r"#define (REX_IMAGE_BASE|REX_IMAGE_SIZE|REX_CODE_BASE|REX_CODE_SIZE) (0x[0-9A-Fa-f]+)")


def read_image(codegen_dir: Path) -> Image | None:
    """Image layout from the generated precompiled header, plus the image bytes when the codegen step left
    `image.bin` beside it (SDK feature requested in docs/codegen-contract.md)."""
    vals: dict[str, int] = {}
    for p in sorted(codegen_dir.glob("*_pch.h")):
        for m in _DEF_RE.finditer(p.read_text(encoding="utf-8", errors="replace")):
            vals[m.group(1)] = int(m.group(2), 16)
    if len(vals) < 4:
        return None
    img = Image(vals["REX_IMAGE_BASE"], vals["REX_IMAGE_SIZE"], vals["REX_CODE_BASE"], vals["REX_CODE_SIZE"])
    f = codegen_dir / "image.bin"
    if f.is_file():
        img.bytes = f.read_bytes()
    return img
