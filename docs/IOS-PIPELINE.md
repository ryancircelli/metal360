<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 iOS Pipeline (Zero-JIT Native Metal)

Metal360 brings Xbox 360 titles to **iOS 17+ (`arm64-iphoneos`)** using native **Metal** rendering, **zero JIT**, and a **`.m360`-only** single-file asset workflow — combining **ahead-of-time (AOT) static recompilation** for bundled titles with a **Universal Zero-JIT PowerPC VM (`[[clang::musttail]]`)** fallback so any `.m360` archive can launch on stock iOS.

Bundled titles are recompiled ahead of time to native arm64 C++ and linked into signed `.dylib` modules inside the `.ipa`, while unbundled `.m360` archives automatically execute through the engine's Zero-JIT threaded PowerPC VM (proven **60 FPS** on retail *Peggle Nights* with zero recompiled code). Neither path requires `MAP_JIT`, `pthread_jit_write_protect_np`, or runtime code generation — making Metal360 fully compatible with standard iOS W^X code signing (Xcode, TestFlight, AltStore, Feather).

---

## 1. Architecture Overview

```text
Metal360Launcher.app (iOS, arm64)
├── Metal360Launcher                  # Portrait SwiftUI launcher + forced-landscape UIKit Metal host
├── Metal360.entitlements             # extended-virtual-addressing + increased-memory-limit
├── GameModules/
│   ├── bo2/GameModule.json           # Per-title metadata (title_id, dylib, launch_modules, companion_dlls)
│   ├── nfsmw/GameModule.json
│   └── ...
└── Frameworks/
    ├── librexbase.dylib              # Shared ReXGlue runtime (signed)
    ├── librexkernel.dylib
    ├── librexgpu-xenos-metal.dylib   # Native Metal Xenos GPU backend
    ├── libSDL3.0.dylib               # UIKit + CoreAudio + MFi/GCController
    ├── FFmpeg.framework/             # LGPL-2.1 dynamic framework (for IPA distribution)
    ├── libmspack.framework/          # LGPL-2.1 dynamic framework (for IPA distribution)
    ├── libgame_bo2.dylib             # Recompiled BO2 SP (RTLD_LOCAL)
    ├── libgame_bo2mp.dylib           # Recompiled BO2 MP/Zombies companion XEX (RTLD_LOCAL)
    └── libgame_<id>.dylib            # Additional embedded signed game modules

<App Sandbox>/Documents/Metal360/       # Shown in the Files app
├── Games/
│   ├── bo2.m360                      # User-imported single-file .m360 container (base + TU + DLC + meta/)
│   ├── nfsmw.m360                    # Auto-routed by Title ID read from the .m360 header/TOC
│   └── ...
├── Saves/<title_id>/                 # Per-title saves, profiles, and shader caches
└── SaveStates/<game_id>/*.rexsp      # Save states

<App Sandbox>/Library/Application Support/Metal360/   # App-internal, hidden from Files
├── Bookmarks/                        # Security-scoped links to games kept in place
└── Logs/                             # Diagnostic logs and crash breadcrumbs
```

---

## 2. `.m360`-Only iOS Workflow & Automatic `title_id` Routing

On iOS, games are supplied exclusively as **single-file `.m360` archives** (see [M360-FORMAT.md](M360-FORMAT.md)):

1. **Pack on macOS:** Pack your retail ISO, GOD (SVOD) dump, or extracted game folder — together with STFS Title Updates, DLC, box art (`--cover`), and Metal shader seeds (`--shader-seed-dir`) — into one `.m360` file (optionally with **M360 v2** seekable LZ4 block compression to save device storage):
   ```sh
   metal360 pack-m360 \
     --content-tree /path/to/Content/0000000000000000/415608C3 \
     --cover /path/to/cover.png \
     --shader-seed-dir /path/to/shader_seed \
     --compress lz4 \
     -o bo2.m360
   ```
   To shrink an existing uncompressed `.m360` archive in place (verified before atomic replacement, preserving `meta/*` entries verbatim):
   ```sh
   metal360 compress-m360 bo2.m360 --in-place --compress lz4
   ```
   To add or update cover art or shader seeds later without rewriting multi-gigabyte game data, use millisecond tail-append merge:
   ```sh
   metal360 merge-m360 bo2.m360 --shader-seed-dir /path/to/shader_seed --cover /path/to/cover.png
   ```
