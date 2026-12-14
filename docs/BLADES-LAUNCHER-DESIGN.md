<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 Console Launcher — Architecture & Design

## 1. Overview & Clean-Room Design Goals

The **Metal360 Console Launcher** (`apps/launcher/`) is a clean-room (`0BSD`), native multiplatform SwiftUI + UIKit launcher targeting **macOS 14+** (`Metal360.app`) and **iOS 17+** (`Metal360Launcher.app`) from a single shared Swift package.

- **2008 NXE-Inspired Original Visual Language:** Inspired by the iconic 2008 New Xbox Experience (NXE) horizontal card carousel and layered dashboard aesthetic — implemented with 100% original Metal360 geometry, typography (system SF Pro / SF Rounded), SF Symbols, procedural surface gradients, and procedural app icons (`generate_app_icon.py`). Zero copyrighted third-party artwork, icons, fonts, audio, or trademarked logos.
- **Cover Art Cards & Unified Multi-XEX Presentation:** Displays rich cover-art cards sourced directly from embedded `.m360` `meta/cover.png` / `meta/cover.jpg` assets (or macOS `.app` bundle icons), with clean procedural fallbacks. Multi-executable titles (**Black Ops II**, **Black Ops** SP + MP/Zombies) appear as a **single unified card** with seamless `XamLoaderLaunchTitle` handoff.
- **Unified Input:** First-class navigation across **physical game controllers** (`GameController` / `GCController`), **touch-native carousel gestures** (iOS), and **mouse & keyboard** (macOS).
- **Zero-Magic Integration:** Reads `.m360` headers/TOCs directly via `pread()`, macOS `Info.plist` metadata (`Metal360Game`, `Metal360SupportName`, `Metal360Build`, `CFBundle*`), and `.rexsp` savepoints produced by `metal360`.

---

## 2. Dashboard Channels & Views

The launcher organizes your library and console controls into focused dashboard channels navigable via controller bumpers, keyboard shortcuts, or touch swipes:

| Channel | Purpose | macOS (`Metal360.app`) | iOS (`Metal360Launcher.app`) |
| :--- | :--- | :--- | :--- |
| **My Games** | Touch-native cover-art card carousel & grid, title metadata (`title_id`, `game_id`, DLC/TU badges, shader-seed badge), Solo launch, Quick Split Screen launch. | Scans `~/Games/Launchers/*.app` (configurable) and `.m360` archives. | Scans embedded `GameModule.json` catalog matched automatically by `title_id` against imported `.m360` files. |
| **Save States** | Per-game `.rexsp` snapshot browser with timestamp, byte size, quick-resume launch (`REX_KERNEL_LOAD_SAVEPOINT`), and snapshot management. | Reads `~/Library/Application Support/<support_name>/savepoints/`. | Reads `<Documents>/Metal360/Savepoints/<game_id>/`. |
| **Split Screen** | Local multi-instance launcher: **2, 3, or 4 copies** (`REX_SPLIT_SCREEN_COPIES`) and audio routing (**First Copy Only** vs **All Copies**, `REX_UI_SPLIT_SCREEN_AUDIO`). | Full support: tiles and launches selected game with split-screen env vars. | Clean platform notice for single-instance iOS mode with one-tap Solo launch. |
| **Settings** | Global and per-game settings: **Show FPS**, **Precompile Before Play** (`Warming Shaders`), fullscreen/windowed, VSync, render scale, **Quiet Mode** vs **Performance Mode**, **Virtual Touch Gamepad** layout editor, and library / `.m360` import controls. | Folder picker for launchers root + Touch Gamepad layout preview. | Files app (`UIDocumentPickerViewController`) `.m360` import + live Touch Gamepad editor. |

---

## 3. Navigation & Input Model

All three input modalities drive a single observable navigation model:

| Action | Physical Controller (`GCController`) | Touch (iOS) | Keyboard / Mouse (macOS) |
| :--- | :--- | :--- | :--- |
| **Switch Channel** | `LB` / `RB` | Horizontal swipe or tap channel tab | `[` / `]`, `⌘1`–`⌘4`, or click channel tab |
| **Browse Cover Cards** | D-Pad or Left Thumbstick (debounced repeat) | Touch-native horizontal carousel swipe / tap | Arrow keys (`↑`/`↓`/`←`/`→`) or Pointer |
| **Launch / Select** | `A` (South face button) | Tap card / Play button | `Return` / `Space` or Click |
| **Per-Game Settings / Options** | `X` / `Menu` | Tap gear button on card | `I` or click Options |
| **Back / Dismiss** | `B` (East face button) | Back gesture / Tap | `Escape` |
| **Quick Split-Screen** | `Y` (North face button on Games) | — | `S` (on Games) |

Controller discovery listens to `GCControllerDidConnect` / `GCControllerDidDisconnect` notifications and binds `extendedGamepad` and `microGamepad` profiles automatically without polling.

---

## 4. macOS Discovery, Packaging & Launch Pipeline

### 4.1 Building `Metal360.app`
```sh
apps/launcher/scripts/build_macos_app.sh ~/Applications/Metal360.app
```
Builds the Release `Metal360LauncherMac` Swift executable, generates `AppIcon.icns` procedurally via `generate_app_icon.py` + `sips` + `iconutil`, writes `Info.plist` (including `GCSupportsGameMode` / `LSSupportsGameMode`), and ad-hoc signs the bundle.

