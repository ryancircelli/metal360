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
