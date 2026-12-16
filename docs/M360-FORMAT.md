<!-- SPDX-License-Identifier: 0BSD -->

# `.m360` Single-File Game Container Format (v2)

The `.m360` format is a clean-room, 4096-byte-aligned, seekable binary archive with optional per-entry seekable block compression (LZ4, LZFSE or zlib) and optional per-entry CRC32 checksums, designed for game titles packaged for **Metal360** (macOS and iOS). Every writer emits **version 2**, whether or not any entry is compressed. Version 1 archives (uncompressed, no checksums) are still read but are never written.

## Design Goals

1. **Single-file transport**: Keeps multi-gigabyte titles with Title Updates, DLC packages, and multi-disc assets (thousands of files) in one file so iCloud Drive, Files app, AirDrop, and USB transfers never stall on per-file metadata synchronization.
2. **Zero extraction & zero `mmap` virtual-address pressure**: Every file slice lives at a known byte offset and is read directly via stateless positional I/O (`pread()`). Open files consume zero `mmap` address space on iOS.
3. **Single-pass streaming writer**: Payload data is written sequentially in 4 MB chunks with no temporary staging files; the Table of Contents (TOC) is appended at the end, and the 64-byte header at offset `0` is finalized last.
4. **Instant truncation & corruption detection**: The fixed header stores `total_size` and `toc_crc32`, allowing C++, Python, and Swift readers to detect truncated iCloud downloads or corrupt archives in under 2 ms without scanning payload bytes.
5. **Virtual file system compatibility**: Preserves distinct logical mounts (`game`, `update`, `content`, `disc2`, `disc3`, `meta`) with case-insensitive path resolution.

---

## Binary Layout

All multi-byte integer fields are **little-endian**.

```text
+---------------------------------------------------------------+ offset 0
|  64-byte Fixed Header                                         |
+---------------------------------------------------------------+ offset 64
|  Zero padding to payload_align (4096 bytes)                   |
+---------------------------------------------------------------+ offset 4096
|  File 0 payload bytes  (padded to payload_align)              |
|  File 1 payload bytes  (padded to payload_align)              |
|  ...                                                          |
|  File N-1 payload bytes (padded to payload_align)             |
+---------------------------------------------------------------+ offset toc_offset
|  UTF-8 JSON Table of Contents (toc_size bytes)                |
+---------------------------------------------------------------+ offset total_size
```

### Fixed Header (64 bytes at offset `0`)

| Offset | Size | Type       | Field           | Description |
|-------:|-----:|------------|-----------------|-------------|
| `0`    | 4    | `char[4]`  | `magic`         | ASCII `"M360"` (`0x4D 0x33 0x36 0x30`) |
| `4`    | 2    | `uint16`   | `version`       | Format version: `2` (written by every writer). `1` is legacy and read-only. Must equal TOC `version` |
| `6`    | 2    | `uint16`   | `flags`         | Reserved bitflags: `0` (`0x00 0x00`) |
| `8`    | 8    | `uint64`   | `toc_offset`    | Byte offset to UTF-8 JSON TOC |
| `16`   | 8    | `uint64`   | `toc_size`      | Byte length of UTF-8 JSON TOC |
| `24`   | 4    | `uint32`   | `toc_crc32`     | IEEE 802.3 CRC32 (poly `0xEDB88320`) of the `toc_size` TOC bytes |
| `28`   | 4    | `uint32`   | `payload_align` | Alignment in bytes for payload entries (writers use `4096`) |
| `32`   | 8    | `uint64`   | `total_size`    | Expected total archive size in bytes (`toc_offset + toc_size`) |
| `40`   | 24   | `uint8[24]`| `reserved`      | Zero-filled (`0x00`) |

The first 8 bytes of a valid v2 `.m360` file are always:
`4D 33 36 30 02 00 00 00`.

### Payload Area

- Non-empty files begin at offsets that are multiples of `payload_align` (`4096` bytes) in the range `[64, toc_offset)`.
- Padding bytes between entries are `0x00`.
- Zero-byte files have `"size": 0` and `"offset": 0` (or any valid offset `<= toc_offset`).
- Entries without a `compression` key are uncompressed raw bytes and may be read concurrently via `pread(fd, buf, len, entry.offset + rel_offset)`. Compressed entries use the block layout below.

### UTF-8 JSON Table of Contents

Located at `[toc_offset, toc_offset + toc_size)`. Encoded as compact or pretty UTF-8 JSON with no BOM.

