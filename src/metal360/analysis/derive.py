# SPDX-License-Identifier: 0BSD
"""The derivations. Each takes the scanned functions (and the image, when there is one) and returns a
`Derivation`: status `derived` with data, or `underivable` with the reason. Nothing here depends on a game."""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

from .model import Func, Image

MIN_SJ_REGS = 28   # of the 36 callee-saved slots (r14-r31, f14-f31); a jmp_buf saves them all


@dataclass
class Derivation:
    name: str
    status: str                      # "derived" | "underivable"
    reason: str = ""
    data: dict = field(default_factory=dict)

    def to_json(self) -> dict:
        d = {"name": self.name, "status": self.status, "data": self.data}
        if self.reason:
            d["reason"] = self.reason
        return d


def _hex(v: int) -> str:
    return f"0x{v:08X}"


def derive_barriers(funcs: list[Func], img: Image | None) -> Derivation:
    """Where a compiler barrier must be active: the head of every polling loop (no calls, no atomics, reads memory
    other than the stack), so the compiler re-reads guest memory each pass. Sync-class instructions already emit
    a sequentially consistent fence in the generated code. A site is a loop label in a function."""
    rows = []
    for f in funcs:
        for lp in f.loops:
            if lp["calls"] == 0 and lp["atomic"] == 0 and lp["loads"] >= 1:
                rows.append({"function": _hex(f.addr), "label": lp["label"], "why": "poll"})
    rows.sort(key=lambda r: (r["function"], r["label"]))
    return Derivation("barriers", "derived", data={"sites": rows, "count": len(rows)})


def derive_hooks(funcs: list[Func], img: Image | None) -> Derivation:
    """Functions reachable other than by a direct call: address constants materialised in code and function
    pointers stored in data. The rest are only ever called directly."""
    addrs = {f.addr for f in funcs}
    taken: set[int] = set()
    for f in funcs:
        taken.update(c for c in f.consts if c in addrs)
    if img is None or img.bytes is None:
        return Derivation("hooks", "underivable",
                          "no executable image next to the generated code, so function pointers stored in data "
                          "cannot be found (the core recompiler must emit image.bin)")
    data_ptrs: set[int] = set()
    b, base = img.bytes, img.image_base
    n = len(b) // 4
    words = struct.unpack(f">{n}I", b[: n * 4])
    lo, hi = img.code_base, img.code_base + img.code_size
    for w in words:
        if lo <= w < hi and w in addrs:
            data_ptrs.add(w)
    indirect = sorted({s for f in funcs for s in f.indirect_sites if s})
    hooks = sorted(taken | data_ptrs)
    return Derivation("hooks", "derived", data={
        "function_count": len(addrs),
        "address_taken": [_hex(a) for a in hooks],
        "address_taken_count": len(hooks),
        "from_code": len(taken), "from_data": len(data_ptrs),
        "indirect_call_sites": [_hex(s) for s in indirect],
        "indirect_call_site_count": len(indirect),
    })


def derive_setjmp(funcs: list[Func], img: Image | None) -> Derivation:
    """The setjmp function saves (nearly) every callee-saved register relative to its first argument; longjmp
    loads them all back. Locals live across a setjmp call are the callee-saved registers written after it."""
    st = [f for f in funcs if len(f.sj_store_regs) >= MIN_SJ_REGS and any(k == "f" for k, _ in f.sj_store_regs)]
    ld = [f for f in funcs if len(f.sj_load_regs) >= MIN_SJ_REGS and any(k == "f" for k, _ in f.sj_load_regs)
          and "KeSetCurrentStackPointers" not in f.calls]
    if not st and not ld:
        return Derivation("setjmp", "derived", data={"setjmp": None, "longjmp": None, "sites": []})
    if len(st) != 1 or len(ld) != 1:
        return Derivation("setjmp", "underivable",
                          f"found {len(st)} setjmp and {len(ld)} longjmp candidates, need exactly one of each")
    sj, lj = st[0], ld[0]
    sites = []
    for f in funcs:
        for lr, pos in f.setjmp_sites:
            after = sorted(set(f.nv_log[pos:]))
            sites.append({"function": _hex(f.addr), "return_address": _hex(lr), "locals": after})
    return Derivation("setjmp", "derived", data={"setjmp": _hex(sj.addr), "longjmp": _hex(lj.addr),
                                                  "sites": sites, "site_count": len(sites)})


