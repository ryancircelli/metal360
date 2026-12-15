# Metal360 iOS Game Host

How `Metal360Launcher.ipa` hosts embedded `arm64-iphoneos` titles. Clean-room, 0BSD.

## Runtime ABI

| Symbol | Library | Bound by |
| --- | --- | --- |
| `int rex_ios_run_title(int argc, char** argv)` (`REX_TITLE_DYLIB`) | `Frameworks/libgame_<id>.dylib` | `IOSGameSessionController` (`dlopen` + `dlsym`) |
| `rex_touch_input_set(lx, ly, rx, ry, lt, rt, uint16 buttons, uint8 active)` | `Frameworks/librexbase.dylib` | `Metal360RuntimeBridge` (`dlsym(RTLD_DEFAULT)`) |
| `rex_touch_input_clear()` / `rex_touch_input_set_connected(uint8)` | `Frameworks/librexbase.dylib` | `Metal360RuntimeBridge` |

If no engine is bundled (UI-only preview builds, macOS, tests), the bridge does nothing.
Touch buttons use the XInput bitmask (`A = 0x1000`, `START = 0x0010`, `GUIDE = 0x0400`, ...).

The title runs on a dedicated 16 MiB-stack thread (set `"runOnMainThread": true` in the manifest to run it on the main thread instead) with:

```
argv = [<id>, --game_data_root=<assets>, --user_data_root=Documents/Metal360/Saves/<title_id>,
        --cache_root=Documents/Metal360/Saves/<title_id>/cache,
        --gpu.driver=metal, <extraArguments...>]
env  = METAL360_IOS_{MODULE_DYLIB,ASSETS_DIR,SUPPORT_DIR,SAVEPOINTS_DIR,ASSET_SOURCE,SHADER_PREBUILD_DIR},
       REX_KERNEL_LOAD_SAVEPOINT (when resuming a .rexsp), REX_GPU_VSYNC, REX_RENDER_SCALE
```

The runtime keeps process-wide state, so only one title can run per app process. "Exit" in the host closes the app after you confirm.

## On-device layout

```
Metal360Launcher.app/
  Frameworks/lib*.dylib, libgame_<id>.dylib
  GameModules/<id>/GameModule.json
  SeedSupport/<title_id>/     first launch: copied to Documents/Metal360/Saves/<title_id>/ only if that folder is absent/empty
  ShaderPrebuild/<id>/            first launch: copied to Saves/<title_id>/cache/ only if absent
  Data/<id>/                      optional read-only assets (personal sideload builds)
Documents/Metal360/               visible in Files > On My iPhone > Metal360
  Games/<title_id>.m360 (or Games/<title_id>/)  Saves/<title_id>/  SaveStates/<id>/
Library/Application Support/Metal360/   app-internal, not shown in Files
  Bookmarks/  Logs/
```

Assets are looked up in this order: `Documents/Metal360/Games/<title_id>/` (it must contain `requiredAssetMarker`, or any file when there is no marker), then bundled `Data/<id>/`.

`GameModule.json`:

```json
{ "id": "nfsmw", "displayName": "...", "titleId": "454107D9", "dylibName": "libgame_nfsmw.dylib",
  "version": "1.0.0", "requiredAssetMarker": "GLOBAL/GLOBALA.BUN",
  "entrySymbol": "rex_ios_run_title", "gpuDriver": "metal", "extraArguments": [], "runOnMainThread": false }
```

Only the first four keys are required.

## Packing a game-embedded IPA

```sh
apps/launcher/scripts/build_ios_ipa.sh                       # base unsigned ipa
apps/launcher/scripts/pack_ios_game_ipa.py \
  --base-ipa <stage-dir>/Metal360Launcher.ipa \
  --engine-dylib-dir <engine>/out/ios-arm64/Release \
  --game-module <dir with GameModule.json + libgame_nfsmw.dylib> \
  --seed-support-dir <support folder with the career save> \
  [--shader-prebuild-dir DIR] [--bundled-data-dir DIR] \
  --output <stage-dir>/Metal360Launcher-nfsmw.ipa
```

What the packer does:

- Embeds every non-symlink `lib*.dylib` it finds, after checking each is arm64 and built for the iOS platform.
- Rewrites install names and dependencies to `@rpath/<name>`, resolving symlink aliases (for example `libSDL3.dylib` to `libSDL3.0.dylib`).
- Removes absolute `LC_RPATH`s and adds `@loader_path`.
- Removes code signatures. The output is unsigned; Feather signs it.
- Fails if any non-system dependency doesn't resolve inside `Frameworks/`.
- Checks `Info.plist` with `plutil -lint`.
- Writes `manifest.ios.json`, which records the sha256 of every dylib.
- Produces a reproducible zip: entries are sorted and timestamps are fixed.

With several game modules, use `NAME=DIR` for the per-game flags.

## Diagnostics and on-device logs

`DiagnosticLogStore` (Core) starts when the app launches, before any engine code loads. It writes to `Library/Application Support/Metal360/Logs/`, which is not shown in Files. Use the Export button below to get a copy:

- **Per-launch log:** `metal360-<YYYYMMDD-HHMMSS>.log`. The newest 20 are kept, and the `latest.log` symlink points to the current one. Each log records:
  - device model, iOS version, physical and available memory (`os_proc_available_memory`), and the `Frameworks/` list
  - the `dlopen`/`dlsym` result for the game, with the exact `dlerror()` text on failure
  - whether the touch ABI was found, plus the launch argv and environment
  - the game's exit code
- **Engine output:** while a game runs, stdout and stderr are teed through a pipe (`dup2`) to both the console and the log. Every rexglue, Metal and SDL3 line ends up in the file.
- **Crash breadcrumbs:** signal handlers for `SIGABRT`, `SIGSEGV`, `SIGBUS`, `SIGILL` and `SIGTRAP` write `last-crash.txt` without allocating any memory, then re-raise the signal so the system still records a normal crash report.
  - On the next launch, the Games blade shows a banner with the crash and the last 25 lines of the run that crashed.
  - Install order matters: the handlers go in before the engine starts, so engine handlers installed later take priority.
- **Export:** one button, available in Settings › Diagnostics, the header log button, the Games-blade failure banner, and the in-game failure banners.
  - It builds a combined `.txt` (`last-crash.txt` + the crashed run's log + `latest.log`) and opens Save to Files. Choose iCloud Drive › Metal360 › Logs, and the file syncs to the Mac at `~/Library/Mobile Documents/com~apple~CloudDocs/Metal360/Logs/`.
  - A ShareLink next to it offers AirDrop and Mail.
- **iCloud mirror:** if the signing profile grants an iCloud container, logs are also copied there automatically. Feather certificates usually don't, and that case is skipped silently; no iCloud entitlement is ever required.
