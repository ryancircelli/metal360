<!-- SPDX-License-Identifier: 0BSD -->
# Metal360

[![Support on Ko-fi](https://img.shields.io/badge/Ko--fi-Support%20Metal360-FF5E5B?logo=ko-fi&logoColor=white)](https://ko-fi.com/ryancircelli)

**Metal360** is a clean-room (`0BSD`) hybrid static-recompilation & zero-JIT PPC VM Xbox 360 packager, `.m360` single-file container toolkit, and native console launcher for **macOS (Apple Silicon)** and **iOS (zero-JIT native Metal)**.

You supply your own legally dumped Xbox 360 retail disc image, GOD (SVOD) dump, or extracted game folder — plus any Title Updates and DLC you own. Metal360 recompiles PowerPC executables ahead of time to native arm64 C++ via the pinned `rexglue-sdk` engine for full-speed AOT gameplay, and automatically falls back to a clean-room Zero-JIT PowerPC VM (`[[clang::musttail]]`) so any `.m360` archive can launch directly on stock macOS or iOS without per-game recompiled code.

> **Legal & Clean-Room Notice:** Bring your own legally dumped retail game discs. Metal360 contains **zero** retail game files, assets, encryption keys, firmware, or Microsoft XDK code. Recompiler output is generated locally on your machine and is never committed to this repository. Xbox and Xbox 360 are trademarks of Microsoft; this project is not affiliated with or endorsed by Microsoft.

---

## Screenshots

**macOS (Apple Silicon)**

| | |
|:--:|:--:|
| <img src="docs/screenshots/mac-bo2-4p-town.jpg" width="480" alt="Black Ops II Zombies, 4-player split-screen"> | <img src="docs/screenshots/mac-nfsmw-freeroam.jpg" width="480" alt="Need for Speed: Most Wanted free roam"> |
| 4-player split-screen, Black Ops II Zombies (Town) | Need for Speed: Most Wanted, Rockport free roam |

**iPhone (zero-JIT native Metal, wing touch controls)**

| | |
|:--:|:--:|
| <img src="docs/screenshots/ios-nfsmw-gameplay.jpg" width="480" alt="NFSMW on iPhone with touch controls"> | <img src="docs/screenshots/ios-bo2-zombies.jpg" width="480" alt="Black Ops II Zombies on iPhone"> |
| Need for Speed: Most Wanted with wing controls and shader-warming pill | Black Ops II Zombies menu, launched in-process from the launcher |

**2008 NXE-inspired launcher (iOS)**

| | |
|:--:|:--:|
| <img src="docs/screenshots/launcher-ios-landscape.jpg" width="480" alt="Launcher, landscape"> | <img src="docs/screenshots/launcher-ios-portrait.jpg" width="220" alt="Launcher, portrait"> |
| Landscape | Portrait |

---

## Highlights (`v0.4.0`)

- **Hybrid Native AOT + Universal Zero-JIT PPC VM (`[[clang::musttail]]`):** Full-speed ahead-of-time static recompilation to native arm64 machine code for bundled titles, paired with an automatic Zero-JIT threaded PowerPC VM fallback that launches **any `.m360`** on stock iOS & macOS without JIT entitlements (proven **60 FPS** on retail *Peggle Nights* with zero recompiled code).
- **Performance & Graphics:** 2× GPU Frame Generation (optical-flow compute / MetalFX), MetalFX Spatial Upscaling + Render Scale, Metal Wave 6 redundant-state elimination, ARM64 hardware FMA/NEON (`6.37×` VMX128 skinning), Kernel/XMA Wave 2 (`-13.9%` BO2 CPU frame time), native CoreAudio `AudioUnit`/`AURemoteIO`, and the Warming Shaders `.ns1` binary-archive fix.
- **Multiplayer ("Play With Friends" & Metal360 Live):** System Link over Bonjour Wi-Fi, Tailscale/Direct IP, or zero-port-forwarding Room Codes — plus clean-room `XSession*` matchmaking via a self-hostable Cloudflare Worker (`tools/relay/`).
- **Storage & Single-File `.m360` v2 Container:** Packs base discs, multi-disc slices, STFS Title Updates (`000B0000`), DLC (`00000002`), cover art (`meta/cover.png`), and precompiled Metal shader seeds (`meta/shader_seed/`) into one 4096-byte-aligned, `pread()`-seekable archive with optional **M360 v2** seekable LZ4/zlib block compression (`pack-m360 --compress` & `compress-m360`), millisecond crash-safe tail-append merges (`merge-m360`), and iOS dylib slimming (`-27%` size, `-98%` `__LINKEDIT`).
- **Daily-Driver Console Launcher (`apps/launcher/`):** Native 2008 NXE-inspired SwiftUI/UIKit launcher for **macOS 14+** and **iOS 17+** featuring 120 Hz GPU-layer touch controls + layout editor + CoreMotion gyro aiming, Xbox 360 Achievements persistence & live HUD toast, iCloud Drive / folder save sync, Save States (Quick Save / Load), offline TU/DLC missing-content catalog, Live FPS + Device Headroom HUD, opt-in Wi-Fi diagnostics dashboard, and macOS split-screen (2–4 copies).
- **Zero per-game C++ (13/13) & Universal Title ID:** None of the 13 supported games carries per-game C++ code, `[functions]` overrides, or `[shim]` overrides. A game is its 8-hex title id (`415608C3`) everywhere, and any Xbox 360 title can be built or launched with no manifest at all.
- **Clean-Room `0BSD`:** All original Metal360 code and in-repo packages are licensed under [0BSD](LICENSE), enforced by an automated content-safety and SPDX scanner (`tools/safety/scan.py`).

---

## Supported Game Catalog (13 Supported Games)

Any Xbox 360 title can be attempted with no package at all, and 10 of the 13 games below build that way: the title id, companion DLL modules, extra launch executables (`default_mp.xex`), the app name and the `io.metal360.<id>` bundle id all come from the game's own files and [compat/compat.toml](compat/compat.toml). Every build also gets the same default settings and a General Guide page (FPS Counter, FPS Cap, Auto Exposure, Remember Controllers; Full Screen and Vertical Sync are in the engine's Display page). `--generic` skips a matching package on purpose. See [docs/compat.md](docs/compat.md) for the generated compatibility table and [docs/adding-a-game.md](docs/adding-a-game.md) to bring up new titles.

Three games still keep a package folder, each for a fix the core has not absorbed yet (see `packages/index.toml`). Deleting a folder is the goal, not adding one.

| Title | Title ID | Package folder | Features | Platforms |
|---|---|---|---|---|
| **Call of Duty: Black Ops II** | `415608C3` | `packages/415608C3` | Unified SP + MP/Zombies (`XamLoaderLaunchTitle`), 4-player split-screen, Guide cheats (`415608C3 - Black Ops II Zombies Cheats.patch.toml`), DLC | macOS, iOS |
| **Need for Speed: Most Wanted (2005)** | `454107D9` | `packages/454107D9` | Recompiler function-bound hints | macOS, iOS |
| **Forza Horizon** | `4D5309C9` | `packages/4D5309C9` | 2 companion facade XEXs, Guide settings, DLC | macOS, iOS |
| **Call of Duty: Black Ops** | `41560855` | none (generic) | Unified SP + MP/Zombies (`default_mp.xex` is found automatically), DLC | macOS, iOS |
| **Need for Speed: Most Wanted (2012)** | `45410961` | none (generic) | Companion DLL module (`HAWAII.XEX.DLL`) | macOS, iOS |
| **Need for Speed: Hot Pursuit (2010)** | `45410903` | none (generic) | Companion DLL module (`Alaska.xex.DLL`) | macOS, iOS |
| **Halo 3** | `4D5307E6` | none (generic) | 4 companion audio DLLs, two of them in `waves/` | macOS, iOS |
| **Gears of War** | `4D5307D5` | none (generic) | Single disc | macOS, iOS |
| **Fallout 3** | `425307D5` | none (generic) | Multi-disc GOTY add-on installer disc support | macOS, iOS |
| **Mass Effect 2** | `454108CE` | none (generic) | Multi-disc (2 discs sharing one code image) | macOS, iOS |
| **Assassin's Creed** | `555307D4` | none (generic) | Single disc | macOS, iOS |
| **Peggle** | `58410889` | none (generic) | XBLA + Peggle Nights DLC, standalone iOS `.ipa` | macOS, iOS |
| **Minecraft: Xbox 360 Edition** | `584111F7` | none (generic) | Title Update 1 (`default.xexp`) | macOS, iOS |

---

## Requirements

- **macOS host:** Apple Silicon Mac, macOS 15+, full Xcode with the Metal toolchain, CMake 3.25+, Ninja, Git, Python 3.11+, and ~20 GB free disk space.
- **iOS target (optional):** iOS 17+ arm64 device (iPhone / iPad) with Xcode iOS SDK for building the unsigned `.ipa` (signed on-device via AltStore / Feather / Xcode).

Verify your environment with:

```sh
PYTHONPATH=src python3 -m metal360 doctor
```

Every failed check prints a one-line fix.

---

## Quick Start

### 1. Build a Native macOS `.app`

```sh
# Identify a disc image (.iso) or extracted game folder
PYTHONPATH=src python3 -m metal360 identify /path/to/game.iso

# Build a native Metal macOS .app (supports --disc, --dlc, --title-update, --patches)
PYTHONPATH=src python3 -m metal360 build /path/to/game.iso \
  --title-update /path/to/tu_stfs \
  --dlc /path/to/dlc_folder \
  --out ~/Games/Launchers
```

The first build fetches the pinned `rexglue-sdk` commit from [deps/pins.toml](deps/pins.toml) and builds the `rexglue` code generator into `~/Library/Caches/metal360/`. Pass `--generic` to attempt any title without a package, or `--dry-run` to validate inputs without building.

### 2. Pack & Maintain a Single-File `.m360` Container

`.m360` archives bundle base game data, multi-disc slices, Title Updates, DLC, cover art, and Metal shader seeds in a single 4096-byte-aligned file readable directly via `pread()` on macOS and iOS, with optional **M360 v2** seekable LZ4/zlib block compression:

```sh
# Pack from ISO + STFS Title Update + STFS DLC + cover art + shader seeds (optional --compress lz4|zlib)
PYTHONPATH=src python3 -m metal360 pack-m360 \
  --iso /path/to/game.iso \
  --stfs /path/to/tu00000001_00000000 \
  --stfs /path/to/dlc_package \
  --cover /path/to/cover.png \
  --shader-seed-dir /path/to/shader_seed \
  --compress lz4 \
  -o game.m360

# Or pack directly from an Xbox 360 Content/<TitleID> tree (auto-picks GOD, highest TU, and DLCs)
PYTHONPATH=src python3 -m metal360 pack-m360 \
  --content-tree /path/to/Content/0000000000000000/415608C3 \
  --cover /path/to/cover.png \
  -o bo2.m360

# Re-pack an existing .m360 with seekable LZ4/zlib compression (atomic, verified before replacing)
PYTHONPATH=src python3 -m metal360 compress-m360 bo2.m360 --in-place --compress lz4

# Tail-append shader seeds, cover art, or an add-on .m360 in milliseconds (zero base recopy)
PYTHONPATH=src python3 -m metal360 merge-m360 bo2.m360 \
  --shader-seed-dir /path/to/shader_seed \
  --cover /path/to/cover.png

# Inspect and verify archive integrity (header, bounds, CRC32, and v2 compressed blocks)
PYTHONPATH=src python3 -m metal360 inspect-m360 bo2.m360
PYTHONPATH=src python3 -m metal360 verify-m360 bo2.m360
```

See [docs/M360-FORMAT.md](docs/M360-FORMAT.md) for the full binary specification and sidecar overlay rules.

### 3. Build the Standalone macOS `Metal360.app` Console Launcher

```sh
apps/launcher/scripts/build_macos_app.sh ~/Applications/Metal360.app
```

This builds the native SwiftUI `Metal360.app` launcher, generates its procedural `AppIcon.icns`, and ad-hoc signs the bundle. It automatically discovers your built `.app` titles, `.m360` archives, and `.rexsp` savepoints.

### 4. Build & Install the iOS Launcher IPA (Zero JIT)

```sh
# 1. Build the unsigned arm64 iOS launcher IPA
apps/launcher/scripts/build_ios_ipa.sh ./out/Metal360Launcher.ipa

# 2. Embed ahead-of-time compiled arm64-iphoneos game dylibs into the IPA
python3 apps/launcher/scripts/pack_ios_game_ipa.py \
  --base-ipa ./out/Metal360Launcher.ipa \
  --output ./out/Metal360-iOS.ipa \
  ...
```

To give one game its own Home Screen icon, name and bundle id (a standalone app that starts straight into the game):

```sh
# Recompile for iOS and pack in one step ...
metal360 build "Need for Speed Most Wanted.iso" --target ios --embed-m360 nfsmw.m360 --base-ipa ./out/Metal360Launcher.ipa

# ... or pack dylibs you already built
metal360 pack-ipa --standalone --base-ipa ./out/Metal360Launcher.ipa --engine-dylib-dir ./out/ios-arm64/Release \
  --game-module ./out/games/nfsmw --embed-m360 nfsmw.m360 --output "Need for Speed Most Wanted.ipa"
```

Sign and install the resulting `.ipa` on your iOS 17+ device with Xcode, AltStore, or Feather, then import your `.m360` files via the Files app or AirDrop. See [docs/IOS-PIPELINE.md](docs/IOS-PIPELINE.md) for full cross-compilation, entitlements, multi-game switching, and self-hosted AltStore/Feather feed instructions.

---

## Documentation Sitemap

All documentation lives under [docs/](docs/README.md):

- **Core Architecture & Design:** [docs/architecture.md](docs/architecture.md) · [docs/DESIGN.md](docs/DESIGN.md) · [docs/codegen-contract.md](docs/codegen-contract.md)
- **Container & Launchers:** [docs/M360-FORMAT.md](docs/M360-FORMAT.md) · [docs/BLADES-LAUNCHER-DESIGN.md](docs/BLADES-LAUNCHER-DESIGN.md) · [docs/IOS-PIPELINE.md](docs/IOS-PIPELINE.md)
- **Games & Packages:** [docs/compat.md](docs/compat.md) · [docs/adding-a-game.md](docs/adding-a-game.md) · [docs/package-interface.md](docs/package-interface.md) · [docs/package-manifest.md](docs/package-manifest.md) · [docs/multi-disc.md](docs/multi-disc.md) · [docs/patches.md](docs/patches.md)
- **Testing & Releases:** [docs/CHANGELOG.md](docs/CHANGELOG.md) · [docs/testing.md](docs/testing.md) · [docs/perf-log-format.md](docs/perf-log-format.md) · [docs/release.md](docs/release.md) · [docs/troubleshooting.md](docs/troubleshooting.md) · [harness/gates/README.md](harness/gates/README.md)
- **Licensing & Safety:** [docs/licensing-and-provenance.md](docs/licensing-and-provenance.md) · [docs/content-safety.md](docs/content-safety.md) · [CONTRIBUTING.md](CONTRIBUTING.md)

---

## License & Attribution

All original Metal360 code and in-repo game packages (including `packages/415608C3`) are licensed under the [Zero-Clause BSD license (0BSD)](LICENSE). External dependencies (such as the pinned `rexglue-sdk` engine under `BSD-3-Clause`) are fetched at exact commits from their own repositories under their own licenses; see [NOTICE](NOTICE) and [deps/pins.toml](deps/pins.toml).