2. **Import on iOS:** Transfer the `.m360` file via AirDrop, iCloud Drive, USB Files, or the in-app **Import `.m360`** picker (`UIDocumentPickerViewController`).
3. **Automatic `title_id` routing & Hybrid AOT / Universal Zero-JIT VM launch:** The launcher validates the 64-byte `.m360` header and JSON TOC in under 2 ms, reads `title_id` (e.g. `415608C3`), extracts `meta/cover.png` (or `cover.jpg`) directly for the library card, and mounts the archive via stateless `pread()` with zero extraction and zero `mmap` virtual-address pressure. If a matching AOT `GameModule.json` + `libgame_<id>.dylib` is bundled in the `.ipa`, the game launches at full native AOT speed; otherwise, the launcher automatically runs the archive's `default.xex` on the **Universal Zero-JIT PPC VM (`[[clang::musttail]]`)** with no per-game dylib required.

---

## 3. True In-App Multi-Game Switching & Companion Modules

### In-App Multi-Game Switching (`rex_ios_request_shutdown` + `RTLD_LOCAL`)
- Every embedded `libgame_<id>.dylib` is loaded with **`RTLD_LOCAL`** through the engine's game-registrar bridge so multiple recompiled titles never collide on global PPC symbol tables.
- Exiting a running game invokes **`rex_ios_request_shutdown()`**, cleanly draining the Metal command queue, tearing down guest threads and VFS mounts, releasing the 4 GiB guest address reservation, and returning to the launcher — allowing seamless **in-app switching** between any number of games in one session without force-quitting the app.

### Companion-XEX Handoff (`XamLoaderLaunchTitle`)
- Titles with separate campaign and multiplayer/Zombies executables (**Call of Duty: Black Ops II** and **Call of Duty: Black Ops**, `default.xex` ↔ `default_mp.xex`) appear as a **single unified card** in the launcher.
- When the game calls `XamLoaderLaunchTitle`, the iOS host seamlessly hands off to the embedded companion dylib (e.g. `libgame_bo2mp.dylib` or `libgame_bo1_mp.dylib`) with launch data preserved.

### Multi-DLL Companion Module Support
- Titles that dynamically load XEX-format DLLs or facade modules at runtime are compiled ahead of time and bundled alongside the main module:
  - **Halo 3:** `WaveShell-Xbox.dll`, `WavesLibDLL.dll`, `waves/L360.dll`, `waves/Q10.dll`
  - **Forza Horizon:** `SpeechFacade_default.xex`, `XMediaFacade_default.xex`
  - **Need for Speed: Hot Pursuit (2010):** `Alaska.xex.DLL`
  - **Need for Speed: Most Wanted (2012):** `HAWAII.XEX.DLL`

---

## 4. Presentation, Input & Shader Precompilation

