<!-- SPDX-License-Identifier: 0BSD -->
# Changelog

All notable changes to **Metal360** are documented in this file.

---

## v1.0.0 (2026-12-15)

First public App Store release.

- **iCloud Drive save sync:** The app now carries the iCloud Documents capability. Where iCloud is unavailable (a sideloaded build or a signed-out account) the toggle becomes "Sync saves to a folder" and Sync Now stays off until a folder is chosen.
- **Clean-room wording:** The local network permission text and in-app labels no longer use console brand terms.
- **`.m360` archives are always version 2:** Every writer now emits v2 (even with no compression), records an optional per-entry `crc32` that `verify-m360` checks, and offers Apple's LZFSE codec beside LZ4 (default) and Uncompressed. Archives or codecs from a future version now say they need a newer Metal360 instead of reporting corruption. See `docs/M360-FORMAT.md`.

---

## v0.5.0 (2026-12-15)

### Speed
- **Zero-JIT Universal VM near AOT speed:** Frameless calls, combined link-and-jump dispatch and general loop fusions bring the PowerPC VM to under 2x the speed cost of native AOT builds, and all 13 supported games boot on it.
- **Faster shader compiles on device:** Translated Metal shaders declare only what each one uses, cutting full shader-set compile time by 41.6% (771 s to 450 s for 8,089 shaders).
- **Peggle idle CPU from 608% to about 20-25%:** Waits that poll an already-set event now back off, and the GPU fence spin no longer burns the main thread. Same 60 FPS.
- **Lighter engine:** Slimmer ARM64 codegen, faster guest fiber switching, cached M360 blocks and archive tables, XMA decode kicks that no longer wait, and fewer background threads and flash writes on iOS.

### Fixes
- **Minecraft online worlds:** Live players get every privilege, so creating an online world no longer fails; sessions end cleanly on exit and the System Link relay reconnects.
- **iOS audio:** The CoreAudio feeder rides out short stalls with a jitter cushion instead of crackling.
- **Three VM mismatches** found by the differential fuzzer are fixed, and XEX header parsing is bounds-checked.

### iPhone and iPad
- **Save points and Quick Resume:** Save points work on iOS, and the app offers to resume where you left off.
- **Memory trim:** The engine frees caches when iOS warns about memory, and frames are paced to VSync.
- **Sharper Guide:** The Guide uses the system font through CoreText at full Retina resolution, with your gamertag and an achievement chime.
- **Save Backup and Restore:** Export and import all saves as one ZIP.
- **60 / 120 Hz setting** for ProMotion screens.
- **Per-game touch layouts:** Each game gets an automatic touch preset, including a new racing preset, editable in game.
- **Wireless push:** `metal360 push` sends a packed game from the Mac to the iOS app over the local network, and the Mac app has a Pack & Send companion.

### App Store
- **Submission ready:** Engine libraries ship as `.framework` bundles, the app has a privacy manifest and no private APIs, and the repo includes listing copy, a privacy policy, review notes, an audit tool and a clean-room screenshot generator.

### New Icon
- **Anodized-chrome app icon** on iOS and macOS, rendered by a reproducible script.

### No More Game Packages
- **`packages/` is gone:** The per-game package registry, manifests, native-hook interface and every related command and flag are removed (`metal360 packages ...`, `build --package`, `build --identity`, `metal360 version` no longer prints a package API). Every title builds through the same generic path. `compat/compat.toml`, `patches/<TitleID>/`, `--patches`, `--bundle-id` and `--bundle-name` are unchanged; `--generic` is still accepted and does nothing. `--preserve-update-from` no longer needs a package to allow it.
- **Guardrail:** `tools/safety/scan.py --all` (and CI) fails if a top-level `packages/` folder exists, so per-game workarounds cannot return. Fix the bug in the core instead.
- **Per-title overrides move to `overrides/`:** A launch module's `<name>-overrides.toml` is looked up in `overrides/<title id>[ name]/`.

### `.m360` Packing
- **`$SystemUpdate/` left out by default:** `pack-m360` skips the disc's top-level `$SystemUpdate/` folder (unused console dashboard update files, about 100 MB per disc) and reports how many files and bytes it skipped. Pass `--include-system-update` to keep it.