def derive_stack(funcs: list[Func], img: Image | None) -> Derivation:
    """Frame sizes and thread-creation sites; the main stack range comes from the executable header at run time."""
    frames = [s for f in funcs for s in f.frame_sizes]
    threads = [{"function": _hex(f.addr), "call": _hex(lr), "stack_size": size if size is not None else "runtime"}
               for f in funcs for lr, size in f.thread_creates]
    return Derivation("stack", "derived", data={
        "frame_count": len(frames), "max_frame": max(frames, default=0),
        "thread_create_sites": threads, "main_stack": "from the executable header at run time"})


def derive_memaccess(funcs: list[Func], img: Image | None) -> Derivation:
    """Counts of memory accesses by how the base address is formed."""
    total: dict[str, int] = {}
    for f in funcs:
        for k, v in f.access.items():
            total[k] = total.get(k, 0) + v
    return Derivation("memaccess", "derived", data={"classes": dict(sorted(total.items())),
                                                    "total": sum(total.values())})


def derive_readfirst(funcs: list[Func], img: Image | None) -> Derivation:
    """Registers some function reads before writing it (the caller's leftover value)."""
    rows = [{"function": _hex(f.addr), "registers": f.read_first} for f in funcs if f.read_first]
    return Derivation("readfirst", "derived", data={"functions": rows, "count": len(rows)})


def derive_lto(funcs: list[Func], img: Image | None, parts: int = 8) -> Derivation:
    """A deterministic partition of functions into groups that call each other, hot (loops) before cold."""
    by_name = {f.name: f for f in funcs}
    hot = sorted((f for f in funcs if f.loops), key=lambda f: f.addr)
    cold = sorted((f for f in funcs if not f.loops), key=lambda f: f.addr)
    groups: list[list[int]] = [[] for _ in range(parts)]
    weight = [0] * parts
    where: dict[str, int] = {}
    for f in hot + cold:
        pref = [where[c] for c in f.calls if c in where]
        if pref:
            g = max(set(pref), key=lambda x: (pref.count(x), -weight[x]))
            if weight[g] > 1.25 * (sum(weight) / parts + f.lines):
                g = min(range(parts), key=lambda x: (weight[x], x))
        else:
            g = min(range(parts), key=lambda x: (weight[x], x))
        where[f.name] = g
        groups[g].append(f.addr)
        weight[g] += f.lines
    return Derivation("lto", "derived", data={"parts": parts, "weights": weight,
                                              "hot_functions": len(hot), "groups": groups})


def derive_physalias(funcs: list[Func], img: Image | None) -> Derivation:
    """Code that tells physical from heap pointers by comparing against 0xE0000000 (`lis rX,-0x2000; cmplw`) needs
    physical pages at that address, so the 4 KB-page physical alias (`no_phys_alias`) must stay off."""
    n = sum(f.phys_compares for f in funcs)
    return Derivation("physalias", "derived", data={"compares": n, "needed": n > 0})


DERIVATIONS = {
    "barriers": (derive_barriers, False),
    "hooks": (derive_hooks, False),
    "setjmp": (derive_setjmp, True),
    "stack": (derive_stack, False),
    "memaccess": (derive_memaccess, False),
    "readfirst": (derive_readfirst, False),
    "lto": (derive_lto, False),
    "physalias": (derive_physalias, False),
    "gaps": (None, False),  # computed by analysis.gaps (needs the generated sources, not the scan)
}
# second value: required. A required derivation that is underivable fails the build (exit 9); the others
# fall back to the unoptimised behaviour for that item.
