# SPDX-License-Identifier: 0BSD
"""Applies the analysis to the generated sources: each polling-loop head the analysis found gets an active
compiler barrier (`REX_GUEST_BARRIER_ACTIVE();`) after its label."""

from __future__ import annotations

import json
import re
from pathlib import Path

from ..analysis.model import recomp_sources

FUNC_RE = re.compile(r"^DEFINE_REX_FUNC\(sub_([0-9A-Fa-f]+)\)")
BARRIER = "REX_GUEST_BARRIER();"
ACTIVE = "REX_GUEST_BARRIER_ACTIVE();"


def barrier_sites(analysis_dir: Path) -> dict[int, set[str]]:
    d = json.loads((analysis_dir / "barriers.json").read_text(encoding="utf-8"))
    out: dict[int, set[str]] = {}
    if d["status"] != "derived":
        return out
    for row in d["data"]["sites"]:
        out.setdefault(int(row["function"], 16), set()).add(row["label"])
    return out


LABEL_LINE = re.compile(r"^(loc_[0-9A-Fa-f]+):\s*$")


def rewrite_text(text: str, sites: dict[int, set[str]]) -> tuple[str, int]:
    """Inserts an active compiler barrier after each derived loop label; returns the text and the count."""
    out, count = [], 0
    want: set[str] = set()
    lines = text.split("\n")
    for i, line in enumerate(lines):
        out.append(line)
        m = FUNC_RE.match(line)
        if m:
            want = sites.get(int(m.group(1), 16), set())
            continue
        m = LABEL_LINE.match(line)
        if m and m.group(1) in want and not (i + 1 < len(lines) and lines[i + 1].strip() == ACTIVE):
            out.append("\t" + ACTIVE)
            count += 1
    return "\n".join(out), count


def apply(codegen_dir: Path, analysis_dir: Path) -> int:
    """Rewrites the generated sources in place; returns how many barriers are active. Idempotent. No stamp: the code
    generator can rewrite the sources after an earlier apply (gaps/setjmp rounds, a rerun in the same work dir), and a
    stamp keyed on the analysis then skipped them, shipping a build with no active barriers."""
    sites = barrier_sites(analysis_dir)
    total = 0
    for p in recomp_sources(codegen_dir):
        text = p.read_text(encoding="utf-8")
        new, n = rewrite_text(text, sites)
        if n:
            p.write_text(new, encoding="utf-8")
        total += new.count(ACTIVE)
    return total


def module_dirs(codegen_dir: Path) -> list[Path]:
    """The generated folders of the executable's DLL modules (one per [[modules]] entry), sorted."""
    if not codegen_dir.is_dir():
        return []
    return sorted(p for p in codegen_dir.iterdir() if p.is_dir() and recomp_sources(p))


def check(codegen_dir: Path, analysis_dir: Path) -> list[str]:
    """What the build lost: derived barriers that are not active in the sources of the executable or of a DLL
    module (each module's analysis is under analysis_dir/modules/<folder>). Empty when nothing is lost."""
    out = []
    for gen, an in [(codegen_dir, analysis_dir)] + [(m, analysis_dir / "modules" / m.name) for m in module_dirs(codegen_dir)]:
        name = "the executable" if gen == codegen_dir else f"module {gen.name}"
        if not (an / "barriers.json").is_file():
            out.append(f"{name} was never analysed")
            continue
        sites = barrier_sites(an)
        derived = sum(len(labels) for fn, labels in sites.items() if fn)  # function 0: no function to put it in
        active = sum(p.read_text(encoding="utf-8").count(ACTIVE) for p in recomp_sources(gen))
        if active < derived:
            out.append(f"{name}: {derived - active} of {derived} derived compiler barriers are not active")
        jmp = json.loads((an / "setjmp.json").read_text(encoding="utf-8")) if (an / "setjmp.json").is_file() else {}
        address = (jmp.get("data") or {}).get("setjmp") if jmp.get("status") == "derived" else None
        # stage 6b writes the pair to codegen/setjmp.toml (executable) or codegen/<module>-setjmp.toml
        toml = codegen_dir.parents[1] / ("setjmp.toml" if gen == codegen_dir else f"{gen.name}-setjmp.toml")
        if address and (not toml.is_file() or address.lower() not in toml.read_text(encoding="utf-8").lower()):
            out.append(f"{name}: derived setjmp {address} is not routed")
    return out


if __name__ == "__main__":  # the build's codegen step calls this after it rewrites the sources (compile.barrier_step)
    import sys
    print(f"metal360: {apply(Path(sys.argv[1]), Path(sys.argv[2]))} compiler barrier(s) active")