---

## v0.4.1 (2026-12-15)

### Every Game Builds Generically
- **No more per-game packages:** All 13 supported titles now build through generic auto-discovery with no per-game package folder, C++ or TOML.
- **Core engine defaults:** The engine now draws through invalid-type fetch constants by default, uses consumer acquire fences, and backs off on `NtYieldExecution` spin-waits for every title. Fixes that used to need per-game settings now apply to all games.
- **Texel rounding verified:** 16-bit texel rounding is now checked against the GPU in tests.

### Fixes
- **Peggle end-of-level crash:** `XUserReadStats` now fills in the title's own leaderboard row and `XNetLogonGetTitleID` returns the title ID, so Peggle no longer crashes on the end-of-level stats screen.
- **Instant prebuilt shader loading:** The shader warming bar is hidden when every shader is found in the prebuilt archive, and archives built by older releases keep loading.

### Launcher
- **Controller and touch navigation for system dialogs:** Xbox system dialogs (keyboards, message boxes, sign-in prompts) can be driven with a gamepad or the on-screen touch controller on iOS.
- **Universal VM with companion DLLs:** The zero-JIT VM now loads a game's companion DLL modules, verified with *Halo 3*. A new **Force Universal VM** setting runs any game on the VM instead of its native build.
- **iOS HUD polish:** The in-game HUD uses a two-row layout that no longer overlaps, and the FPS button is labelled.
- **Clean iOS background pause:** Metal work pauses while the app is in the background and resumes when it returns.

---

## v0.4.0 (2026-12-14)

### Hybrid Native AOT + Universal Zero-JIT PowerPC VM
- **Universal Zero-JIT PPC VM (`[[clang::musttail]]`):** Launch **any** `.m360` archive on stock iOS and macOS with zero recompiled game code and zero JIT entitlements. Bundled titles automatically run at full ahead-of-time (AOT) native speed; unbundled `.m360` archives automatically fall back to the clean-room threaded PowerPC VM (proven **60 FPS** on retail *Peggle Nights* with zero recompiled code).
- **Live FPS + Device Headroom HUD:** Real-time frame rate, frame time, thermal state, and memory headroom overlay available across both AOT and Zero-JIT VM sessions.

### Performance & Graphics
- **2× GPU Frame Generation:** Global and per-game toggle for 2× GPU Frame Generation using optical-flow compute / MetalFX interpolation (`REX_METAL_FRAME_GEN`).
- **MetalFX Spatial Upscaling & Render Scale:** Per-game and global MetalFX spatial upscaling and adjustable internal render scale controls in the launcher.
- **Metal Wave 6 Redundant-State Elimination:** Eliminates redundant Metal render-encoder state binds and descriptor churn across draw calls.
- **ARM64 Hardware FMA & NEON VMX128 Acceleration:** Hardware-accelerated ARM64 FMA/NEON vector math delivering up to **6.37×** faster VMX128 vertex skinning.
- **Kernel & XMA Wave 2 Optimizations:** Reduces *Call of Duty: Black Ops II* CPU frame time by **13.9%** via tighter kernel synchronization and XMA audio decode batching.
- **Native CoreAudio Backend:** Direct CoreAudio `AudioUnit` / `AURemoteIO` audio output on macOS and iOS for lower latency and glitch-free playback.
- **Warming Shaders `.ns1` Binary-Archive Fix:** Fixes binary-archive path resolution so prebuilt iOS shader archives load cleanly during shader warming.

### Multiplayer ("Play With Friends" & Metal360 Live)
- **Play With Friends:** Local and remote System Link multiplayer over Bonjour Wi-Fi auto-discovery, Tailscale / Direct IP, or zero-port-forwarding Room Codes.
- **Metal360 Live Matchmaking:** Clean-room `XSession*` session brokering, Live toggle, and custom gamertag support backed by a self-hostable Cloudflare Worker relay (`tools/relay/`).

