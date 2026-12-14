# Multiple disc inputs

Supply the boot disc first and every additional image or extracted folder with
`--disc` (repeat as needed):

```sh
metal360 build disc1.iso --disc disc2.iso --disc disc3-folder --out Game.app
```

The owner supplies all media at build time. Runtime disc changes need no manual
file moves. `--dry-run` classifies the extra inputs and lists installer packages
without extracting them or building the engine.

Additional game discs must have the same title ID and consistent XEX disc
number/count metadata. Duplicate disc numbers, including the boot disc's, are
refused. The boot disc is staged as `data/game`; others use their header numbers,
for example `data/disc2`. Both external data and bundled clone layouts retain
these folders. Build records include disc identities, per-file fingerprints,
and overlapping paths whose contents differ. Each disc keeps its own version
of every file. Replacing an additional disc's assets invalidates the layout
cache even when its executable is unchanged.

The SDK provides `XamSwapDisc` and media remount support for secondary disc mounts (`data/disc2/`, `data/disc3/`, or `disc2`/`disc3` mounts inside `.m360` archives packed with repeatable `--god` or `--disc2-dir`/`--disc3-dir`; see [M360-FORMAT.md](M360-FORMAT.md)).

Currently game-disc executables must be byte-identical except for their XEX
execution-info disc-number byte. Different code or other executable metadata
is refused before a build: the engine's media-remount API does not yet hand off
to a separately recompiled executable. Such titles need distinct generated
binaries and a runtime handoff keyed by disc number before they can be supported.
This guard prevents an app from mounting a new disc while running incompatible
compiled code.

## Add-on installer discs

Content discs are handled at build time. Their installer executable is never
run or used as the boot executable. Matching marketplace STFS packages under
`content/` are selected through the existing DLC path; `title_update.bin` and
`$TitleUpdate` packages use title-update selection. The highest update wins
and duplicate/foreign packages follow the same rules as `--dlc` and
`--title-update`, including `--strict`. Only selected packages are extracted
from an image, rather than staging the installer disc as game media.

For example:

```sh
metal360 build Fallout3-DVD1.iso --disc Fallout3-GOTY-DVD2.iso --generic --out Fallout3.app
```

The locally inspected GOTY DVD2 contains five add-ons and Title Update #3.
They become `data/content` and `data/update`, with executable patches beside
the boot executable. This input support does not establish Fallout 3 gameplay
compatibility; that still needs a successful build and game gates.

No game files, executable contents or installer configuration are part of this
repository. The implementation uses metal360's existing XEX/XDVDFS/STFS readers;
no fork extraction or installer source was copied.
