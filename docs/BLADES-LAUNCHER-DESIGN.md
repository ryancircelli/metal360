<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 Launcher UI Design ("Sunlit 2008 Aero + Adaptive Blades")

This document describes the target v1.0.0 launcher interface implemented in `apps/launcher/Sources/Metal360BladesUI/`.

## 1. Adaptive Layout

The dashboard presents four hubs — **Games**, **Saves**, **Connect**, and **System** — in two orientation-aware layouts sharing one view model (`BladesLauncherViewModel`) and one visual palette (`BladesTheme`):

1. **Portrait & Narrow Windows (`height > width || width < 600`) — Full-Width Panorama Hub:**
   - Uses 100% of screen width with no vertical side strips.
   - Oversized lowercase `Avenir Next` hub titles (`games`, `saves`, `connect`, `system`) sit on a single shared baseline; the titles run in one fixed line, so the next hubs peek in from the right edge at smaller sizes and lower opacity, passed hubs slide off the left, and nothing follows `system`.
   - On iOS the hubs sit side by side in a native paging `UIScrollView` (`AeroHorizontalPager`): 1:1 finger tracking, system flick momentum, catch mid-flight, and a rubber-band bounce at both ends. The titles, sky colours and parallax follow its live position every frame. Swipes and controller `LB`/`RB` both stop at the ends (`games → saves → connect → system`); nothing loops.
   - Hardware controller legends appear only when a controller is connected.

2. **Widescreen (`width >= height && width >= 600` — Landscape iPhone, iPad, macOS, TV) — Full-Screen Stepped Folder-Tab Blades:**
   - Edge-to-edge sculpted blades (`BladeRig` + `BladeRigChrome`) with no outer frame margin; inner well content respects safe areas.
   - Closed blades use matte pearl-silver molded strips (`#AEB5BC → #F2F4F6 → #D4D9DE → #AEB5BC`) with rounded protruding folder tabs stepped lower in a waterfall outward from the open blade, white edge catch-lights, deep recessed shadow grooves (`#3A4046 → #14181C`), and centered downward (`+90°`) lowercase labels.
   - The open blade renders as one continuous colored sheet flowing seamlessly from its luminous leading tab into the glossy curved header hood, side lips, and curved bottom shelf bezel framing the sunlit interior well.
   - Interior content uses two-column layouts (featured hero card on the left; Quick Resume + library shelf on the right).

## 2. Visual System (`BladesTheme.swift` & `AeroSheetChrome.swift`)

- **Atmosphere:** Each hub has a sunlit vertical sky (`Games` olive-to-chartreuse `#375718 → #659528 → #CFE799 → #C7D8AC`; `Saves` sky cobalt; `Connect` aqua; `System` cool silver-steel) with layered translucent Y2K bokeh orbs and thin concentric rings, meeting a curved glossy reflective silver studio floor (`#63666B → #B3BCC3 → #A7AEB8`) etched with concentric perspective ripple rings.
- **Cards & Surfaces:** Tight `6 pt` corners everywhere (`5 pt` on compact badges). Placeholder game cards use a sunlit lime-to-moss vertical gradient (`#EAFE9D → #AAE440 → #77AB23 → #304316 → #172309`) with a tilted (`-8°`) glossy white-to-lime clip-art glyph centered in the lit upper area and a soft downward floor reflection. Lists and settings panels sit on bright frosted pearl glass (`aeroGlass`, `BladesTheme.frostedPearl`: white `@ 0.84` → `#EAF1F7 @ 0.76` → `#D5E1EC @ 0.82`, so the sky shows faintly through), with a wet white highlight over the top 42%, a double bevel (`1 pt` white inner rim fading `0.92 → 0.45` inside a `0.8 pt` `#2B4359 @ 0.28` steel edge) and a soft `#102438 @ 0.18` shadow (radius 10, y 5). Rows are split by `GlassDivider`, an etched groove (`#1A2E42 @ 0.12` over a white `@ 0.75` highlight).
- **Text & Ink:** Text directly on the sky (hub titles, section headers, sheet header bars) and on the lime cards' dark footer band is white with `.aeroText()`'s drop shadow. `aeroGlass` gives its contents the light appearance, so inside glass `textPrimary` / `textSecondary` resolve to dark slate ink (`panelTextPrimary #13202C`, `panelTextSecondary #3D5164`), `.aeroText()` becomes a white emboss, and system `Picker` / `Toggle` / `TextField` controls render in their light style. Accent-coloured text inside glass uses `accentInk` (deep shades such as `#2F730B`, at least 4.5:1). Sheets set the dark appearance again, so a sheet opened from inside a card starts with white text on the sky.
- **Buttons:** Primary actions (Play, Resume) are glossy wet-cap gel buttons (`jewelFill`, e.g. `#9AE62E → #4FA816 → #2F730B`) with crisp white `Avenir Next` labels and a drop shadow (`.aeroText()`); white type on a gel keeps the dark appearance via `.onGel()`, even inside glass. Secondary actions (Manage, Dismiss, Sync Now, Choose Folder…) are pearl-chrome buttons (`pearlChrome`: `#FFFFFF` → `#EFF4F8` at 0.45, split to `#D5E0EA` at 0.50 → `#E4ECF3`) with a `1 pt` `#5B7186 @ 0.45` border, a white inner top bevel, a soft shadow and bold `#13202C` labels.
- **Subscreens & Sheets:** All modal sheets and pushed subscreens (Manage Game, Import, Achievements, Acknowledgements, Game Patches, Compression, URL Download, Wi-Fi Companion, Diagnostics, Cover Picker, Shader Precompile, Touch Layout Editor) share `AeroSheetChrome` (sunlit `AeroBackdrop`, glossy top header bar, `6 pt` frosted pearl glass cards, and `Avenir Next` typography).

## 3. 120 FPS ProMotion Rendering Architecture

To keep horizontal swiping locked at 120 Hz on ProMotion displays:
- Live drag translation is isolated from `BladesDashboardView`'s body state so game cards, reflections, and chrome never re-diff during a drag.
- `AeroBackdrop`'s far/near orb fields, curved silver floor, and ripple rings are rasterized once into `.drawingGroup()` GPU layers wider than the viewport and shifted via pure GPU `.offset(x:)`.
- `BladeRigChrome` is `Equatable` + `.drawingGroup()`-cached and uses adaptive shading bands (4 pt on straight runs, 1 pt at tab corners), redrawing only when the active hub or viewport size changes.
- Card bokeh and floor reflections are cached as single `.drawingGroup()` layers.
- The swipe's `@GestureState` is the only writer of the live drag offset while a finger is down; gesture state always returns to zero when a drag ends or is cancelled, and the offset is also reset when a drag ends and whenever the open hub changes, so the hub can never be left off-centre.

## 4. Storage Layout & Clean-Room Contract

- User-visible Files layout: `Documents/Metal360/{Games, Saves, SaveStates}/`. Internal app data (`Bookmarks/`, `Logs/`) lives in `Library/Application Support/Metal360/`.
- All UI labels, VoiceOver strings, `Info.plist` purpose strings, and App Store screenshot fixtures are strictly trademark-free.
