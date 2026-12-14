<!-- SPDX-License-Identifier: 0BSD -->
# Codegen contract: what stage 6b needs from the core recompiler

Stage 6b (`src/metal360/analysis/`) reads the generated C++ and derives per-game facts. These are the engine features that make stage 6b exact.

## Required SDK features

1. **Emit `image.bin` beside the generated sources.** (Implemented in the SDK: written as loaded, so a title update's patch is in it; extracting from the `.xex` on disk is not.) The decrypted, decompressed executable image (base `REX_IMAGE_BASE`, `REX_IMAGE_SIZE` bytes). Without it the hook derivation (function pointers stored in data) is `underivable`. The file is a build artifact in `work/codegen/`, never committed.
2. **Read-before-write initialisation.** `derive_readfirst` lists registers a function reads before writing (67 functions, 90 registers on NFSMW). The generated code should initialise those locals from the caller's context instead of leaving them uninitialised. The analysis output is a cross-check.
3. **Internalise functions that are only called directly.** `hooks.json` lists the address-taken functions. Every other function needs no `SetFunction` registration and no indirect-call entry; the registration table could shrink and the compiler could inline across them.
4. **Automatic code-gap detection** (design section 3, "No package"). Not implemented here: it needs the disassembler, which the SDK has.

## What stage 6b writes (`work/analysis/`)

`barriers`, `hooks`, `setjmp`, `stack`, `memaccess`, `readfirst`, `lto` `.json`, plus `summary.json`. Each: `schema`, `name`, `status` (`derived` | `underivable`), `reason` when underivable, `data`, `inputs` (SHA-256 over the generated sources and `image.bin`), `required`, `unoptimised`. Keys sorted, so the bytes are deterministic. `setjmp` is the only required derivation: when it is underivable the build exits 9 naming it.

## Applying the results

- `barriers.json` -> `pipeline/apply.py` rewrites those `REX_GUEST_BARRIER();` sites to `REX_GUEST_BARRIER_ACTIVE();`. The guest-memory header defines `REX_GUEST_BARRIER()` as a no-op and the active one as a compiler memory barrier.
- `lto.json` -> `-flto=thin` when derived and not `--unoptimised`. The partition itself is recorded, not yet used to split translation units.
- `setjmp.json` -> the setjmp/longjmp addresses and the locals live across each call; the codegen should take these as its setjmp/longjmp settings instead of per-game overrides.
- `--unoptimised` skips applying every derivation for every game and is stamped in the build record.