- **Portrait Launcher + Forced-Landscape Gameplay:** The 2008 NXE-inspired SwiftUI launcher runs naturally in **portrait** for one-handed browsing and importing; launching any game automatically transitions the UIKit `CAMetalLayer` host view controller to **forced landscape** (`UIInterfaceOrientationMaskLandscape`).
- **120 Hz GPU-Layer Wing Touch Gamepad & CoreMotion Gyro Aiming:** Native UIKit/CALayer multi-touch overlay mounted on the left and right wings of the landscape viewport (GPU-composited 120 Hz thumbsticks with smoothed response curves, floating or fixed dual sticks, D-Pad, `A`/`B`/`X`/`Y` diamond, analog `LT`/`RT` and `LB`/`RB` shoulders, `Back`/`Guide`/`Start` pills, haptic rumble feedback, visual drag-to-reposition layout editor with per-game persistence, and optional CoreMotion gyroscope aiming). Automatically hides when a physical Bluetooth/MFi controller (`GCController`) is connected, merging touch and hardware input through `rex::hid::TouchInputBridge`.
- **Live FPS, Device Headroom HUD & Wi-Fi Diagnostics:** Per-game and global toggle for a lightweight on-screen frame-rate & device headroom overlay (FPS, frame time, thermal state, memory footprint), plus an opt-in local Wi-Fi diagnostics dashboard for live telemetry inspection.
- **Shader Precompilation (`Warming Shaders` + Precompile Before Play):**
  - `.m360` archives containing `meta/shader_seed/<TITLE_ID>.{xsh,metal.xpso}` or `meta/shader_prebuild/` automatically feed `MetalPipelineCache` at startup (with the `.ns1` binary-archive path fix ensuring prebuilt pipelines load cleanly).
  - When **Precompile Before Play** is enabled, the iOS host displays a live **`Warming Shaders`** progress overlay backed by the engine's C-ABI shader-precompile progress callback before presenting gameplay, eliminating mid-game shader compilation stutters.

---

## 5. Required Entitlements & 16 KiB Page Alignment

ReXGlue reserves a contiguous **4 GiB+ guest virtual address space** (`0x100000000` virtual + physical alias views). The iOS app requires two Apple kernel entitlements (template at [templates/ios/Metal360.entitlements](../templates/ios/Metal360.entitlements)):

1. **`com.apple.developer.kernel.extended-virtual-addressing` (`true`)** — Xcode capability *Extended Virtual Addressing*, permitting contiguous 4 GiB+ guest `mmap` reservations on 64-bit iOS 17+ devices.
2. **`com.apple.developer.kernel.increased-memory-limit` (`true`)** — Xcode capability *Increased Memory Limit*, raising the Jetsam physical RAM ceiling so 512 MiB Xbox 360 RAM plus Metal render targets and texture caches fit comfortably.

> **16 KiB Pages:** iOS arm64 uses 16 KiB host pages (matching Apple Silicon macOS). The SDK automatically enables `REX_PHYSICAL_OFFSET_IN_CODE=1` on `APPLE` + `arm64`, adding the `0xE0000000` physical view offset in recompiled code without needing 4 KiB `mmap` granularity.

---

## 6. Cross-Compiling & Packing an iOS `.ipa`

### 6.1 Cross-Compile the `rexglue-sdk` Runtime (`ios-arm64`)

```sh
cmake --preset ios-arm64
cmake --build --preset ios-arm64-release -- -j 4
```

Key iOS CMake configuration details:
- Deployment target: `iOS 17.0`, `-arch arm64`, `REX_PLATFORM_IOS=1`.
- Native Metal backend (`rexgpu-xenos-metal`) with UIKit `CAMetalLayer` presentation (`REXGLUE_GPU_VULKAN=OFF`, `REX_METAL_NO_CONVERTER=1`).
- SDL3 configured with `uikit`, `metal`, `coreaudio`, `mfi`, `virtual` (`SDL_HIDAPI_LIBUSB=OFF`, `SDL_DIALOG=OFF`, `SDL_VULKAN=OFF`).
- `posix_spawn` split-screen and host AIR CLI optimizer are disabled on `REX_PLATFORM_IOS`; single-copy mode and precompiled iOS `.metallib` / runtime `MTLDevice` compilation are used instead.

### 6.2 Build the Unsigned Launcher IPA & Pack Game Dylibs

```sh
# 1. Build unsigned Payload/Metal360Launcher.app IPA (no Apple Developer account required)
apps/launcher/scripts/build_ios_ipa.sh ./out/Metal360Launcher.ipa

# 2. Embed compiled arm64-iphoneos game dylibs + shared rex* runtime frameworks into the IPA
python3 apps/launcher/scripts/pack_ios_game_ipa.py \
  --base-ipa ./out/Metal360Launcher.ipa \
  --output ./out/Metal360-iOS.ipa \
  ...
```

