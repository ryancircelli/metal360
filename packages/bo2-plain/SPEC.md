# Black Ops II plain package: owner features as behaviour

Clean-room spec (2026-12-06). Written from the owner's rulings, the behaviour list of the port app
(feature names and what the player sees), the running port app seen as a black box, and the game's own
behaviour. No port source was read. Goal: Black Ops II with none of the port's code, every owner feature
either in the metal360 core (any game can use it) or in this plain manifest.

Kinds: **core** = already in the engine, nothing BO2-specific needed. **manifest** = a manifest entry or
patch-file entry over existing core. **core work** = new core code any game can use. **guest RE** = needs
our own reverse engineering of Black Ops II (addresses, functions), then lands as manifest data.

| # | Feature (what the player sees) | Kind | Status in this package |
|---|---|---|---|
| 1 | **4-player local start**: Zombies > Local, pads 2-4 press A to join, a 4-view split-screen match starts. | core + manifest | Done: `kernel.local_profile_count = 4` signs four profiles in. Proven 12-06 (Town, 4 views). |
| 2a | **Guide "Black Ops II" page** (Guide > Game) holding the Extras rows, every change saved and kept after a restart. | core + manifest | Done: `[[guide.pages]]` in this manifest; the Guide saves each change (core fix 12-06: every change to a row saves, not only the first). |
| 2b | FPS Counter row: frame rate in a corner of the screen. | core work (`ui.show_fps`, any game) + manifest | Done (engine `ui.show_fps`, row on the page). |
| 2c | FPS Cap row: None / 30 / 60. | core (`gpu.frame_limit`) + manifest | Done (row). |
| 2d | Vertical Sync row. | core (`gpu.vsync`) + manifest | Done (row). |
| 2e | Window Mode row (full screen or window). | core (`ui.fullscreen`) + manifest | Done (row; also on Guide > Display). |
| 2f | Graphics Preset row (Lowest..High, Custom): one choice sets many picture options. | guest RE (which of the game's own picture settings to bundle) + core (a preset row that sets several settings) | Remaining. |
| 2g | Loading Video row (play or skip the loading-screen movie). | guest RE (the game's own setting) -> guest variable | Row added: guest variable `loading_video` writes the game's own ui_zm_useloadingmovie value (pointer 0x83BD063C + 0x18). The write is proven (12-06), but no movie showed on the Town loading screen, so the visible effect is unproven. |
| 2h | Split-Screen Quality, Split-Screen Model Scale, Texture Streaming Rate rows. | port's own renderer features; no stock equivalent. Owner ruled out lowering split-screen detail (12-05). | Not carried over: no stock behaviour to expose. Model scale would be guest RE. |
| 3 | **FOV**: a wider field of view, per player in split screen. | core work (guest variables, any game) + guest RE (the game's FOV value) | Done: guest variable `fov` (the game's cg_fov value, pointer 0x82BC2774 + 0x18, Zombies module only) + Guide row "Field of View". Proven 12-06 (65 vs 110 in Town). One value for all local players: per-player FOV would need more guest RE. |
| 4 | **Cheats pack** (god mode, points, ...) on Guide > Patches / Cheats. | core (patch-file loader + page) + guest RE per cheat | Done: all 8 cheats in `patches/415608C3 - Black Ops II Zombies Cheats.patch.toml` (our own RE, module hash 5699D5C3866AD7DF), switchable live on Guide > Patches. Code: Unlimited Ammo, No Zombie Spawns, High Jump (built in). Data (held): Lots of Points, Faster Movement, Low Gravity, Wide Field of View, God Mode. Proven 12-06: points 500000 for 4 players, gravity 800->300, FOV 65->90, God Mode (4 players standing 90 s vs one down at ~36 s without). Ammo/jump/no-spawn switch on without trouble but their effect is only weakly shown. |
| 5 | **Mods (GSC) loading** with a Guide "Mods" page: drop a script mod in a folder, switch it on in the Guide, it runs in the next match. | core (generic Guide list page, mod folder) + guest RE (loading compiled GSC into the game's script VM) | Done: `<support>/mods/<Mod>/` files replace the game's compiled scripts by name (e.g. `maps/mp/zombies/_zm.gsc`); Guide > Mods picks one mod (core `runtime.mod`); Restart Zombies goes back to the Zombies menu so the next match loads it (an in-match map restart can't swap scripts: the game links each once per run). Proven 12-06: a mod changing the starting points gives 7777 in a 4-player match. |
| 6 | **Nuketown Zombies offline + DLC maps listed**: installed DLC maps show on the map list and Nuketown starts without Xbox Live. | core (DLC bundled by `metal360 build --dlc` or read from the support folder) | DLC in the support folder mounts and the Zombies globe lists the DLC locations; Die Rise and Turned open offline with no change (12-06). Nuketown itself not reached by menu driving yet; no licence change made (none shown to be needed). |
| 7 | **Bots** (computer players in a match). | guest RE (needs the script loader of #5 plus the game's own bot calls) | Remaining. |
| 8 | **Saved settings / profile**: Guide picks and in-game options survive a restart. | core | Guide settings saved by the core; game profile saved under the profile name by the core. |
| 9 | **Split screen by copies** (8 players: two copies side by side, each with its own pads). | core work (window tiling, full screen off per copy, pad split, copy count 8) | In the core multi-instance stream, not here. |
| 10 | **Save states** from the Guide. | core (Guide > Game > Save States) | Already core. |