### 4.2 App Bundle & Savepoint Discovery (`LauncherLibraryScanner`)
1. Scans the configured launchers directory (default `~/Games/Launchers/`) for `*.app` bundles.
2. Reads `<Bundle>.app/Contents/Info.plist`:
   - Requires `Metal360Game` and `CFBundleExecutable`.
   - Reads `Metal360SupportName`, `CFBundleDisplayName` / `CFBundleName`, `CFBundleIdentifier`, `CFBundleShortVersionString`, `CFBundleIconFile`, and `Metal360Build`.
   - Verifies `Contents/MacOS/<CFBundleExecutable>` exists and is executable.
3. Inspects `~/Library/Application Support/<Metal360SupportName>/savepoints/` for `*.rexsp` files and optional sidecar metadata.

### 4.3 Launch Specification (`LaunchSpec`)
`LaunchSpecBuilder` builds a deterministic launch spec (executable URL, arguments, working directory, environment):
- **Solo Launch:** Sets `METAL360_NO_DIALOG=1`, applies per-game and global settings (`REX_UI_FULLSCREEN`, `REX_GPU_VSYNC`, `REX_RENDER_SCALE`, `REX_UI_SHOW_FPS`, `METAL360_QUIET_MODE`), and optionally `REX_KERNEL_LOAD_SAVEPOINT`.
- **Split Screen Launch (2–4 Copies, macOS):** Sets `REX_SPLIT_SCREEN_COPIES=<2|3|4>`, `REX_UI_SPLIT_SCREEN_AUDIO=<first_only|all>`, `REX_UI_FULLSCREEN=false`, and `METAL360_NO_DIALOG=1`.

---

## 5. iOS Multi-Game Mode & Portrait-to-Landscape Flow

On iOS, the launcher operates on **embedded signed `libgame_<id>.dylib` modules** paired with **user-imported `.m360` archives** (see [IOS-PIPELINE.md](IOS-PIPELINE.md)):

1. **Portrait Browsing & `.m360` Import:** The launcher runs in **portrait** for comfortable one-handed browsing. Tapping **Import `.m360`** opens `UIDocumentPickerViewController` (registered for UTI `io.metal360.archive`), validates the archive header/CRC32, reads `title_id` and `meta/cover.png`, and links it to the matching embedded `GameModule.json`.
2. **Precompile Before Play (`Warming Shaders`):** If the `.m360` contains `meta/shader_seed/` and precompilation is enabled, launching displays a live `Warming Shaders` progress overlay driven by the engine's C-ABI progress callback.
3. **Forced-Landscape Metal Host & In-App Switching:** Once ready, the UIKit `CAMetalLayer` game host locks to **landscape**, loads the game dylib with `RTLD_LOCAL`, and runs the title natively. Exiting the game calls `rex_ios_request_shutdown()`, cleanly tearing down the engine and returning to the portrait launcher so you can immediately launch another title in the same session.

---

## 6. Wing-Mounted UIKit Multi-Touch Gamepad (iOS)

During landscape gameplay on iPhone and iPad, a native **UIKit multi-touch gamepad overlay** mounts ergonomically along the left and right wings of the screen:

- **Control Clusters:**
  - **Left Wing:** Left Thumbstick (configurable **Floating** or **Fixed** anchor) + 4-way D-Pad + `LB` / analog `LT` triggers.
  - **Right Wing:** Right Thumbstick (Floating or Fixed) + `A`/`B`/`X`/`Y` diamond cluster + `RB` / analog `RT` triggers.
  - **Top Center:** Compact `Back`, `Guide` (in-game Metal360 menu / exit to launcher), and `Start` pills.
- **Auto-Hide with Physical Controller:** Observes `GCController.controllers()`. When `autoHideWithHardwareController` is enabled (default `true`) and a Bluetooth/MFi controller is connected, the overlay hides cleanly and reappears automatically if the controller disconnects.
- **Customization & Persistence (`TouchPadLayout`):** Persists `opacity` (`0.15`–`0.95`), `controlScale` (`0.75`–`1.35`), `thumbstickMode` (`floating` | `fixed`), `hapticFeedbackEnabled`, `autoHideWithHardwareController`, and per-cluster normalized `(x, y)` offsets as JSON (`Codable`), feeding `rex::hid::TouchInputBridge` in real time.

---

## 7. Package Structure (`apps/launcher/`)

```text
apps/launcher/
├── Package.swift
├── Sources/
│   ├── Metal360LauncherCore/         # Pure Foundation library (macOS 14+ & iOS 17+)
│   │   ├── Models.swift              # Channel/tab, GameEntry, SaveStateEntry, LauncherSettings, TouchPadLayout
│   │   ├── LauncherLibraryScanner.swift  # macOS .app plist, .m360 header/TOC, savepoint & iOS GameModule scanner
│   │   └── LaunchSpec.swift          # Solo & Split Screen launch spec builder + macOS Process runner
│   ├── Metal360BladesUI/             # Shared SwiftUI multiplatform UI (macOS 14+ & iOS 17+)
│   └── Metal360LauncherMac/          # Thin macOS SwiftUI executable entry point
├── ios/                              # Xcode project, UIKit Metal host, wing-mounted touch gamepad, Info.plist
├── scripts/                          # build_macos_app.sh, build_ios_ipa.sh, pack_ios_game_ipa.py, generate_app_icon.py
└── Tests/
    └── Metal360LauncherCoreTests/    # XCTest suite with isolated temp fixtures
```