Run `python3 apps/launcher/scripts/pack_ios_game_ipa.py --help` for the full set of `--game` / `--sdk-lib-dir` / `--framework` flags.

### 6.3 Standalone per-game `.ipa` (own icon, name and bundle id)

A standalone app is the launcher reduced to one game: its own Home Screen icon and name, bundle id
`io.metal360.game.<title_id_lower>`, only that game's dylib(s) plus the engine dylibs, and no game carousel. The
multi-game `Metal360Launcher.ipa` is unchanged.

**From a disc image or game folder** (recompiles the game for `arm64-iphoneos`, then packs):

```sh
metal360 build "Need for Speed Most Wanted.iso" --target ios \
  --embed-m360 nfsmw.m360 \
  --base-ipa ./out/Metal360Launcher.ipa \
  --out "Need for Speed Most Wanted.ipa"
```

`--target ios` compiles `libgame_<id>.dylib` (and the engine dylibs) with the iPhoneOS SDK from Xcode (`--ios-sdk-dir`
overrides it) and writes the unsigned `.ipa` to `--out` (default: `<Name>.ipa` in the current folder). Without
`--base-ipa` the launcher is built with `build_ios_ipa.sh`. Use `--engine-dylib-dir` to pack prebuilt engine dylibs
instead of the ones built beside the game, `--shader-seed-dir` / `--shader-prebuild-dir` to bundle shader caches,
`--icon` for a custom icon, and `--multi-game` to pack into the multi-game launcher instead.

**From dylibs you already built:**

```sh
metal360 pack-ipa --standalone \
  --base-ipa ./out/Metal360Launcher.ipa \
  --engine-dylib-dir ./out/ios-arm64/Release \
  --game-module ./out/games/nfsmw \
  --embed-m360 nfsmw.m360 \
  --output "Need for Speed Most Wanted.ipa"
```

`metal360 pack-ipa` wraps `apps/launcher/scripts/pack_ios_game_ipa.py`; without `--standalone` it packs any number of
`--game-module`s into the multi-game launcher.

Standalone options:

| Option | Meaning |
|---|---|
| `--bundle-id` | default `io.metal360.game.<title_id_lower>` (e.g. `io.metal360.game.454107d9`) |
| `--display-name` | Home Screen name; default is the game's `displayName` from `GameModule.json` |
| `--icon` | PNG/JPEG, center-cropped square, resized to every iOS icon size with `sips` |
| `--embed-m360` | ships the `.m360` as `GameData/<TITLE_ID>.m360`, stored uncompressed so the app can `pread()` it; its `meta/cover` becomes the icon unless `--icon` is given |

The Info.plist gets `CFBundleDisplayName`, `CFBundleName`, `CFBundleIdentifier` and
`Metal360StandaloneTitleID = <TITLE_ID>`.

**On the device:** with a `.m360` embedded (or already imported into `Documents/Metal360/Games/`) the app starts
straight into the game. Without one (a thin `.ipa`, roughly 40 to 60 MB) it opens a single-game Home screen: cover art,
**Import .m360** / **Download from URL**, then **Play**, **Precompile Shaders** and **Game Settings**. Returning from
gameplay lands on that Home screen and does not relaunch the game. An `.m360` imported into Documents takes priority
over the embedded one.

### 6.4 Per-Game Dylib Binary Slimming

`cmake/CMakeLists.ios.txt.in` compiles each embedded `libgame_<id>.dylib` for minimal `.ipa` footprint and fast
`dlopen` without degrading hot-loop execution speed:

- **Hidden visibility (`-fvisibility=hidden -fvisibility-inlines-hidden`):** Internalizes every recompiled guest
  function (`sub_8xxxxxxx`), thunk, and table so only the required host entrypoints (`rex_ios_run_title` via
  `REX_DETAIL_EXPORT` and `rex::RegisterGame` via `__attribute__((visibility("default")))`, plus host-allocator
  `operator new`/`delete` forwarders) remain in the Mach-O export trie.