### Storage, Containers & Binary Footprint
- **M360 v2 Seekable Block Compression:** Optional per-entry seekable LZ4 and zlib block compression in `pack-m360 --compress lz4|zlib`, with full support in `inspect-m360`, `verify-m360`, and `merge-m360`.
- **Archive Re-Packer (`compress-m360`):** Stream existing `.m360` archives to LZ4, zlib, or uncompressed v1 in place or to a new file with full post-write verification before atomic replacement.
- **iOS Dylib Slimming:** Hidden visibility, dead-code stripping, local symbol stripping, and `-O2` + ThinLTO shrink embedded iOS game dylibs by **~27%** and cut `__LINKEDIT` by **~98%** with zero hot-loop penalty.
- **Build Storage Auto-Clean & `metal360 clean`:** Automatic cleanup of intermediate build artifacts, lower free-disk floor, and `metal360 clean --dry-run` for reclaiming cache space.

### Daily-Driver Launcher UX
- **120 Hz GPU-Layer Touch Controls & CoreMotion Gyro Aiming:** GPU-composited 120 Hz touch thumbsticks with smoothed response curves, visual drag-to-reposition layout editor, automatic controller hide when a physical gamepad connects, and CoreMotion gyroscope aiming on iOS.
- **Xbox 360 Achievements:** Persistent achievement tracking, live unlock HUD toast notifications, and a Gamerscore summary sheet in the launcher.
- **iCloud Drive & Folder Save Sync:** Opt-in, conflict-safe two-way save synchronization across Apple devices via iCloud Drive or a chosen folder.
- **Save States:** Quick Save and Quick Load directly from the launcher and in-game overlay.
- **Offline TU & DLC Missing-Content Catalog:** Identifies known Title Updates and DLC packages for your library and surfaces missing content in the CLI and launcher.
- **Opt-In Wi-Fi Diagnostics Dashboard:** Local network web dashboard for viewing live device headroom, FPS, and session diagnostics from another device on your LAN.
- **Public CI Hardening:** Expanded content-safety and public hygiene checks across CI workflows.

### Fixes
- **Physical-alias derivation:** The analysis now recognises the engine's current `Compare<u32>` code shape, so games that compare pointers against the 64 KB-page physical range get `phys_alias` enabled automatically again.

---

## v0.3.0 (2026-12-14)

- **Universal Title ID Naming:** Standardizes every package folder, support directory (`Support/<title_id>/`), asset file (`Assets/<title_id>.m360`), and save export on the 8-character hex Xbox 360 Title ID, with automatic migration of legacy support folders.
- **Zero-Manifest & Zero-C++ Catalog (12/12):** Point `metal360` at any disc image or game folder with no manifest required; removed all remaining per-game C++ code and obsolete `[functions]` / `[shim]` recompiler overrides across the 12-game catalog.
- **Standalone Per-Game iOS `.ipa` Builds:** Added `metal360 build --target ios` and `metal360 pack-ipa --standalone` to package individual titles with their own Home Screen icon, display name, and bundle identifier (`io.metal360.game.<title_id>`).
- **Peggle Generic Support:** Added *Peggle* (`58410889`, including *Peggle Nights* DLC) running completely generically with zero TOML and zero C++.
- **Public Engine Pin:** Pinned `deps/pins.toml` to the public `rexglue-sdk-ai` repository.

---

## v0.2.1 (2026-12-14)

- **Async XMA Audio Decode:** Updated the pinned `rexglue-sdk` engine with asynchronous XMA audio decoding to reduce audio thread stalls.
- **iPhone Controller Rumble Haptics:** Wired engine rumble events to native iPhone CoreHaptics feedback during gameplay.

---

## v0.2.0 (2026-12-14)

- **iOS Offline Shader Prebuilds:** Added `.m360` packing and millisecond tail-append merging for offline-compiled iOS `.metallib` and GPU `.binarchive` shader caches (`meta/shader_prebuild/`).
- **No-Boot Shader Precompile Sheet:** Precompile shaders directly from the iOS launcher before launching a title.
- **Storage Manager & Save Export/Import:** Built-in launcher storage management and portable save archive export/import.
- **Documentation & Showcase:** Added macOS, iPhone, and 2008 NXE-inspired launcher screenshots and sponsorship links.
