<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 Documentation

| Document | Topic |
|---|---|
| [architecture.md](architecture.md) | CLI stages, source layout, engine pin, `.m360` workflow, and multiplatform architecture |
| [M360-FORMAT.md](M360-FORMAT.md) | `.m360` single-file container binary specification, mounts, `meta/` conventions, sidecars, and `merge-m360` |
| [BLADES-LAUNCHER-DESIGN.md](BLADES-LAUNCHER-DESIGN.md) | 2008 NXE-inspired console launcher (`Metal360.app` on macOS & iOS app), cover art cards, settings, and touch gamepad |
| [IOS-PIPELINE.md](IOS-PIPELINE.md) | Zero-JIT iOS arm64 Metal pipeline, `.m360`-only workflow, in-app multi-game switching, entitlements, and IPA distribution |
| [compat.md](compat.md) | Compatibility table for all 11 supported packages (generated from `compat/compat.toml`) |
| [adding-a-game.md](adding-a-game.md) | Step-by-step guide to bringing up a new Xbox 360 title |
| [package-manifest.md](package-manifest.md) | Reference for `metal360-package.toml`, `overrides.toml`, and `packages/index.toml` |
| [package-interface.md](package-interface.md) | Game package plugin contract, Guide pages, and native hook API |
| [multi-disc.md](multi-disc.md) | Multi-disc game inputs and add-on installer disc handling |
| [patches.md](patches.md) | Game patches and cheats (`.patch.toml` format, live toggles, and build-time code patches) |
| [testing.md](testing.md) | Unit tests, boot gate, standard per-game gates, release gates, scene diff, and benchmarks |
| [troubleshooting.md](troubleshooting.md) | Exit codes and diagnostic fixes for common build and runtime issues |
| [licensing-and-provenance.md](licensing-and-provenance.md) | Clean-room `0BSD` licensing policy, provenance rules, and trademark guidelines |
| [content-safety.md](content-safety.md) | Content-safety policy and automated scanner (`tools/safety/scan.py`) rules |
| [codegen-contract.md](codegen-contract.md) | Stage 6b derived-analysis contract between `metal360` and `rexglue-sdk` |
| [perf-log-format.md](perf-log-format.md) | Performance log format (v1) consumed by `harness/perf_summary.py` |
| [release.md](release.md) | Release test harness layers, versioning, and release checklist |
| [DESIGN.md](DESIGN.md) | Complete Metal360 architectural specification and design principles |

Commands in these pages are run from a repository checkout as `PYTHONPATH=src python3 -m metal360 ...` (shortened to `metal360 ...` in examples).