- **Section GC & local symbol stripping (`-ffunction-sections -fdata-sections`, `-Wl,-dead_strip`, `-Wl,-x`):**
  Eliminates unreachable code and data (such as unreferenced function-registration tables) and strips local symbols at
  link time, making a separate `strip -x` pass unnecessary.
- **`-O2` + derived `-flto=thin` (instead of `-Oz`):** Release builds compile recompiled guest code at `-O2` (with
  derived ThinLTO propagated to both compile and link options) unless overridden via `REXGLUE_RECOMP_OPTIMIZATION`.
  `-Oz` shrinks binaries slightly further (~3.5 MiB raw on *Need for Speed: Most Wanted*), but enables machine outlining
  and disables NEON vectorization/inlining in tight guest loops; `-O2` + visibility/dead-stripping/local-strip delivers
  a ~27% raw `.dylib` reduction (~19% `.ipa` ZIP reduction) and drops exported symbols from >100k to 22 with zero
  hot-loop penalty.

---

## 7. LGPL-2.1 Compliance on iOS (`FFmpeg` & `libmspack`)

For iOS `.ipa` distribution under **LGPL-2.1 Section 6**:
- Bundle `FFmpeg` (`libavutil` + `libavcodec`) and `libmspack` as **dynamic `.framework` binaries** inside `Metal360Launcher.app/Frameworks/` (`FFmpeg.framework`, `libmspack.framework`) signed with the app's provisioning profile, rather than statically linking them into the main binary.
- Provide the corresponding LGPL-2.1 source archive and build scripts so users can rebuild and re-sign replacement frameworks in the `.ipa`.
- `src/metal360/ios.py` tracks `lgpl_frameworks` explicitly in the iOS bundle manifest so packaging verification catches missing dynamic frameworks.

---

## 8. Self-Hosted AltStore / Feather `source.json` Feed

You can host your own private AltStore or Feather app source on any HTTPS server (e.g. a local web server, GitHub Pages, or a private VPN host) to install and update your self-built `.ipa` over the air:

1. Host the built `.ipa`, an icon PNG, and a `source.json` manifest over HTTPS at `https://<your-host>/source.json`:

```json
{
  "name": "Metal360 (Self-Hosted)",
  "identifier": "io.metal360.source",
  "sourceURL": "https://<your-host>/source.json",
  "apps": [
    {
      "name": "Metal360",
      "bundleIdentifier": "io.metal360.launcher",
      "developerName": "Metal360 Contributors",
      "subtitle": "Native Metal Xbox 360 Static Recompilation Launcher",
      "localizedDescription": "Zero-JIT ahead-of-time recompiled Xbox 360 launcher for iOS. Bring your own legally dumped .m360 archives.",
      "iconURL": "https://<your-host>/icon.png",
      "tintColor": "#107C10",
      "versions": [
        {
          "version": "0.4.0",
          "buildVersion": "1",
          "date": "2026-12-14",
          "localizedDescription": "Hybrid AOT + Universal Zero-JIT PPC VM, M360 v2 compression, 2x Frame Gen, Play With Friends, 120 Hz touch/gyro, Achievements, iCloud Save Sync, and Save States.",
          "downloadURL": "https://<your-host>/Metal360-iOS.ipa",
          "size": 0
        }
      ],
      "appPermissions": {
        "entitlements": [
          "com.apple.developer.kernel.extended-virtual-addressing",
          "com.apple.developer.kernel.increased-memory-limit"
        ],
        "privacy": {}
      }
    }
  ]
}
```

2. Update `"size"` to the exact byte size of `Metal360-iOS.ipa` (`stat -f%z Metal360-iOS.ipa`).
3. In **AltStore** or **Feather**, add `https://<your-host>/source.json` under **Sources** and tap **Install**.
4. Import your `.m360` files via the Files app or AirDrop and launch directly from the Metal360 library.
