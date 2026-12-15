<!-- SPDX-License-Identifier: 0BSD -->
# Contributing to Metal360

## Getting Started

1. Install the content-safety pre-commit hook once:
   ```sh
   git config core.hooksPath .githooks
   ```
   (or `pre-commit install`).
2. Run the unit and harness test suites:
   ```sh
   PYTHONPATH=src python3 -m unittest discover -s tests -t .
   ```
3. Run the content-safety and SPDX scanner over the entire tree:
   ```sh
   python3 tools/safety/scan.py --all
   ```

## Rules

- **Clean-room `0BSD`:** Every source file starts with an SPDX header (`0BSD` for new code). Code adapted from permissive (`MIT`/`BSD`/`Apache-2.0`/`Zlib`/`ISC`) sources keeps its original license identifier and requires a [NOTICE](NOTICE) entry. Copyleft (`GPL-*`/`LGPL-*`) code is not accepted in this repository.
- **Content safety:** Never commit game files, keys, firmware, Microsoft code, disc contents, screenshots of retail games, recompiler output, or disassembly. The scanner blocks these; see [docs/content-safety.md](docs/content-safety.md) and [docs/licensing-and-provenance.md](docs/licensing-and-provenance.md).
- **Core-first fixes:** Fixes belong in the shared core (`rexglue-sdk` or this pipeline), not in a per-game package. There are no game packages: `tools/safety/scan.py --all` fails if a top-level `packages/` folder exists.
- **Automatic derivations only:** Never add per-game optimization or safety tuning settings. If the pipeline cannot derive what it needs, fix the derivation in stage 6b.
- **Compatibility table:** After editing `compat/compat.toml`, regenerate [docs/compat.md](docs/compat.md):
  ```sh
  PYTHONPATH=src python3 -m metal360 compat --markdown > docs/compat.md
  ```
