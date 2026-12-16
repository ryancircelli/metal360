<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 Launcher UI Design ("Sunlit 2008 Aero + Adaptive Blades")

This document describes the target v1.0.0 launcher interface implemented in `apps/launcher/Sources/Metal360BladesUI/`.

## 1. Adaptive Layout

The dashboard presents four hubs — **Games**, **Saves**, **Connect**, and **System** — in two orientation-aware layouts sharing one view model (`BladesLauncherViewModel`) and one visual palette (`BladesTheme`):

1. **Portrait & Narrow Windows (`height > width || width < 600`) — Full-Width Panorama Hub:**
   - Uses 100% of screen width with no vertical side strips.
   - Oversized lowercase `Avenir Next` hub titles (`games`, `saves`, `connect`, `system`) sit on a single shared baseline; upcoming hubs wrap circularly and peek in from the right edge at smaller sizes and lower opacity.
   - Horizontal swiping (with velocity-aware flick detection and live finger follow) and hardware controller `LB`/`RB` loop circularly in both directions (`games ↔ saves ↔ connect ↔ system ↔ games`).
   - Hardware controller legends appear only when a controller is connected.

2. **Widescreen (`width >= height && width >= 600` — Landscape iPhone, iPad, macOS, TV) — Full-Screen Stepped Folder-Tab Blades:**
   - Edge-to-edge sculpted blades (`BladeRig` + `BladeRigChrome`) with no outer frame margin; inner well content respects safe areas.
   - Closed blades use matte pearl-silver molded strips (`#AEB5BC → #F2F4F6 → #D4D9DE → #AEB5BC`) with rounded protruding folder tabs stepped lower in a waterfall outward from the open blade, white edge catch-lights, deep recessed shadow grooves (`#3A4046 → #14181C`), and centered downward (`+90°`) lowercase labels.
   - The open blade renders as one continuous colored sheet flowing seamlessly from its luminous leading tab into the glossy curved header hood, side lips, and curved bottom shelf bezel framing the sunlit interior well.
   - Interior content uses two-column layouts (featured hero card on the left; Quick Resume + library shelf on the right).

## 2. Visual System (`BladesTheme.swift` & `AeroSheetChrome.swift`)

- **Atmosphere:** Each hub has a sunlit vertical sky (`Games` olive-to-chartreuse `#375718 → #659528 → #CFE799 → #C7D8AC`; `Saves` sky cobalt; `Connect` aqua; `System` cool silver-steel) with layered translucent Y2K bokeh orbs and thin concentric rings, meeting a curved glossy reflective silver studio floor (`#63666B → #B3BCC3 → #A7AEB8`) etched with concentric perspective ripple rings.
- **Cards & Surfaces:** Tight `6 pt` corners everywhere (`5 pt` on compact badges). Placeholder game cards use a sunlit lime-to-moss vertical gradient (`#EAFE9D → #AAE440 → #77AB23 → #304316 → #172309`) with a tilted (`-8°`) glossy white-to-lime clip-art glyph centered in the lit upper area and a soft downward floor reflection. Lists and settings panels sit on smoky translucent Aero glass (`#18222A @ 0.84–0.80`) with a top-half liquid sheen and `1 pt` hairline rim.
- **Buttons:** Glossy wet-cap gel buttons (`jewelFill`) with crisp white `Avenir Next` labels and subtle drop shadow (`.aeroText()`).
- **Subscreens & Sheets:** All modal sheets and pushed subscreens (Manage Game, Import, Achievements, Acknowledgements, Game Patches, Compression, URL Download, Wi-Fi Companion, Diagnostics, Cover Picker, Shader Precompile, Touch Layout Editor) share `AeroSheetChrome` (sunlit `AeroBackdrop`, glossy top header bar, `6 pt` smoked Aero glass cards, and `Avenir Next` typography).

## 3. 120 FPS ProMotion Rendering Architecture

To keep horizontal swiping locked at 120 Hz on ProMotion displays:
- Live drag translation is isolated from `BladesDashboardView`'s body state so game cards, reflections, and chrome never re-diff during a drag.
- `AeroBackdrop`'s far/near orb fields, curved silver floor, and ripple rings are rasterized once into `.drawingGroup()` GPU layers wider than the viewport and shifted via pure GPU `.offset(x:)`.
- `BladeRigChrome` is `Equatable` + `.drawingGroup()`-cached and uses adaptive shading bands (4 pt on straight runs, 1 pt at tab corners), redrawing only when the active hub or viewport size changes.
- Card bokeh and floor reflections are cached as single `.drawingGroup()` layers.

## 4. Storage Layout & Clean-Room Contract

- User-visible Files layout: `Documents/Metal360/{Games, Saves, SaveStates}/`. Internal app data (`Bookmarks/`, `Logs/`) lives in `Library/Application Support/Metal360/`.
- All UI labels, VoiceOver strings, `Info.plist` purpose strings, and App Store screenshot fixtures are strictly trademark-free.