```json
{
  "version": 2,
  "game_id": "cube-demo",
  "title_id": "4D333630",
  "display_name": "Cube Demo",
  "disc_count": 1,
  "mounts": ["game", "update", "content"],
  "dlc_count": 1,
  "entries": [
    {
      "mount": "game",
      "path": "default.xex",
      "offset": 4096,
      "size": 123456,
      "crc32": 2882343476
    },
    {
      "mount": "update",
      "path": "default.xexp",
      "offset": 131072,
      "size": 21728,
      "crc32": 305419896
    },
    {
      "mount": "content",
      "path": "0000000000000000/4D333630/00000002/0123456789ABCDEF0123456789ABCDEF01234567/level1.pak",
      "offset": 155648,
      "size": 1048576,
      "compression": "lz4",
      "stored_size": 524800,
      "block_size": 65536,
      "crc32": 1432778632
    }
  ]
}
```

#### Top-Level TOC Fields

| Key            | Type       | Required | Description |
|----------------|------------|----------|-------------|
| `version`      | integer    | Yes      | `2` (or legacy `1` when reading); must equal the header `version` |
| `game_id`      | string     | Yes      | Short launcher/package identifier (e.g. `"cube-demo"`) |
| `title_id`     | string     | Yes      | 8-character uppercase hex title ID (e.g. `"4D333630"`), or `""` if unknown |
| `display_name` | string     | Yes      | Human-readable title name |
| `disc_count`   | integer    | Yes      | Number of game discs (`>= 1`) |
| `mounts`       | string[]   | Yes      | Ordered list of non-empty mount names present in `entries` |
| `dlc_count`    | integer    | Yes      | Number of DLC package folders under `content` (`0` if none) |
| `update_label` | string     | No       | Optional human-readable title update label (e.g. `"TU2"`) |
| `has_shader_seed` | boolean | No       | `true` when one or more shader seed files are embedded under `meta/shader_seed/` |
| `shader_seed_files` | string[] | No    | Sorted list of embedded `meta` mount paths under `shader_seed/` (e.g. `["shader_seed/4D333630.metal.xpso", "shader_seed/4D333630.xsh"]`) |
| `has_shader_prebuild` | boolean | No   | `true` when one or more iOS shader prebuild files are embedded under `meta/shader_prebuild/` |
| `shader_prebuild_files` | string[] | No | Sorted list of embedded `meta` mount paths under `shader_prebuild/` (e.g. `["shader_prebuild/4D333630.applegpu_g17p.binarchive", "shader_prebuild/4D333630.ios-prebuild.json", "shader_prebuild/4D333630.ios.metallib"]`) |
| `entries`      | object[]   | Yes      | Flat list of all archived files |

#### Entry Object Fields

| Key      | Type    | Required | Description |
|----------|---------|----------|-------------|
| `mount`  | string  | Yes      | Logical mount name (`"game"`, `"update"`, `"content"`, `"disc2"`, `"disc3"`, `"meta"`) |
| `path`   | string  | Yes      | Normalized forward-slash relative path without leading `/` or `..` segments |
| `offset` | integer | Yes      | Byte offset from start of `.m360` file (`0 <= offset <= toc_offset`) |
| `size`   | integer | Yes      | File length in bytes (`offset + size <= toc_offset`) |
| `disc`   | integer | No       | Optional 1-based disc number (`1`, `2`, `3`, ...) for multi-disc titles |
| `compression` | string | No       | `"none"` (default), `"lz4"`, `"lzfse"`, or `"zlib"`; any other value is a forward-compatibility error (see below) |
| `stored_size` | integer | Compressed only | On-disk bytes at `offset`; bounds are `offset + stored_size <= toc_offset`. If present on a `"none"` entry it must equal `size` |
| `block_size` | integer | No        | Logical bytes per block: power of two in `[4096, 16777216]`, default `65536`; ignored for `"none"` |
| `crc32`  | integer | No       | IEEE 802.3 CRC32 (poly `0xEDB88320`, the same convention as `toc_crc32`) of the entry's **logical** (uncompressed) bytes, as an unsigned 32-bit integer in `[0, 4294967295]`. `0` for empty entries. Archives from older writers omit it |

For compressed entries `size` stays the **logical (decoded)** length, and `crc32` covers the decoded bytes, so it is identical whichever codec stores the entry.

---

## Seekable Block Compression

Individual entries may be block-compressed. Writers always emit version `2`; a v2 archive with no compressed entries is simply an uncompressed archive. A legacy v1 archive containing a compressed entry is invalid.

### On-disk layout of a compressed entry (`stored_size` bytes at `offset`)

