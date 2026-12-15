<!-- SPDX-License-Identifier: 0BSD -->
# Game patches and cheats

The engine reads game patch files in the [Xenia Canary game-patches](https://github.com/xenia-canary/game-patches)
format, unchanged: `<TITLEID> - <name>.patch.toml` with `title_id`, `hash` (XXH3-64 of the game's code) and
`[[patch]]` entries of `be8/be16/be32/be64/f32/f64/string/u16string/array` writes. The engine ships no patches; they are
add-ons.

## Where they come from

1. `metal360 build GAME --patches DIR` (repeatable) copies the folder's patch files into the app
   (`Contents/Resources/patches`) and builds their code patches in.
   A package's own `patches/` folder (beside `metal360-package.toml`) is added the same way, with no flag.
   The repo's optional Black Ops II Zombies cheats pack lives in `patches/415608C3`: build with
   `--patches patches/415608C3` to include it.
2. `<user data>/patches/`: files the player drops in later (data patches only, see below).
3. The `runtime.patches_dir` setting (alias `patches_dir`): one more folder.

`runtime.apply_patches = false` turns the loader off.

## In the game

Guide > Game > **Patches / Cheats** lists every patch for the running game. Everything is off unless the file says
`is_enabled = true`; the player's choices are saved per title and code hash in `<user data>/patches/enabled/`.
A file for another version of the game (hash mismatch) is shown greyed out and never applied.

- **Data patches** (writes outside the game's code) toggle live. While on, a value the game changes back is written
  again every frame; off restores the game's own value.
- **Code patches** (writes into code) must be built in: the game runs recompiled code, so changing code bytes at run
  time does nothing. With `--patches`, codegen emits the original and the patched instruction behind a switch, and the
  Guide toggles it live. Dropped in later, a code patch is listed greyed out with "Needs rebuild".

## Licences

Files from the community game-patches repository carry no licence: never bundle them in metal360 or a package. Players
may put them in their own `<user data>/patches/`. Packs we write ourselves are 0BSD like the rest of the repo.

## Testing

`runq live exec NAME gamepatch [list] | on N | off N` toggles patches and `peek ADDR [N]` reads guest memory in a live
session. Engine unit tests: `unit_tests "[patches]"`.

---

# Launcher Declarative `.patch.toml` Manager (SHA-256 Verified)

In addition to the engine's in-game patch loader, the Metal360 launcher provides a clean-room, SHA-256-gated
per-game patch manager (`GamePatchStore` + `GamePatchesSheetView`) for toggling framerate, visual, quality-of-life,
and audio patches before launch.

## Clean-Room Policy

- Metal360 ships **zero** copyrighted code, retail binaries, or unverifiable hardcoded game addresses.
- Every launcher `.patch.toml` file must declare the exact 64-character `xex_sha256` digest of the target XEX binary.
- Community or user-authored `.patch.toml` files live exclusively in the player's local support directory and are
  never bundled inside the repository.

## File Format Specification

Place one or more `*.patch.toml` files under `<Support>/Patches/<TITLE_ID>/` (or import them directly from the
**Game Patches** sheet in the launcher).

```toml
title_name = "Example Title"
title_id = "454107D9"
xex_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

[[patch]]
name = "60 FPS Unlock"
author = "Community"
category = "framerate" # framerate | visuals | qol | audio
description = "Removes 30 FPS cap."
is_enabled = false

[[patch.be32]]
address = 0x82001234
value = 0x60000000
```

### Root Header Fields (All Required)

| Key | Type | Validation |
| --- | --- | --- |
| `title_name` | String | Non-empty display title. |
| `title_id` | String | Exactly 8 hexadecimal characters (normalized to uppercase, e.g. `"454107D9"`). |
| `xex_sha256` | String | Exactly 64 hexadecimal characters (normalized to lowercase). Required so patches are never applied to the wrong Title Update or region. |

### `[[patch]]` Fields

| Key | Type | Default | Notes |
| --- | --- | --- | --- |
| `name` | String | *Required* | Unique within the document; used as part of the toggle persistence key. |
| `author` | String | `"Community"` | Attribution shown in the launcher UI. |
| `category` | String | `"qol"` | One of `framerate`, `visuals`, `qol`, `audio`. |
| `description` | String | `""` | Short human-readable summary shown under the toggle. |
| `is_enabled` | Bool | `false` | Initial default before the player explicitly toggles the patch. |

Every `[[patch]]` must declare at least one write sub-table.

### Supported Write Sub-Tables

| Table | `value` Format | Width | Example |
| --- | --- | --- | --- |
| `[[patch.be8]]` | Unsigned 8-bit integer (`0..0xFF`) | 1 byte | `value = 0x01` |
| `[[patch.be16]]` | Unsigned 16-bit integer (`0..0xFFFF`) | 2 bytes | `value = 0x1234` |
| `[[patch.be32]]` | Unsigned 32-bit integer (`0..0xFFFFFFFF`) | 4 bytes | `value = 0x60000000` |
| `[[patch.be64]]` | Unsigned 64-bit integer | 8 bytes | `value = 0x0123456789ABCDEF` |
| `[[patch.f32]]` | Finite IEEE-754 single-precision float | 4 bytes | `value = 60.0` |
| `[[patch.f64]]` | Finite IEEE-754 double-precision float | 8 bytes | `value = 0.016666666666666666` |
| `[[patch.bytes]]` | Even-length hex string (spaces/underscores allowed) | `len / 2` bytes | `value = "48 00 00 10"` |

### Guest Address Bounds Validation

Each write table requires `address` (unsigned 32-bit integer) and `value`. To prevent accidental writes into kernel,
heap, or MMIO memory, the entire write span `[address, address + byteWidth - 1]` must lie completely inside one of:

- **Main XEX image range:** `0x82000000` .. `0x8FFFFFFF`
- **Loadable module / DLL range:** `0x90000000` .. `0x9FFFFFFF`

Malformed files, unknown keys, out-of-range values, invalid Title IDs or SHA-256 digests, and out-of-bounds addresses
are rejected with line-numbered parse errors and surfaced cleanly in the **Game Patches** sheet without affecting
valid patch files.

## SHA-256 Safety Gate & Launch Export

1. **Storage:** Imported and user-dropped files are stored at `<Support>/Patches/<TITLE_ID>/*.patch.toml`:
   - **iOS:** `Documents/Metal360/Support/Patches/<TITLE_ID>/` (accessible in the Files app)
   - **macOS:** `~/Library/Application Support/Metal360/Patches/<TITLE_ID>/`
2. **Toggle Persistence:** Per-patch toggles are stored in `UserDefaults` keyed by `(titleKey, xexSha256, patchName)`.
3. **Safety Gate:** When launching a title with a verified `xexSha256`, `GamePatchStore` **only** exports enabled
   patches whose `xex_sha256` matches the title. Patches targeting a different Title Update or region display an amber
   **TU / Hash Mismatch** badge in the UI with their toggle disabled and are never emitted.
4. **Merged Active File:** When one or more SHA-256-matched patches are enabled,
   `GamePatchStore.shared.launchEnvironmentOverrides(for:xexSha256:cacheDir:)` writes a canonical merged file to
   `<CacheDir>/<TITLE_ID>.active-patches.toml` and returns:
   ```text
   REX_PATCHES_FILE=<CacheDir>/<TITLE_ID>.active-patches.toml
   ```
   When zero matching patches are enabled (or `xexSha256` is unavailable), any stale `.active-patches.toml` is removed
   and an empty environment dictionary is returned.
5. **Disable All Safety Reset:** Use **Disable All** in the **Game Patches** sheet to immediately turn off every patch
   for a title (including patches whose file default is `is_enabled = true`) so the game launches completely stock.
