<!-- SPDX-License-Identifier: 0BSD -->
# App Store Connect Listing

Paste each field below exactly as shown. Every limit is Apple's. Counts are characters, checked by script before commit. Copy contains no third-party trademarks and no commercial game names (Guidelines 4.1, 4.7, 5.2). Keep it that way when editing.

Each field sits in a fenced block with a `<!-- field: ... -->` marker so the check script in the last section can recount it.

## App Information

| Field | Value |
|---|---|
| Bundle ID | `io.metal360.launcher` (matches the Xcode project; see [SUBMISSION_GUIDE.md](SUBMISSION_GUIDE.md)) |
| Primary category | Entertainment |
| Secondary category | Utilities |
| Age rating | 4+ (the app bundles no content; answer the questionnaire honestly, see note below) |
| Copyright | © 2026 Ryan Circelli |
| Price | Free |
| Privacy nutrition label | Data Not Collected |
| Privacy Policy URL | https://github.com/ryancircelli/metal360/blob/main/docs/PRIVACY.md |
| Support URL | https://github.com/ryancircelli/metal360/issues |
| Marketing URL | https://github.com/ryancircelli/metal360 |

The Privacy Policy URL only works once `docs/PRIVACY.md` is on `main` of the public repo. Check it opens in a logged-out browser before you submit.

**Age rating note.** 4+ is right for what ships: no games, no web browsing, no user-generated content in the app. Apple's questionnaire asks about the app's own content, so answer "None" throughout. If Apple raises the rating during review because users can load their own software, accept their rating; do not argue it.

## Name (max 30)

<!-- field: name limit=30 -->
```
Metal360
```

## Subtitle (max 30)

<!-- field: subtitle limit=30 -->
```
Retro Console Player
```

## Promotional Text (max 170)

Editable at any time without a new build.

<!-- field: promo limit=170 -->
```
Play your own retro console game archives on iPhone and iPad. Zero-JIT engine, MetalFX upscaling, 2x frame generation, touch or controller play. No data collected.
```

## Keywords (max 100)

Comma-separated, no spaces after commas.

<!-- field: keywords limit=100 -->
```
retro,console,player,gamepad,controller,touch controls,upscaler,archive,library,save backup,tv,vm
```

## Description (max 4000)

<!-- field: description limit=4000 -->
```
Metal360 is a retro console player for iPhone and iPad. Bring your own game archives, and Metal360 runs them on Apple silicon with a clean-room engine written for Metal.

IMPORTANT: Metal360 does not include any games, ROMs, BIOS, or copyrighted software. Users must supply their own legally backed-up .m360 archives.

NO JIT, NO GAME CODE GENERATED AT RUNTIME
Metal360 runs on a threaded, interpreter-style virtual machine built for Apple silicon. It never generates machine code while it runs, never asks for JIT permission, and never loads extra code from your archives. It works on a stock iPhone with standard code signing.

LOOKS SHARP, RUNS SMOOTH
- MetalFX Spatial Upscaling: render at a lower internal resolution and upscale to your screen.
- 2x Frame Generation: optional GPU frame interpolation for smoother motion, set globally or per game.
- Adjustable render scale and refresh rate.
- Shaders compile on your device, with a one-time warm-up bar so play stays smooth after.
- Live FPS and device headroom overlay: frame rate, frame time, thermal state and memory.

CONTROLS THAT FIT YOU
- Customizable touch controls with a drag-to-place layout editor. Save a layout for each game.
- Built-in layout presets, including one for racing-style games.
- Optional gyro aiming.
- Bluetooth and wired game controllers, picked up automatically. Touch controls hide when a controller connects.
- Play with more than one controller on a single device.

YOUR LIBRARY, YOUR FILES
- Import .m360 archives from the Files app, AirDrop, iCloud Drive or a web address you enter.
- Send a game from your own Mac over Wi-Fi with the metal360 command-line tool. A PIN protects the transfer.
- Quick Resume: pick up where you left off.
- Save Backup: pack a game's saves into a single zip file and restore them on another device.
- Everything stays on your device.

BIG SCREEN
- TV Mode: play on a TV through AirPlay or a USB-C to HDMI adapter, with your phone as the controller.

PLAY WITH FRIENDS
- System Link: local multiplayer with nearby Metal360 devices over Wi-Fi.
- Optional online relay: connect through a relay server that you run yourself. Metal360 does not provide one.

PRIVATE BY DESIGN
- No accounts, no analytics, no tracking, no ads, no third-party SDKs.
- Data Not Collected.

REQUIREMENTS
- iOS 17 or later on a recent iPhone or iPad.
- Your own .m360 game archives. Metal360 ships with an empty library.

Metal360 is an independent project and is not affiliated with, endorsed by, or sponsored by any console maker or game publisher. All product names and trademarks belong to their respective owners.
```

