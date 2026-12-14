# SPDX-License-Identifier: 0BSD
"""Offline unit tests for clean-room SVOD/GOD reader and GOD + STFS -> .m360 conversion."""

from __future__ import annotations

import io
import json
import os
import struct
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

from metal360 import cli, m360
from metal360.formats.errors import FormatError
from metal360.formats.svod import (
    BLOCK_SIZE,
    CONTENT_GAMES_ON_DEMAND,
    DATA_BLOCKS_PER_FILE,
    FEATURE_ENHANCED_GDFX,
    L0_GROUP_DATA_BLOCKS,
    L0_GROUP_TOTAL_BLOCKS,
    L0_GROUPS_PER_FILE,
    SvodPackage,
    read_svod_header,
)
from metal360.formats.xdvdfs import DESCRIPTOR_AT, MAGIC as GDFX_MAGIC, SECTOR
from tests.fixtures.formats import synth


def _utf16(s: str, n: int) -> bytes:
    return s.encode("utf-16-be").ljust(n, b"\x00")


def _make_svod_header(
    *,
    magic: bytes = b"LIVE",
    content_type: int = CONTENT_GAMES_ON_DEMAND,
    title_id: int = 0x415608C3,
    media_id: int = 0x11223344,
    disc_number: int = 1,
    disc_in_set: int = 1,
    features: int = 0,
    data_block_count: int = 0,
    data_block_offset: int = 0,
    data_file_count: int = 1,
    data_file_combined_size: int = 0,
    display_name: str = "Test GOD Game",
    title_name: str = "Test Title",
) -> bytes:
    hdr = bytearray(0x2000)
    hdr[:4] = magic
    struct.pack_into(">I", hdr, 0x340, 0xA000)  # header_size
    struct.pack_into(">I", hdr, 0x344, content_type)
    struct.pack_into(">Q", hdr, 0x34C, data_block_count * BLOCK_SIZE)
    struct.pack_into(">I", hdr, 0x354, media_id)
    struct.pack_into(">I", hdr, 0x358, 1)  # version
    struct.pack_into(">I", hdr, 0x35C, 1)  # base_version
    struct.pack_into(">I", hdr, 0x360, title_id)
    hdr[0x366] = disc_number
    hdr[0x367] = disc_in_set

    # SVOD volume descriptor at 0x379 (36 bytes = 0x24)
    vol = bytearray(0x24)
    vol[0] = 0x24
    vol[1] = 1  # block_cache_element_count
    vol[2] = 0  # worker_thread_processor
    vol[3] = 0  # worker_thread_priority
    vol[4:24] = b"\xAB" * 20  # root_hash
    vol[24] = features
    vol[25:28] = data_block_count.to_bytes(3, "little")
    vol[28:31] = data_block_offset.to_bytes(3, "big")
    hdr[0x379 : 0x379 + 0x24] = vol

    struct.pack_into(">I", hdr, 0x39D, data_file_count)
    struct.pack_into(">Q", hdr, 0x3A1, data_file_combined_size)
    struct.pack_into(">I", hdr, 0x3A9, 1)  # volume_type = SVOD
    hdr[0x411 : 0x411 + 0x80] = _utf16(display_name, 0x80)
    hdr[0x1691 : 0x1691 + 0x80] = _utf16(title_name, 0x80)
    return bytes(hdr)