```
u32 LE  block_count            == ceil(size / block_size)   (0 for an empty entry)
u32 LE  word[block_count]
bytes   block[0] || block[1] || ... || block[block_count-1]   (packed, no padding)
```

- Block `i` has logical length `min(block_size, size - i*block_size)`; only the last block may be short.
- `word & 0x80000000` set: the block is stored **raw**, and the low 31 bits equal its logical length.
- Otherwise `word` is the compressed length and `0 < word < logical length`. A block that does not strictly shrink is stored raw.
- `4 + 4*block_count + sum(word & 0x7FFFFFFF)` must equal `stored_size`.
- Every block decodes on its own (no dictionary or window carries across blocks), so any 64 KiB window can be read without touching the rest of the file.

### Codecs

- `"zlib"`: raw RFC 1951 DEFLATE (no zlib header, no Adler-32). Apple `COMPRESSION_ZLIB` decodes it.
- `"lz4"`: a bare LZ4 block (no frame, size prefix or checksum). Apple `COMPRESSION_LZ4_RAW` decodes it. The default and recommended codec: it decodes fastest, so streaming game data costs almost no CPU.
- `"lzfse"`: a bare LZFSE block (Apple's `COMPRESSION_LZFSE`, built into the `Compression` framework). Smaller than LZ4 and faster to decode than zlib. Apple platforms only, so a non-Apple reader or writer reports that the codec needs Apple's libcompression.

### Writer policy (`pack-m360 --compress none|lz4|lzfse|zlib`)

`meta/*` entries (cover, shader seeds, shader prebuilds) and files under 4096 bytes are always written as `"none"` so they stay directly readable. `--block-size` and `--jobs` tune block size and compression threads. On macOS, `lz4` and `lzfse` use the system `libcompression` through `ctypes` (no pip packages); elsewhere `lz4` needs the `lz4` Python package and `lzfse` is unavailable with a clear message. `zlib` uses the Python standard library at level 9.

`pack-m360`, `compress-m360` and `merge-m360` record a `crc32` for every entry they write (meta files included) and keep the `crc32` of entries they copy. `inspect-m360` reports the format version, per-codec totals, stored versus logical size, and how many entries carry a `crc32`. `verify-m360` additionally checks every block table, the `stored_size` sums, decodes every compressed block, and compares each present `crc32` with the entry's logical bytes. `merge-m360` copies compressed entries verbatim (by `stored_size`).

### Re-packing existing archives (`compress-m360`)

`metal360 compress-m360 <in.m360> (-o <out.m360> | --in-place) [--compress lz4|lzfse|zlib|none] [--block-size N] [--jobs N]` streams an archive entry by entry (flat RAM) and rewrites it with the chosen codec. The TOC (`title_id`, `display_name`, `mounts`, `payload_align`, update label, shader lists) and every `meta/*` entry (cover art, shader seeds and prebuilds) are carried over verbatim and uncompressed; DLC and title-update entries are re-encoded like any other payload. `--compress none` writes a v2 archive with every entry stored plain; changing codec decodes blocks on the fly, and entries already using the target codec and block size (and carrying a `crc32`) are copied verbatim. Entries that lack a `crc32` get one computed from their decoded bytes. A source entry whose recorded `crc32` does not match is rejected rather than copied forward. Output goes to `<out>.tmp`, is fully verified (`verify-m360` rules), then atomically `os.replace()`d, so `--in-place` never damages the original on error or Ctrl-C. It prints before/after size, percent saved, time, and throughput.

---

## Forward Compatibility

A reader that meets something it does not understand **MUST** say the archive needs a newer Metal360, not that it is corrupt:

- header `version` greater than `2`, or
- an entry `compression` value outside `none`, `lz4`, `lzfse`, `zlib`.

The message is exactly `This .m360 archive (version X / codec 'Y') requires a newer version of Metal360`, where `X` is the archive version and `Y` is the unknown codec (`unknown` when only the version is unrecognised). Readers ignore TOC keys they do not know, which is how optional fields such as `crc32` were added without a version bump. A reader that predates `crc32` simply skips it.

---

## Standard Mounts & Runtime Mapping

| Mount name | Runtime VFS Mount / Usage |
|------------|---------------------------|
| `game`     | Primary game volume, linked as `game:` and `d:` (read-only) |
| `update`   | Title update volume, linked as `update:` when non-empty and not overridden by an explicit host `--update_data_root` |
| `content`  | Downloadable content volume, linked as `content:` and enumerated by the runtime's content manager for zero-copy DLC loading |
| `disc2`, `disc3`, ... | Secondary game disc slices for multi-disc remounting |
| `meta`     | Launcher & engine metadata files (never exposed to guest game mounts): `cover.png` / `cover.jpg` box art and `shader_seed/<TITLE_ID>.xsh` + `shader_seed/<TITLE_ID>.metal.xpso` pre-discovered Metal shader seeds, plus optional `shader_prebuild/` iOS shader prebuilds |

### Embedded `meta` Mount Conventions

- **`cover.png` / `cover.jpg`**: Box art image (`.jpeg` normalized to `cover.jpg`, default `cover.png`) displayed by the Metal360 launcher without external sidecar files.
- **`shader_seed/<TITLE_ID>.xsh` and `shader_seed/<TITLE_ID>.metal.xpso`**: Pre-collected shader microcode and Metal pipeline state descriptors. When `rexglue-sdk` mounts an `.m360` archive (and any lexicographically layered sibling sidecars `<stem>-*.m360` / `<stem>.*.m360`), `MetalPipelineCache` automatically loads `meta/shader_seed/<TITLE_ID>.{xsh,metal.xpso}` unless overridden by an explicit `metal_shader_seed` directory.
- **`shader_prebuild/<TITLE_ID>.ios.metallib`, `shader_prebuild/<TITLE_ID>.<GPU>.binarchive`, `shader_prebuild/<TITLE_ID>.ios-prebuild.json`**: Shaders compiled offline on a Mac for iOS. The `.ios.metallib` holds the title's translated shaders (each function named after a hash of its MSL source, so a translator change is a miss rather than a stale shader); the `.binarchive` holds GPU binaries of the seed's pipelines for one GPU family (e.g. `applegpu_g17p`); the JSON manifest records counts, sizes and SHA-256 digests. On iOS the engine reads them from the mounted `.m360`'s `meta/shader_prebuild/`, loads the library, and installs the archive only when the device accepts it. Only these three file kinds are packed; pipeline scripts (`*.mtlp-json`) used to build the archive are skipped.
- Cover art, shader seeds, and shader prebuilds can be packed initially via `pack-m360 --cover ... --shader-seed-dir ... --shader-prebuild-dir ...` or tail-appended in milliseconds into an existing multi-GB `.m360` via `merge-m360 <base.m360> --cover ... --shader-seed-dir ... --shader-prebuild-dir ...` without rewriting base game payloads.

### Path Normalization & Lookup Rules

- Writers **MUST** normalize all `path` fields to POSIX forward slashes (`/`), strip any leading `/`, and reject `.` or `..` components or empty segments.
- Readers **MUST** reject any entry whose `path` is empty, starts with `/`, contains `\` or NUL, or contains a `.` or `..` path component.
- Runtime lookups in `rexglue-sdk` are **case-insensitive** per path component.

---

## Validation Rules

A compliant reader **MUST** verify all of the following before exposing any mount:

1. Host file size `>= 64`.
2. `magic == "M360"`, `flags == 0`, and `version` is `2` (or legacy `1`); a greater `version` is the forward-compatibility error above.
3. `actual_file_size >= total_size` (immediately rejects truncated or incomplete iCloud downloads while tolerating unreferenced trailing bytes left behind if a crash occurred mid tail-append merge before the header swap).
4. `toc_offset >= 64`, `toc_size > 0`, `toc_size <= 67108864` (64 MiB safety cap), and `toc_offset + toc_size == total_size` (checked without integer overflow).
5. `payload_align` is a non-zero power of two.
6. `crc32(toc_bytes) == toc_crc32`.
7. TOC JSON parses cleanly, `toc.version` equals the header version, and every entry satisfies `offset <= toc_offset` and `(stored_size if compressed else size) <= toc_offset - offset`. Compressed entries are rejected in v1 archives, their block tables must satisfy the rules above, an unknown `compression` is the forward-compatibility error above, and a present `crc32` is an integer in `[0, 4294967295]`.
8. Full verification (`verify-m360`) additionally decodes every compressed block and compares each present `crc32` with the entry's logical bytes.

---

## Crash-Safe Tail-Append In-Place Merge (`merge-m360`)

Because the JSON TOC sits at the tail of the archive, merging a small add-on `.m360` (Title Update or DLC) into an existing 7–15 GB base `.m360` requires **zero recopy** of the base payload:

1. Validate both base and add-on headers and TOCs.
2. Seek to `align_up(max(eof, base.total_size), base.payload_align)` — leaving base's existing payload AND its old TOC intact.
3. Stream-append only the add-on's payload slices (4096-byte aligned, 4 MiB chunks) and write the merged JSON TOC (add-on entries override matching case-insensitive `(mount, path)` keys; `mounts`, `dlc_count`, and `disc_count` are recomputed).
4. `fsync()` the appended data and new TOC, then atomically overwrite the 64-byte header at offset `0` (`new_toc_offset`, `new_toc_size`, `new_toc_crc32`, `new_total_size`) and `fsync()`.

If power is lost or the process is killed before step 4, the old header at offset `0` still points to the untouched old TOC and the base archive remains 100% readable.

---

## Sidecar `.m360` Layer Auto-Mounting

For non-destructive overlays (especially on iCloud Drive, where mutating a 15 GB base file would trigger a full re-upload), `rexglue-sdk` automatically discovers sibling archives in the same directory as `<stem>.m360`:

- Matches regular files named `<stem>-*.m360` or `<stem>.*.m360` (case-insensitive, excluding hidden `.*` files and the base file itself), sorted lexicographically (e.g. `cube-demo-tu2.m360`, `cube-demo-dlc1.m360`).
- Layers `game`, `update`, and `content` entries in order from base through the last sidecar: later layers override earlier entries for the same case-insensitive path, while non-conflicting files and mounts union seamlessly.

---

## CLI Packing Examples (`metal360 pack-m360`)

A disc's top-level `$SystemUpdate/` folder (console dashboard update files, about 100 MB per disc, never used by a game) is left out by default, and the packer prints how many files and bytes it skipped. Pass `--include-system-update` to keep it.

`metal360 pack-m360` streams directly from ISO, GOD (SVOD), STFS Title Update / DLC packages, or extracted folders into a single `.m360` archive with zero temporary extraction. Every archive is written as v2 and records a `crc32` per entry:

```sh
# From an extracted folder (game/, optional update/, content/, disc2/, disc3/)
metal360 pack-m360 --data-dir ./cube-data -o cube-demo.m360

# From an ISO + STFS Title Update (000B0000) + STFS DLC (00000002)
metal360 pack-m360 \
  --iso ./cube-demo.iso \
  --stfs ./tu00000001_00000000 \
  --stfs ./0123456789ABCDEF0123456789ABCDEF01234567 \
  -o cube-demo.m360

# From a GOD (SVOD) dump (header file or folder containing <hex> + <hex>.data/) + STFS packages
metal360 pack-m360 \
  --god ./Content/0000000000000000/4D333630/00007000/4D333630AABBCCDD \
  --stfs ./tu00000001_00000000 \
  --stfs ./dlc1_stfs \
  -o cube-demo.m360

# Multi-disc GOD dump (repeatable --god -> mounts game, disc2, disc3, ...)
metal360 pack-m360 --god ./disc1_god --god ./disc2_god -o cube-demo-2disc.m360

# Full Content tree (auto-picks 00007000 GOD, highest-version 000B0000 TU, and 00000002 DLCs)
metal360 pack-m360 --content-tree ./Content/0000000000000000/4D333630 --cover ./cover.png --shader-seed-dir ./shader_seed -o cube-demo.m360

# Pack directly with seekable LZ4 block compression (recommended for streamed game data)
metal360 pack-m360 --iso ./cube-demo.iso --compress lz4 --block-size 65536 -o cube-demo-lz4.m360

# Pack with Apple's LZFSE instead (smaller; macOS only)
metal360 pack-m360 --iso ./cube-demo.iso --compress lzfse -o cube-demo-lzfse.m360

# Re-pack an existing .m360 archive with another codec (verified before atomic replace)
metal360 compress-m360 cube-demo.m360 --in-place --compress lz4
metal360 compress-m360 cube-demo.m360 -o cube-demo-lzfse.m360 --compress lzfse --jobs 4
metal360 compress-m360 cube-demo-lz4.m360 -o cube-demo-plain.m360 --compress none

# Tail-append shader seeds and/or cover art into an existing .m360 in milliseconds (zero base recopy)
metal360 merge-m360 cube-demo.m360 --shader-seed-dir ./shader_seed --cover ./cover.png

# Tail-append iOS shader prebuilds (metallib, binary archive, manifest)
metal360 merge-m360 cube-demo.m360 --shader-prebuild-dir ./shader_prebuild

# Inspect and verify (also checks every block table, decodes every compressed block, and compares every crc32)
metal360 inspect-m360 cube-demo.m360
metal360 verify-m360 cube-demo.m360
```

---

## Apple Uniform Type Identifier (UTI)

- Exported UTI: `io.metal360.archive`
- Conforms to: `public.data`
- File extension: `m360`
- MIME type: `application/x-metal360-archive`
