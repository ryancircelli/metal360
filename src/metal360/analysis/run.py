# SPDX-License-Identifier: 0BSD
"""Stage 6b driver: scan the generated code, run every derivation, write work/analysis/<name>.json."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path

from ..errors import Exit, Metal360Error
from . import derive, gaps, model

SCHEMA = 1


def inputs_hash(codegen_dir: Path) -> str:
    h = hashlib.sha256()
    for p in model.recomp_sources(codegen_dir):
        h.update(p.name.encode() + b"\0")
        h.update(hashlib.sha256(p.read_bytes()).digest())
    img = codegen_dir / "image.bin"
    if img.is_file():
        h.update(b"image\0" + hashlib.sha256(img.read_bytes()).digest())
    return h.hexdigest()


def write_json(path: Path, obj: dict) -> None:
    path.write_text(json.dumps(obj, sort_keys=True, indent=1) + "\n", encoding="utf-8")


def analyse(codegen_dir: Path, out_dir: Path, title: str = "this game", unoptimised: bool = False,
            log_path: str = "the build log", jobs: int = 0) -> dict[str, derive.Derivation]:
    """Writes one json per derivation and returns them. Raises Metal360Error(Exit.ANALYSIS) when a required
    derivation is underivable."""
    out_dir.mkdir(parents=True, exist_ok=True)
    img = model.read_image(codegen_dir)
    bounds = (img.image_base, img.image_base + img.image_size) if img else None
    funcs = model.scan_codegen(codegen_dir, jobs=jobs, bounds=bounds)
    if not funcs:
        raise Metal360Error(f"Could not derive anything for {title}: no generated functions found in "
                            f"{codegen_dir}. This is a core recompiler gap; please report it with {log_path}.",
                            Exit.ANALYSIS)
    digest = inputs_hash(codegen_dir)
    results: dict[str, derive.Derivation] = {}
    for name, (fn, required) in derive.DERIVATIONS.items():
        d = gaps.derive_gaps(codegen_dir, img) if name == "gaps" else fn(funcs, img)
        results[name] = d
        body = d.to_json()
        body.update({"schema": SCHEMA, "inputs": digest, "required": required, "unoptimised": unoptimised})
        write_json(out_dir / f"{name}.json", body)
    write_json(out_dir / "summary.json", {
        "schema": SCHEMA, "inputs": digest, "unoptimised": unoptimised, "function_count": len(funcs),
        "derivations": {n: {"status": d.status, "required": derive.DERIVATIONS[n][1]} for n, d in results.items()},
    })
    for name, d in results.items():
        if d.status == "underivable" and derive.DERIVATIONS[name][1]:
            raise Metal360Error(f"Could not derive {name} for {title}: {d.reason}. "
                                f"This is a core recompiler gap; please report it with {log_path}.", Exit.ANALYSIS)
    return results