def _write_svod_from_gdfx(
    parent_dir: Path,
    stem: str,
    gdfx_bytes: bytes,
    *,
    enhanced_gdfx: bool = False,
    title_id: int = 0x415608C3,
    disc_number: int = 1,
    disc_in_set: int = 1,
    display_name: str = "Test GOD Game",
    magic: bytes = b"LIVE",
) -> Path:
    """Wrap a GDFX disc image into a valid SVOD header + `<stem>.data/Data0000...`."""
    payload = gdfx_bytes[DESCRIPTOR_AT:] if enhanced_gdfx else gdfx_bytes
    if len(payload) % BLOCK_SIZE:
        payload += b"\x00" * (BLOCK_SIZE - (len(payload) % BLOCK_SIZE))
    total_data_blocks = len(payload) // BLOCK_SIZE

    data_dir = parent_dir / f"{stem}.data"
    data_dir.mkdir(parents=True, exist_ok=True)

    num_files = max(1, (total_data_blocks + DATA_BLOCKS_PER_FILE - 1) // DATA_BLOCKS_PER_FILE)
    combined_size = 0

    for file_idx in range(num_files):
        start_blk = file_idx * DATA_BLOCKS_PER_FILE
        end_blk = min(total_data_blocks, start_blk + DATA_BLOCKS_PER_FILE)
        chunk_blocks = end_blk - start_blk
        num_l0_groups = (chunk_blocks + L0_GROUP_DATA_BLOCKS - 1) // L0_GROUP_DATA_BLOCKS

        out = bytearray()
        # 1 Level-1 hash block filled with non-zero sentinel bytes so any read-math bug fails loudly
        out.extend(b"\xEE" * BLOCK_SIZE)
        for g in range(num_l0_groups):
            # 1 Level-0 hash block filled with non-zero sentinel bytes
            out.extend(b"\xDD" * BLOCK_SIZE)
            g_start = start_blk + g * L0_GROUP_DATA_BLOCKS
            g_end = min(end_blk, g_start + L0_GROUP_DATA_BLOCKS)
            out.extend(payload[g_start * BLOCK_SIZE : g_end * BLOCK_SIZE])

        chunk_path = data_dir / f"Data{file_idx:04d}"
        chunk_path.write_bytes(bytes(out))
        combined_size += len(out)

    hdr_bytes = _make_svod_header(
        magic=magic,
        title_id=title_id,
        disc_number=disc_number,
        disc_in_set=disc_in_set,
        features=FEATURE_ENHANCED_GDFX if enhanced_gdfx else 0,
        data_block_count=total_data_blocks,
        data_block_offset=0x10 if enhanced_gdfx else 0,
        data_file_count=num_files,
        data_file_combined_size=combined_size,
        display_name=display_name,
    )
    hdr_path = parent_dir / stem
    hdr_path.write_bytes(hdr_bytes)
    return hdr_path


def _write_sparse_multichunk_svod(
    parent_dir: Path,
    stem: str,
    cross_file_payload: bytes,
    *,
    enhanced_gdfx: bool = False,
) -> Path:
    """Create a 2-chunk (`Data0000` + `Data0001`) sparse SVOD whose file straddles block 41615 -> 41616."""
    # Place `cross.bin` starting at the last data block of Data0000 (block 41615 = 0xA28F),
    # extending into Data0001 (block 41616 = 0xA290).
    base_sectors = (DESCRIPTOR_AT // SECTOR) if enhanced_gdfx else 0
    cross_start_data_block = DATA_BLOCKS_PER_FILE - 1  # 41615 -> last 4 KiB of Data0000
    cross_sector = base_sectors + cross_start_data_block * 2

    root_sector = 34
    entry_name = b"cross.bin"
    dir_entry = struct.pack(
        "<HHIIBB",
        0,
        0,
        cross_sector,
        len(cross_file_payload),
        0x20,
        len(entry_name),
    ) + entry_name
    root_dir_bytes = dir_entry.ljust(SECTOR, b"\xFF")

    vd = GDFX_MAGIC + struct.pack("<2I", root_sector, len(root_dir_bytes)) + b"\x00" * 8
    vd = vd.ljust(0x7EC, b"\x00") + GDFX_MAGIC

    data_dir = parent_dir / f"{stem}.data"
    data_dir.mkdir(parents=True, exist_ok=True)

    # Physical offset helper for a data block inside Data0000
    def phys_off(blk_in_file: int) -> int:
        g, b = divmod(blk_in_file, L0_GROUP_DATA_BLOCKS)
        return (1 + g * L0_GROUP_TOTAL_BLOCKS + 1 + b) * BLOCK_SIZE

    full_data0_size = (1 + L0_GROUPS_PER_FILE * L0_GROUP_TOTAL_BLOCKS) * BLOCK_SIZE
    data0 = data_dir / "Data0000"
    with open(data0, "wb") as f:
        f.truncate(full_data0_size)
        # Write Volume Descriptor (sector 32 -> data block 0 if enhanced, else 16)
        vd_block = 0 if enhanced_gdfx else 16
        f.seek(phys_off(vd_block))
        f.write(vd)
        # Write root dir (sector 34 -> data block 1 if enhanced, else 17)
        root_block = 1 if enhanced_gdfx else 17
        f.seek(phys_off(root_block))
        f.write(root_dir_bytes)
        # Write first 4096 bytes of cross_file_payload into the final data block of Data0000
        f.seek(phys_off(DATA_BLOCKS_PER_FILE - 1))
        f.write(cross_file_payload[:BLOCK_SIZE])

    # Write remaining bytes of cross_file_payload into Data0001 starting at data block 0 (phys 0x2000)
    tail = cross_file_payload[BLOCK_SIZE:]
    tail_blocks = max(1, (len(tail) + BLOCK_SIZE - 1) // BLOCK_SIZE)
    data1_bytes = (
        b"\xEE" * BLOCK_SIZE  # L1 hash
        + b"\xDD" * BLOCK_SIZE  # L0 hash 0
        + tail.ljust(tail_blocks * BLOCK_SIZE, b"\x00")
    )
    data1 = data_dir / "Data0001"
    data1.write_bytes(data1_bytes)

    total_data_blocks = DATA_BLOCKS_PER_FILE + tail_blocks
    hdr_bytes = _make_svod_header(
        title_id=0x415608C3,
        features=FEATURE_ENHANCED_GDFX if enhanced_gdfx else 0,
        data_block_count=total_data_blocks,
        data_block_offset=0x10 if enhanced_gdfx else 0,
        data_file_count=2,
        data_file_combined_size=full_data0_size + len(data1_bytes),
        display_name="MultiChunk Test",
    )
    hdr_path = parent_dir / stem
    hdr_path.write_bytes(hdr_bytes)
    return hdr_path


class SvodReaderTests(unittest.TestCase):
    def test_header_parsing_and_validation(self) -> None:
        raw = _make_svod_header(
            magic=b"PIRS",
            title_id=0x4D5309C9,
            disc_number=2,
            disc_in_set=2,
            features=FEATURE_ENHANCED_GDFX,
            data_block_count=12345,
            data_block_offset=0x002000,
            data_file_count=3,
            display_name="Halo 4 Disc 2",
            title_name="Halo 4",
        )
        hdr = read_svod_header(raw)
        self.assertEqual(hdr.magic, "PIRS")
        self.assertEqual(hdr.content_type, CONTENT_GAMES_ON_DEMAND)
        self.assertEqual(hdr.title_id, "4D5309C9")
        self.assertEqual(hdr.disc_number, 2)
        self.assertEqual(hdr.disc_in_set, 2)
        self.assertEqual(hdr.display_name, "Halo 4 Disc 2")
        self.assertEqual(hdr.title_name, "Halo 4")
        self.assertTrue(hdr.volume.enhanced_gdfx)
        self.assertEqual(hdr.volume.device_features, FEATURE_ENHANCED_GDFX)
        self.assertEqual(hdr.volume.data_block_count, 12345)
        self.assertEqual(hdr.volume.data_block_offset, 0x002000)

        with self.assertRaises(FormatError):
            read_svod_header(b"\x00" * 0x2000)

        bad_type = _make_svod_header(content_type=0x00000002)
        with self.assertRaises(FormatError):
            read_svod_header(bad_type)

    def test_standard_and_enhanced_gdfx_cross_l0_hash_boundary(self) -> None:
        # > 204 * 4096 (835,584) bytes forces multiple L0 hash groups inside Data0000!
        big_payload = os.urandom(BLOCK_SIZE * (L0_GROUP_DATA_BLOCKS + 12) + 333)
        files = {
            "default.xex": synth.make_xex(title_id=0x415608C3),
            "zone/big_l0_cross.ff": big_payload,
            "zone/small.txt": b"after_hash_boundary",
            "empty.bin": b"",
        }
        gdfx = synth.make_xiso(files)

        for enhanced in (False, True):
            with self.subTest(enhanced_gdfx=enhanced), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                hdr_path = _write_svod_from_gdfx(
                    root,
                    "415608C3AABBCCDD",
                    gdfx,
                    enhanced_gdfx=enhanced,
                    display_name="BO2 GOD",
                )
                # Open via header file AND via containing directory
                for open_target in (hdr_path, root):
                    with SvodPackage(open_target) as svod, svod.open_xdvdfs() as disc:
                        self.assertEqual(svod.header.volume.enhanced_gdfx, enhanced)
                        walked = {e.path: e for e in disc.walk() if not e.is_dir}
                        self.assertEqual(set(walked.keys()), set(files.keys()))
                        for rel, expected in files.items():
                            got = b"".join(disc.iter_file(walked[rel], chunk=16384))
                            self.assertEqual(got, expected, f"mismatch for {rel} (enhanced={enhanced})")

    def test_crosses_data0000_to_data0001_chunk_boundary(self) -> None:
        # 12 KiB file: first 4 KiB live in Data0000 block 41615, remaining 8 KiB in Data0001 blocks 0..1!
        cross_payload = b"HEAD_IN_DATA0000_" + os.urandom(BLOCK_SIZE * 2 + 777) + b"_TAIL_IN_DATA0001"
        for enhanced in (False, True):
            with self.subTest(enhanced_gdfx=enhanced), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                hdr_path = _write_sparse_multichunk_svod(
                    root,
                    "DEADBEEF00000001",
                    cross_payload,
                    enhanced_gdfx=enhanced,
                )
                with SvodPackage(hdr_path) as svod, svod.open_xdvdfs() as disc:
                    self.assertEqual(len(svod.data_files), 2)
                    entry = disc.find("cross.bin")
                    self.assertIsNotNone(entry)
                    assert entry is not None
                    self.assertEqual(disc.read_file(entry), cross_payload)
                    self.assertEqual(b"".join(disc.iter_file(entry, chunk=3000)), cross_payload)


class PackM360GodStfsTests(unittest.TestCase):
    def test_end_to_end_cli_god_plus_stfs_tu_and_dlc(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game_files = {
                "default_mp.xex": synth.make_xex(title_id=0x415608C3),
                "zone/English/common.ff": os.urandom(BLOCK_SIZE * 210 + 19),
                "readme.txt": b"black_ops_2_god",
            }
            god_dir = root / "god_pkg"
            god_dir.mkdir()
            god_hdr = _write_svod_from_gdfx(
                god_dir,
                "415608C311111111",
                synth.make_xiso(game_files),
                enhanced_gdfx=True,
                title_id=0x415608C3,
                display_name="Call of Duty: Black Ops II",
            )

            tu_files = {
                "default_mp.xexp": b"XEXP_TU18_PATCH_" + os.urandom(5000),
                "patch_mp.ff": b"PATCH_MP_FF_DATA",
            }
            tu_path = root / "tu00000001_00000000"
            tu_path.write_bytes(
                synth.make_stfs(
                    tu_files,
                    title_id=0x415608C3,
                    content_type=0x000B0000,
                    version=18,
                    name="BO2 TU18",
                )
            )

            dlc1_files = {"dlc1_load_zm.ff": b"REVOLUTION_DLC_" + os.urandom(6000)}
            dlc1_id = "303D76C31440625195B6B338D4F88241661B782E41"
            dlc1_path = root / dlc1_id
            dlc1_path.write_bytes(
                synth.make_stfs(
                    dlc1_files,
                    title_id=0x415608C3,
                    content_type=0x00000002,
                    chained=True,
                    read_only=False,
                    name="Revolution",
                )
            )

            dlc2_files = {"sub/dlc4_origins.ff": b"ORIGINS_DLC_DATA"}
            dlc2_id = "F56FA9BEE7E5DEE624BD7BAE7206A75D230081CF41"
            dlc2_path = root / dlc2_id
            dlc2_path.write_bytes(
                synth.make_stfs(
                    dlc2_files,
                    title_id=0x415608C3,
                    content_type=0x00000002,
                    name="Apocalypse",
                )
            )

            out_m360 = root / "bo2.m360"
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(
                    [
                        "pack-m360",
                        "--god",
                        str(god_hdr),
                        "--stfs",
                        str(tu_path),
                        "--stfs",
                        str(dlc1_path),
                        "--stfs",
                        str(dlc2_path),
                        "--update-label",
                        "TU18",
                        "-o",
                        str(out_m360),
                    ]
                )
            self.assertEqual(rc, 0)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["verify-m360", "--json", str(out_m360)])
            self.assertEqual(rc, 0)
            vjson = json.loads(buf.getvalue())
            self.assertTrue(vjson["verified"])
            self.assertEqual(vjson["title_id"], "415608C3")
            self.assertEqual(vjson["display_name"], "Call of Duty: Black Ops II")
            self.assertEqual(vjson["dlc_count"], 2)
            self.assertEqual(vjson["update_label"], "TU18")
            self.assertEqual(vjson["mounts"], ["game", "update", "content"])

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["inspect-m360", "--json", str(out_m360)])
            self.assertEqual(rc, 0)
            ijson = json.loads(buf.getvalue())
            self.assertEqual(ijson["entry_count"], 7)

            # Verify every single extracted slice byte-for-byte!
            verified = m360.verify_m360(out_m360)
            raw = out_m360.read_bytes()
            by_key = {(e.mount, e.path): e for e in verified.toc.entries}

            for rel, expected in game_files.items():
                e = by_key[("game", rel)]
                self.assertEqual(raw[e.offset : e.offset + e.size], expected)
            for rel, expected in tu_files.items():
                e = by_key[("update", rel)]
                self.assertEqual(raw[e.offset : e.offset + e.size], expected)
            e_dlc1 = by_key[("content", f"0000000000000000/415608C3/00000002/{dlc1_id}/dlc1_load_zm.ff")]
            self.assertEqual(raw[e_dlc1.offset : e_dlc1.offset + e_dlc1.size], dlc1_files["dlc1_load_zm.ff"])
            e_dlc2 = by_key[("content", f"0000000000000000/415608C3/00000002/{dlc2_id}/sub/dlc4_origins.ff")]
            self.assertEqual(raw[e_dlc2.offset : e_dlc2.offset + e_dlc2.size], dlc2_files["sub/dlc4_origins.ff"])

    def test_multidisc_god_packing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            d1_dir = root / "disc1"
            d2_dir = root / "disc2"
            d1_dir.mkdir()
            d2_dir.mkdir()

            d1_files = {"default.xex": synth.make_xex(title_id=0x454108CE), "d1.pak": b"DISC1_PAYLOAD"}
            d2_files = {"d2.pak": b"DISC2_PAYLOAD_ENHANCED"}
            _write_svod_from_gdfx(
                d1_dir,
                "454108CE00000001",
                synth.make_xiso(d1_files),
                enhanced_gdfx=False,
                title_id=0x454108CE,
                disc_number=1,
                disc_in_set=2,
                display_name="Mass Effect 2",
            )
            _write_svod_from_gdfx(
                d2_dir,
                "454108CE00000002",
                synth.make_xiso(d2_files),
                enhanced_gdfx=True,
                title_id=0x454108CE,
                disc_number=2,
                disc_in_set=2,
                display_name="Mass Effect 2",
            )

            out = root / "me2.m360"
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["pack-m360", "--god", str(d1_dir), "--god", str(d2_dir), "-o", str(out)])
            self.assertEqual(rc, 0)

            verified = m360.verify_m360(out)
            self.assertEqual(verified.toc.disc_count, 2)
            self.assertEqual(verified.toc.mounts, ["game", "disc2"])
            self.assertEqual(verified.toc.title_id, "454108CE")
            raw = out.read_bytes()
            by_key = {(e.mount, e.path): e for e in verified.toc.entries}
            self.assertEqual(by_key[("game", "d1.pak")].disc, 1)
            self.assertEqual(by_key[("disc2", "d2.pak")].disc, 2)
            e1 = by_key[("game", "d1.pak")]
            e2 = by_key[("disc2", "d2.pak")]
            self.assertEqual(raw[e1.offset : e1.offset + e1.size], b"DISC1_PAYLOAD")
            self.assertEqual(raw[e2.offset : e2.offset + e2.size], b"DISC2_PAYLOAD_ENHANCED")

    def test_content_tree_auto_discovery_via_content_tree_and_god(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tid = "415608C3"
            content_root = root / "Content"
            title_dir = content_root / "0000000000000000" / tid
            god_dir = title_dir / "00007000"
            tu_dir = title_dir / "000B0000"
            dlc_dir = title_dir / "00000002"
            god_dir.mkdir(parents=True)
            tu_dir.mkdir(parents=True)
            dlc_dir.mkdir(parents=True)

            # Write Disc 2 first alphabetically to verify disc_number sorting puts Disc 1 in 'game'
            _write_svod_from_gdfx(
                god_dir,
                "AAAA_DISC2",
                synth.make_xiso({"disc2_only.bin": b"D2"}),
                title_id=0x415608C3,
                disc_number=2,
                disc_in_set=2,
                display_name="Tree Game",
            )
            _write_svod_from_gdfx(
                god_dir,
                "ZZZZ_DISC1",
                synth.make_xiso({"default.xex": synth.make_xex(title_id=0x415608C3), "disc1.bin": b"D1"}),
                title_id=0x415608C3,
                disc_number=1,
                disc_in_set=2,
                display_name="Tree Game",
            )

            # Two Title Updates: version 2 and version 5 -> version 5 should win automatically!
            (tu_dir / "tu_v2").write_bytes(
                synth.make_stfs({"default.xexp": b"OLD_TU2"}, title_id=0x415608C3, content_type=0x000B0000, version=2)
            )
            (tu_dir / "tu_v5").write_bytes(
                synth.make_stfs({"default.xexp": b"NEW_TU5"}, title_id=0x415608C3, content_type=0x000B0000, version=5)
            )
            (dlc_dir / "DLC_PACK_A").write_bytes(
                synth.make_stfs({"map_a.ff": b"MAP_A"}, title_id=0x415608C3, content_type=0x00000002)
            )

            for flag, target in (("--content-tree", content_root), ("--god", title_dir)):
                with self.subTest(flag=flag):
                    out = root / f"tree_{flag.strip('-')}.m360"
                    buf = io.StringIO()
                    with redirect_stdout(buf):
                        rc = cli.main(["pack-m360", flag, str(target), "-o", str(out)])
                    self.assertEqual(rc, 0)
                    verified = m360.verify_m360(out)
                    self.assertEqual(verified.toc.disc_count, 2)
                    self.assertEqual(verified.toc.dlc_count, 1)
                    self.assertEqual(verified.toc.mounts, ["game", "update", "content", "disc2"])
                    raw = out.read_bytes()
                    by_key = {(e.mount, e.path): e for e in verified.toc.entries}
                    e_tu = by_key[("update", "default.xexp")]
                    self.assertEqual(raw[e_tu.offset : e_tu.offset + e_tu.size], b"NEW_TU5")
                    e_d1 = by_key[("game", "disc1.bin")]
                    self.assertEqual(raw[e_d1.offset : e_d1.offset + e_d1.size], b"D1")
                    e_d2 = by_key[("disc2", "disc2_only.bin")]
                    self.assertEqual(raw[e_d2.offset : e_d2.offset + e_d2.size], b"D2")
                    e_dlc = by_key[("content", f"0000000000000000/{tid}/00000002/DLC_PACK_A/map_a.ff")]
                    self.assertEqual(raw[e_dlc.offset : e_dlc.offset + e_dlc.size], b"MAP_A")

    def test_refuses_god_passed_to_stfs_and_unsupported_stfs_type(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            g = root / "game"
            g.mkdir()
            (g / "default.xex").write_bytes(synth.make_xex())

            bad_stfs = root / "savegame_stfs"
            bad_stfs.write_bytes(synth.make_stfs({"save.dat": b"1"}, content_type=0x00000001))

            with self.assertRaises(m360.M360Error) as ctx:
                m360.pack_m360(root / "out.m360", game_dir=g, stfs_packages=[bad_stfs])
            self.assertIn("unsupported STFS content_type", ctx.exception.message)

            god_as_stfs = root / "god_hdr"
            god_as_stfs.write_bytes(synth.make_stfs({"x": b"1"}, content_type=CONTENT_GAMES_ON_DEMAND))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.pack_m360(root / "out2.m360", game_dir=g, stfs_packages=[god_as_stfs])
            self.assertIn("--god", ctx.exception.message)


if __name__ == "__main__":
    unittest.main()