## What's New in Version 0.5.0 (max 4000)

<!-- field: whats_new limit=4000 -->
```
Metal360 0.5.0 gets the app ready for the App Store.

- New: Quick Resume. Reopen a game and continue where you left off.
- New: Save Backup. Export a game's saves to one zip file and restore them on another device.
- New: Send games to your iPhone over Wi-Fi from your Mac with the metal360 command-line tool.
- New: Per-game touch layout presets, including a racing preset, and an in-game layout editor.
- New: Custom gamertag for System Link.
- New: Share logs with one tap, and a refresh rate setting.
- New: Achievement chime.
- Improved: Every game now loads through the one universal engine. No per-game files are needed.
- Improved: Cleaner pause and resume when you leave the app and come back.
- Privacy: no data collected, no tracking, and a privacy manifest is included.
```

## Review fields

| Field | Value |
|---|---|
| Sign-in required | No |
| Contact | support through the Support URL above |
| Notes | paste [REVIEW_NOTES.md](REVIEW_NOTES.md) |
| Export compliance | Uses standard encryption only (HTTPS and the OS crypto libraries): answer "Yes, exempt". Set `ITSAppUsesNonExemptEncryption` to false in the build if it is not already. |

## Screenshot plan

Apple requires at least one set. Upload the 6.9" set; the 6.5" set is only needed if you want to override App Store Connect's automatic scaling. Upload an iPad set because the app runs on iPad (`TARGETED_DEVICE_FAMILY = 1,2`).

| Set | Pixels (portrait) | Required? |
|---|---|---|
| iPhone 6.9" | 1320×2868 | Yes |
| iPhone 6.5" | 1284×2778 | If you don't want auto-scaling |
| iPad 13" | 2064×2752 | Yes, since the app supports iPad |

Landscape files are the same sizes swapped (for example 2868×1320). Use whichever orientation matches what you capture, and keep one orientation per screen.

**Zero copyrighted artwork.** Capture only on a build that holds no commercial game. The empty library is a feature, not a gap. For any gameplay screen, use only a clean-room test archive built from the repo's own freely licensed test program (the same one the boot gate uses), never a retail game. Do not let cover art from any commercial title appear, not even in the background of a screen. Run `python3 tools/safety/appstore_audit.py` before capturing so the build is the App Store flavour.

Capture on the Simulator or a real device with the App Store build (`-DMETAL360_APP_STORE`). In the Simulator: Device → Screenshot, or `xcrun simctl io booted screenshot file.png`. Check pixel size with `sips -g pixelWidth -g pixelHeight file.png`.

| # | Screen | What to show | Caption (optional, ≤ 6 words) |
|---|---|---|---|
| 1 | Library, empty state | The empty library with the **Import** button and the line saying you supply your own archives. No cover art. | Bring your own games |
| 2 | Game settings | MetalFX upscaling, 2x Frame Generation and render scale rows for the clean-room test archive. | Sharper and smoother |
| 3 | Touch Layout Editor | Landscape. The on-screen controls mid-drag over the clean-room test program's output. | Controls you can move |
| 4 | Quick Resume and Save Backup | The game detail sheet showing Quick Resume and Save Backup rows. | Pick up where you left off |
| 5 | TV Mode and Controllers | The TV Mode and Controllers screen with a controller listed. No game picture. | Big screen, your controller |

Pre-upload check for every image: no trademarks in the UI text, no commercial cover art, no personal data (device name, gamertag, Wi-Fi address, PIN) visible.

## Character-count check

Run from the repo root. It reads this file, recounts every field and exits non-zero if any is over its limit. Check trademarks by eye and with `tools/safety/appstore_audit.py`.

```sh
python3 - <<'PY'
import re, sys, pathlib
text = pathlib.Path("docs/app-store/LISTING.md").read_text()
bad = 0
for m in re.finditer(r"<!-- field: (\w+) limit=(\d+) -->\n```\n(.*?)\n```", text, re.S):
    name, limit, body = m.group(1), int(m.group(2)), m.group(3)
    ok = len(body) <= limit
    bad += not ok
    print(f"{'ok ' if ok else 'BAD'} {name:12} {len(body):5}/{limit}")
sys.exit(1 if bad else 0)
PY
```
