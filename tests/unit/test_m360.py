# SPDX-License-Identifier: 0BSD
"""Unit tests for clean-room .m360 container packing, inspection, verification, and CLI."""

from __future__ import annotations

import io
import json
import random
import struct
import tempfile
import unittest
import zlib
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

from metal360 import cli, m360


def _make_minimal_xex2(title_id: int) -> bytes:
    """Builds a minimal XEX2 header carrying only the ExecutionInfo optional header."""
    # Header: magic(4), flags(4), pe_off(4), res(4), sec_off(4), opt_count(4) = 24 bytes
    # 1 opt header entry: key(4) = 0x00040006, offset(4) = 32 -> 8 bytes (total 32)
    # ExecutionInfo at offset 32: media(4), ver(4), base_ver(4), title_id(4), plat(1), etype(1), disc(1), discs(1) = 20 bytes
    header = struct.pack(">4s5I", b"XEX2", 0, 0x1000, 0, 0x100, 1)
    opt = struct.pack(">2I", 0x00040006, 32)
    exec_info = struct.pack(">4I4B", 0x11223344, 1, 1, title_id, 0, 0, 1, 1)
    return header + opt + exec_info + b"\x00" * 64


class M360Tests(unittest.TestCase):
    def test_pack_inspect_verify_roundtrip_data_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data_dir = root / "data"
            (data_dir / "game" / "zone" / "English").mkdir(parents=True)
            (data_dir / "update").mkdir(parents=True)
            dlc1 = (
                data_dir
                / "content"
                / "0000000000000000"
                / "415608C3"
                / "00000002"
                / "303D76C31440625195B6B338D4F88241661B782E41"
            )
            dlc2 = (
                data_dir
                / "content"
                / "0000000000000000"
                / "415608C3"
                / "00000002"
                / "F56FA9BEE7E5DEE624BD7BAE7206A75D230081CF41"
            )
            dlc1.mkdir(parents=True)
            dlc2.mkdir(parents=True)

            xex_bytes = _make_minimal_xex2(0x415608C3)
            (data_dir / "game" / "default_mp.xex").write_bytes(xex_bytes)
            (data_dir / "game" / "zone" / "English" / "zm_tomb.ff").write_bytes(b"ORIGINS_DATA")
            (data_dir / "game" / "empty.bin").write_bytes(b"")
            (data_dir / "game" / ".DS_Store").write_bytes(b"ignored")
            (data_dir / "game" / "._appledouble").write_bytes(b"ignored")
            (data_dir / "update" / "default_mp.xexp").write_bytes(b"TU2_XEXP")
            (dlc1 / "dlc1_load_zm.ff").write_bytes(b"DLC1_DATA")
            (dlc2 / "dlc3_load_zm.ff").write_bytes(b"DLC3_DATA")

            cover = root / "cover.png"
            cover.write_bytes(b"\x89PNG\r\n\x1a\nFAKEPNG")

            out_path = root / "bo2.m360"
            info = m360.pack_m360(
                out_path,
                data_dir=data_dir,
                cover=cover,
                game_id="bo2",
                display_name="Call of Duty: Black Ops II",
                update_label="TU2",
            )

            self.assertEqual(info.header.version, 2)
            self.assertEqual(info.header.payload_align, 4096)
            self.assertEqual(info.toc.game_id, "bo2")
            self.assertEqual(info.toc.title_id, "415608C3")
            self.assertEqual(info.toc.dlc_count, 2)
            self.assertEqual(info.toc.mounts, ["game", "update", "content", "meta"])
            self.assertEqual(info.toc.update_label, "TU2")
            self.assertEqual(len(info.toc.entries), 7)

            # Inspect and verify round-trip.
            inspected = m360.inspect_m360(out_path)
            verified = m360.verify_m360(out_path)
            self.assertEqual(inspected, verified)
            self.assertEqual(inspected.header.total_size, out_path.stat().st_size)

            # Verify alignment and exact slice bytes via raw seek+read.
            raw = out_path.read_bytes()
            by_key = {(e.mount, e.path): e for e in verified.toc.entries}
            for e in verified.toc.entries:
                if e.size > 0:
                    self.assertEqual(e.offset % 4096, 0)
                    self.assertGreaterEqual(e.offset, 4096)
                else:
                    self.assertEqual(e.offset, 0)

            xex_e = by_key[("game", "default_mp.xex")]
            self.assertEqual(raw[xex_e.offset : xex_e.offset + xex_e.size], xex_bytes)
            ff_e = by_key[("game", "zone/English/zm_tomb.ff")]
            self.assertEqual(raw[ff_e.offset : ff_e.offset + ff_e.size], b"ORIGINS_DATA")
            upd_e = by_key[("update", "default_mp.xexp")]
            self.assertEqual(raw[upd_e.offset : upd_e.offset + upd_e.size], b"TU2_XEXP")
            cov_e = by_key[("meta", "cover.png")]
            self.assertEqual(raw[cov_e.offset : cov_e.offset + cov_e.size], b"\x89PNG\r\n\x1a\nFAKEPNG")

    def _paths(self, info: m360.M360Info) -> set[str]:
        return {e.path for e in info.toc.entries if e.mount == "game"}

    def test_system_update_is_stripped_by_default_and_kept_on_request(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            g = root / "game"
            (g / "$SystemUpdate").mkdir(parents=True)
            (g / "default.xex").write_bytes(b"XEX2_TEST_PAYLOAD")
            (g / "$SystemUpdate" / "su20076000_00000000").write_bytes(b"x" * 1000)
            (g / "data").mkdir()
            (g / "data" / "$SystemUpdate").mkdir()   # only a top-level folder is the console update
            (g / "data" / "$SystemUpdate" / "keep.bin").write_bytes(b"kept")
            messages: list[str] = []
            default = m360.pack_m360(root / "a.m360", game_dir=g, game_id="t", progress=messages.append)
            self.assertEqual(self._paths(default), {"default.xex", "data/$SystemUpdate/keep.bin"})
            self.assertTrue(any("Left out $SystemUpdate: 1 file(s)" in m for m in messages), messages)
            full = m360.pack_m360(root / "b.m360", game_dir=g, game_id="t", include_system_update=True)
            self.assertEqual(self._paths(full), {"default.xex", "data/$SystemUpdate/keep.bin",
                                                 "$SystemUpdate/su20076000_00000000"})
            m360.verify_m360(root / "a.m360")
            self.assertTrue(m360.is_system_update_path("$systemUPDATE/a.xex"))
            self.assertFalse(m360.is_system_update_path("data/$SystemUpdate/a"))
            self.assertFalse(m360.is_system_update_path("$SystemUpdate"))

    def test_system_update_is_stripped_from_an_iso(self) -> None:
        from tests.fixtures.formats import synth
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            iso = root / "disc.iso"
            iso.write_bytes(synth.make_xiso({"default.xex": _make_minimal_xex2(0x12345678),
                                             "$SystemUpdate/AvatarEditor.xex": b"d" * 5000}))
            self.assertEqual(self._paths(m360.pack_m360(root / "a.m360", iso=iso, game_id="t")), {"default.xex"})
            kept = m360.pack_m360(root / "b.m360", iso=iso, game_id="t", include_system_update=True)
            self.assertEqual(self._paths(kept), {"default.xex", "$SystemUpdate/AvatarEditor.xex"})

    def test_cli_include_system_update_flag(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            g = root / "game"
            (g / "$SystemUpdate").mkdir(parents=True)
            (g / "default.xex").write_bytes(b"XEX2_TEST_PAYLOAD")
            (g / "$SystemUpdate" / "su").write_bytes(b"x" * 100)
            for extra, expect in (([], {"default.xex"}), (["--include-system-update"], {"default.xex", "$SystemUpdate/su"})):
                out = root / f"cli{len(extra)}.m360"
                with redirect_stdout(io.StringIO()):
                    rc = cli.main(["pack-m360", "--game-dir", str(g), "--game-id", "demo", "-o", str(out), *extra])
                self.assertEqual(rc, 0)
                self.assertEqual(self._paths(m360.inspect_m360(out)), expect)

    def test_detects_truncation_crc_and_bad_bounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            g = root / "game"
            g.mkdir()
            (g / "default.xex").write_bytes(b"XEX2_TEST_PAYLOAD")
            good = root / "good.m360"
            m360.pack_m360(good, game_dir=g, game_id="test", title_id="12345678", display_name="Test")

            data = bytearray(good.read_bytes())

            # 1. Truncated file
            trunc = root / "trunc.m360"
            trunc.write_bytes(bytes(data[:-8]))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.inspect_m360(trunc)
            self.assertIn("truncated", ctx.exception.message.lower())

            # 2. Corrupted TOC CRC32
            bad_crc = root / "bad_crc.m360"
            mut = bytearray(data)
            mut[24] ^= 0xFF
            bad_crc.write_bytes(bytes(mut))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.verify_m360(bad_crc)
            self.assertIn("crc32", ctx.exception.message.lower())

            # 3. Bad magic
            bad_magic = root / "bad_magic.m360"
            mut = bytearray(data)
            mut[0:4] = b"NOPE"
            bad_magic.write_bytes(bytes(mut))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.inspect_m360(bad_magic)
            self.assertIn("magic", ctx.exception.message.lower())

            # 4. Out-of-bounds entry slice (valid CRC, bad slice)
            oob = root / "oob.m360"
            toc_off = 4096
            bad_toc = json.dumps(
                {
                    "version": 1,
                    "game_id": "t",
                    "title_id": "",
                    "display_name": "T",
                    "disc_count": 1,
                    "mounts": ["game"],
                    "dlc_count": 0,
                    "entries": [{"mount": "game", "path": "a.bin", "offset": 4096, "size": 999999}],
                }
            ).encode("utf-8")
            crc = zlib.crc32(bad_toc) & 0xFFFFFFFF
            total = toc_off + len(bad_toc)
            hdr = m360.HEADER_STRUCT.pack(b"M360", 1, 0, toc_off, len(bad_toc), crc, 4096, total, b"\x00" * 24)
            oob.write_bytes(hdr + b"\x00" * (toc_off - 64) + bad_toc)
            with self.assertRaises(m360.M360Error) as ctx:
                m360.verify_m360(oob)
            self.assertIn("exceeds toc_offset", ctx.exception.message.lower())

    def test_cli_pack_inspect_verify(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            g = root / "game"
            g.mkdir()
            (g / "a.bin").write_bytes(b"hello world")
            out = root / "cli.m360"

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["pack-m360", "--game-dir", str(g), "--game-id", "demo", "-o", str(out)])
            self.assertEqual(rc, 0)
            self.assertTrue(out.is_file())

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["inspect-m360", "--json", str(out)])
            self.assertEqual(rc, 0)
            parsed = json.loads(buf.getvalue())
            self.assertEqual(parsed["game_id"], "demo")
            self.assertEqual(parsed["entry_count"], 1)

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["verify-m360", "--json", str(out)])
            self.assertEqual(rc, 0)
            parsed = json.loads(buf.getvalue())
            self.assertTrue(parsed["verified"])

    def test_multidisc_packing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            d1 = root / "game"
            d2 = root / "disc2"
            d1.mkdir()
            d2.mkdir()
            (d1 / "default.xex").write_bytes(b"DISC1")
            (d2 / "extra.bsa").write_bytes(b"DISC2")
            out = root / "multi.m360"

            info = m360.pack_m360(out, game_dir=d1, disc2_dir=d2, game_id="me2", display_name="Mass Effect 2")
            self.assertEqual(info.toc.disc_count, 2)
            self.assertEqual(info.toc.mounts, ["game", "disc2"])
            verified = m360.verify_m360(out)
            discs = {e.mount: e.disc for e in verified.toc.entries}
            self.assertEqual(discs, {"game": 1, "disc2": 2})

    def test_merge_m360_tail_append_zero_base_recopy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            base_game = root / "base_game"
            base_game.mkdir()
            (base_game / "default_mp.xex").write_bytes(b"BASE_XEX_PAYLOAD_12345")
            (base_game / "common.ff").write_bytes(b"OLD_COMMON_FF")

            base_path = root / "bo2.m360"
            before_info = m360.pack_m360(
                base_path,
                game_dir=base_game,
                game_id="bo2",
                title_id="415608C3",
                display_name="Call of Duty: Black Ops II",
            )
            old_toc_offset = before_info.header.toc_offset
            # Snapshot base payload region [4096 .. old_toc_offset) before merge.
            original_base_payload = base_path.read_bytes()[4096:old_toc_offset]

            # Build an add-on .m360 with an updated common.ff, a TU2 update mount, and 1 DLC.
            addon_data = root / "addon_data"
            (addon_data / "game").mkdir(parents=True)
            (addon_data / "update").mkdir(parents=True)
            dlc_dir = (
                addon_data
                / "content"
                / "0000000000000000"
                / "415608C3"
                / "00000002"
                / "303D76C31440625195B6B338D4F88241661B782E41"
            )
            dlc_dir.mkdir(parents=True)
            (addon_data / "game" / "common.ff").write_bytes(b"NEW_COMMON_FF_FROM_ADDON")
            (addon_data / "update" / "default_mp.xexp").write_bytes(b"TU2_XEXP_PATCH")
            (dlc_dir / "dlc1_load_zm.ff").write_bytes(b"DLC1_REVOLUTION")

            addon_path = root / "bo2-dlc1.m360"
            m360.pack_m360(
                addon_path,
                data_dir=addon_data,
                game_id="bo2",
                title_id="415608C3",
                update_label="TU2",
            )

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["merge-m360", "--json", str(base_path), str(addon_path)])
            self.assertEqual(rc, 0)
            merged_json = json.loads(buf.getvalue())
            self.assertTrue(merged_json["verified"])
            self.assertEqual(merged_json["dlc_count"], 1)
            self.assertEqual(merged_json["update_label"], "TU2")
            self.assertEqual(merged_json["mounts"], ["game", "update", "content"])

            # Verify merged archive and confirm base payload region [4096..old_toc_offset) was UNTOUCHED!
            verified = m360.verify_m360(base_path)
            raw = base_path.read_bytes()
            self.assertEqual(raw[4096:old_toc_offset], original_base_payload)

            by_key = {(e.mount, e.path): e for e in verified.toc.entries}
            self.assertEqual(len(by_key), 4)
            e_xex = by_key[("game", "default_mp.xex")]
            e_common = by_key[("game", "common.ff")]
            e_xexp = by_key[("update", "default_mp.xexp")]
            e_dlc = by_key[
                (
                    "content",
                    "0000000000000000/415608C3/00000002/303D76C31440625195B6B338D4F88241661B782E41/dlc1_load_zm.ff",
                )
            ]
            self.assertEqual(raw[e_xex.offset : e_xex.offset + e_xex.size], b"BASE_XEX_PAYLOAD_12345")
            self.assertEqual(raw[e_common.offset : e_common.offset + e_common.size], b"NEW_COMMON_FF_FROM_ADDON")
            self.assertEqual(raw[e_xexp.offset : e_xexp.offset + e_xexp.size], b"TU2_XEXP_PATCH")
            self.assertEqual(raw[e_dlc.offset : e_dlc.offset + e_dlc.size], b"DLC1_REVOLUTION")

            # Also verify crash-recovery tolerance: extra trailing bytes after total_size still inspect cleanly.
            with open(base_path, "ab") as f:
                f.write(b"\xAA" * 4096)
            recovered = m360.verify_m360(base_path)
            self.assertEqual(recovered.header.total_size, verified.header.total_size)

    def test_pack_and_merge_shader_seed_and_cover_meta_mount(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game_dir = root / "game"
            game_dir.mkdir()
            (game_dir / "default_mp.xex").write_bytes(_make_minimal_xex2(0x415608C3))
            (game_dir / "zone.ff").write_bytes(b"BASE_ZONE_PAYLOAD")

            seed_dir1 = root / "seed1"
            seed_dir1.mkdir()
            (seed_dir1 / "415608C3.xsh").write_bytes(b"XSH_V1_DATA")
            (seed_dir1 / "415608C3.metal.xpso").write_bytes(b"XPSO_V1_DATA")
            (seed_dir1 / "ignored.txt").write_bytes(b"not a seed")

            cover_png = root / "art.png"
            cover_png.write_bytes(b"\x89PNG\r\n\x1a\nCOVER_V1")

            packed = root / "bo2_packed.m360"
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(
                    [
                        "pack-m360",
                        "--game-dir",
                        str(game_dir),
                        "--shader-seed-dir",
                        str(seed_dir1),
                        "--cover",
                        str(cover_png),
                        "--game-id",
                        "bo2",
                        "-o",
                        str(packed),
                    ]
                )
            self.assertEqual(rc, 0)
            self.assertIn("shader_seed: 2 file(s)", buf.getvalue())
            self.assertIn("cover.png", buf.getvalue())

            verified = m360.verify_m360(packed)
            self.assertTrue(verified.toc.has_shader_seed)
            self.assertEqual(
                verified.toc.shader_seed_files,
                ["shader_seed/415608C3.metal.xpso", "shader_seed/415608C3.xsh"],
            )
            raw = packed.read_bytes()
            by_key = {(e.mount, e.path): e for e in verified.toc.entries}
            self.assertNotIn(("meta", "shader_seed/ignored.txt"), by_key)
            e_xsh = by_key[("meta", "shader_seed/415608C3.xsh")]
            e_xpso = by_key[("meta", "shader_seed/415608C3.metal.xpso")]
            e_cov = by_key[("meta", "cover.png")]
            self.assertEqual(raw[e_xsh.offset : e_xsh.offset + e_xsh.size], b"XSH_V1_DATA")
            self.assertEqual(raw[e_xpso.offset : e_xpso.offset + e_xpso.size], b"XPSO_V1_DATA")
            self.assertEqual(raw[e_cov.offset : e_cov.offset + e_cov.size], b"\x89PNG\r\n\x1a\nCOVER_V1")

            # Inspect JSON includes meta summary + shader_seed_files.
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["inspect-m360", "--json", str(packed)])
            self.assertEqual(rc, 0)
            inspected_json = json.loads(buf.getvalue())
            self.assertTrue(inspected_json["has_shader_seed"])
            self.assertEqual(inspected_json["meta"]["cover"]["path"], "cover.png")
            self.assertEqual(inspected_json["meta"]["shader_seed"]["count"], 2)
            self.assertEqual(
                inspected_json["meta"]["shader_seed"]["bytes"],
                len(b"XSH_V1_DATA") + len(b"XPSO_V1_DATA"),
            )

            # Now test tail-append merge-m360 WITHOUT an addon .m360:
            # 1) Start from a bare base .m360 (no meta mount).
            base = root / "bo2_base.m360"
            before = m360.pack_m360(base, game_dir=game_dir, game_id="bo2")
            old_toc_offset = before.header.toc_offset
            orig_base_payload = base.read_bytes()[4096:old_toc_offset]

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(
                    [
                        "merge-m360",
                        "--json",
                        str(base),
                        "--shader-seed-dir",
                        str(seed_dir1),
                        "--cover",
                        str(cover_png),
                    ]
                )
            self.assertEqual(rc, 0)
            merged_json = json.loads(buf.getvalue())
            self.assertTrue(merged_json["verified"])
            self.assertTrue(merged_json["has_shader_seed"])
            self.assertEqual(merged_json["mounts"], ["game", "meta"])
            self.assertEqual(merged_json["meta"]["cover"]["path"], "cover.png")
            self.assertEqual(merged_json["meta"]["shader_seed"]["count"], 2)

            # Verify base payload region was completely untouched!
            self.assertEqual(base.read_bytes()[4096:old_toc_offset], orig_base_payload)

            # 2) Override existing cover.png with a JPEG cover and override 415608C3.xsh via second merge-m360.
            seed_dir2 = root / "seed2"
            seed_dir2.mkdir()
            (seed_dir2 / "415608C3.xsh").write_bytes(b"XSH_V2_UPDATED_BYTES")
            cover_jpg = root / "art.jpeg"
            cover_jpg.write_bytes(b"\xff\xd8\xff\xe0FAKEJPG_V2")

            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(
                    [
                        "merge-m360",
                        "--json",
                        str(base),
                        "--shader-seed-dir",
                        str(seed_dir2),
                        "--cover",
                        str(cover_jpg),
                    ]
                )
            self.assertEqual(rc, 0)
            v2 = m360.verify_m360(base)
            raw2 = base.read_bytes()
            self.assertEqual(raw2[4096:old_toc_offset], orig_base_payload)

            by_key2 = {(e.mount, e.path): e for e in v2.toc.entries}
            # cover.png was cleanly replaced by cover.jpg
            self.assertNotIn(("meta", "cover.png"), by_key2)
            self.assertIn(("meta", "cover.jpg"), by_key2)
            e_cov2 = by_key2[("meta", "cover.jpg")]
            e_xsh2 = by_key2[("meta", "shader_seed/415608C3.xsh")]
            e_xpso2 = by_key2[("meta", "shader_seed/415608C3.metal.xpso")]
            self.assertEqual(raw2[e_cov2.offset : e_cov2.offset + e_cov2.size], b"\xff\xd8\xff\xe0FAKEJPG_V2")
            self.assertEqual(raw2[e_xsh2.offset : e_xsh2.offset + e_xsh2.size], b"XSH_V2_UPDATED_BYTES")
            self.assertEqual(raw2[e_xpso2.offset : e_xpso2.offset + e_xpso2.size], b"XPSO_V1_DATA")


    def test_pack_and_merge_shader_prebuild_meta_mount(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game_dir = root / "game"
            game_dir.mkdir()
            (game_dir / "default.xex").write_bytes(_make_minimal_xex2(0x454107D9))
            prebuild = root / "prebuild"
            prebuild.mkdir()
            files = {
                "454107D9.ios.metallib": b"MTLB_L1",
                "454107D9.applegpu_g17p.binarchive": b"ARCHIVE_L2",
                "454107D9.ios-prebuild.json": b'{"levels":2}',
            }
            for name, data in files.items():
                (prebuild / name).write_bytes(data)
            (prebuild / "454107D9.applegpu_g17p.mtlp-json").write_bytes(b"build input, not shipped")

            packed = root / "nfsmw.m360"
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["pack-m360", "--game-dir", str(game_dir), "--shader-prebuild-dir", str(prebuild),
                               "-o", str(packed)])
            self.assertEqual(rc, 0)
            self.assertIn("shader_prebuild: 3 file(s)", buf.getvalue())
            expected = sorted(f"shader_prebuild/{n}" for n in files)
            v = m360.verify_m360(packed)
            self.assertTrue(v.toc.has_shader_prebuild)
            self.assertFalse(v.toc.has_shader_seed)
            self.assertEqual(v.toc.shader_prebuild_files, expected)
            raw = packed.read_bytes()
            for e in v.toc.entries:
                if e.mount == "meta":
                    self.assertEqual(raw[e.offset : e.offset + e.size], files[e.path.split("/", 1)[1]])
            toc = json.loads(raw[v.header.toc_offset : v.header.toc_offset + v.header.toc_size])
            self.assertTrue(toc["has_shader_prebuild"])
            self.assertEqual(toc["shader_prebuild_files"], expected)

            # Tail-append into a bare base: base payload untouched, same entries recorded.
            base = root / "base.m360"
            before = m360.pack_m360(base, game_dir=game_dir, game_id="nfsmw")
            orig_payload = base.read_bytes()[4096 : before.header.toc_offset]
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = cli.main(["merge-m360", "--json", str(base), "--shader-prebuild-dir", str(prebuild)])
            self.assertEqual(rc, 0)
            merged = json.loads(buf.getvalue())
            self.assertTrue(merged["has_shader_prebuild"])
            self.assertEqual(merged["shader_prebuild_files"], expected)
            self.assertEqual(merged["meta"]["shader_prebuild"]["bytes"], sum(len(d) for d in files.values()))
            self.assertEqual(base.read_bytes()[4096 : before.header.toc_offset], orig_payload)

            empty = root / "empty"
            empty.mkdir()
            (empty / "x.mtlp-json").write_bytes(b"x")
            with self.assertRaises(m360.M360Error):
                m360.merge_m360(base, shader_prebuild_dirs=[empty])


def _mixed_payload() -> bytes:
    """~300 KiB: compressible text, then incompressible random, then a short compressible tail."""
    rng = random.Random(7)
    return b"metal360 block compression " * 6000 + rng.randbytes(200_000) + b"zeros" * 3000


class M360CompressionTests(unittest.TestCase):
    def _game(self, root: Path) -> tuple[Path, bytes]:
        game = root / "game"
        game.mkdir()
        payload = _mixed_payload()
        (game / "big.ff").write_bytes(payload)
        (game / "tiny.txt").write_bytes(b"x" * 100)
        return game, payload

    def test_default_is_v2_uncompressed_with_crc32(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, payload = self._game(root)
            info = m360.pack_m360(root / "a.m360", game_dir=game)
            self.assertEqual(info.header.version, 2)
            self.assertNotIn(b'"compression"', (root / "a.m360").read_bytes()[info.header.toc_offset :])
            crcs = {e.path: e.crc32 for e in info.toc.entries}
            self.assertEqual(crcs["big.ff"], zlib.crc32(payload) & 0xFFFFFFFF)
            self.assertEqual(crcs["tiny.txt"], zlib.crc32(b"x" * 100) & 0xFFFFFFFF)
            self.assertEqual(m360.verify_m360(root / "a.m360"), m360.inspect_m360(root / "a.m360"))

    def _rewrite_toc(self, src: Path, dst: Path, edit, header_version: int | None = None) -> None:
        """Copies `src` with its TOC edited by `edit(toc_dict)` (header CRC fixed up)."""
        blob = src.read_bytes()
        h = m360.inspect_m360(src).header
        toc = json.loads(blob[h.toc_offset : h.toc_offset + h.toc_size])
        edit(toc)
        toc_bytes = json.dumps(toc, separators=(",", ":")).encode()
        hdr = m360.HEADER_STRUCT.pack(
            b"M360", header_version or toc["version"], 0, h.toc_offset, len(toc_bytes),
            zlib.crc32(toc_bytes) & 0xFFFFFFFF, h.payload_align, h.toc_offset + len(toc_bytes), b"\x00" * 24)
        dst.write_bytes(hdr + blob[64 : h.toc_offset] + toc_bytes)

    def test_entry_crc32_is_verified_and_optional(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            a = root / "a.m360"
            info = m360.pack_m360(a, game_dir=game)
            big = next(e for e in info.toc.entries if e.path == "big.ff")
            # flipped payload byte: TOC CRC is intact, only the per-entry crc32 catches it
            bad = bytearray(a.read_bytes())
            bad[big.offset + 5] ^= 0xFF
            (root / "bad.m360").write_bytes(bytes(bad))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.verify_m360(root / "bad.m360")
            self.assertIn("crc32 mismatch", ctx.exception.message.lower())
            # archives without crc32 (older v2 writers) still verify
            def strip(toc):
                for e in toc["entries"]:
                    e.pop("crc32", None)
            self._rewrite_toc(root / "bad.m360", root / "nocrc.m360", strip)
            self.assertTrue(all(e.crc32 is None for e in m360.verify_m360(root / "nocrc.m360").toc.entries))
            # a legacy v1 archive (no compressed entries) still reads
            self._rewrite_toc(root / "nocrc.m360", root / "legacy.m360", lambda t: t.__setitem__("version", 1))
            self.assertEqual(m360.verify_m360(root / "legacy.m360").header.version, 1)
            # out-of-range crc32 is a malformed TOC
            self._rewrite_toc(a, root / "range.m360", lambda t: t["entries"][0].__setitem__("crc32", 1 << 32))
            with self.assertRaises(m360.M360Error):
                m360.inspect_m360(root / "range.m360")

    def test_future_version_and_codec_give_forward_compat_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            a = root / "a.m360"
            m360.pack_m360(a, game_dir=game)
            blob = bytearray(a.read_bytes())
            struct.pack_into("<H", blob, 4, 3)
            (root / "v3.m360").write_bytes(bytes(blob))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.inspect_m360(root / "v3.m360")
            self.assertEqual(ctx.exception.message, m360.forward_compat_message(3, "unknown"))
            self.assertIn("requires a newer version of Metal360", ctx.exception.message)
            self._rewrite_toc(a, root / "codec.m360", lambda t: t["entries"][0].__setitem__("compression", "zstd"))
            with self.assertRaises(m360.M360Error) as ctx:
                m360.verify_m360(root / "codec.m360")
            self.assertEqual(
                ctx.exception.message,
                "This .m360 archive (version 2 / codec 'zstd') requires a newer version of Metal360")

    def test_lzfse_unavailable_message(self) -> None:
        with mock.patch.object(m360, "_libcompression", None):
            self.assertFalse(m360.codec_available("lzfse"))
            with self.assertRaises(m360.M360Error) as ctx:
                m360._require_codec("lzfse")
            self.assertIn("macOS", ctx.exception.message)

    def test_codecs_roundtrip_with_raw_fallback(self) -> None:
        for codec in ("zlib", "lz4", "lzfse"):
            if not m360.codec_available(codec):
                continue
            with self.subTest(codec=codec), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                game, payload = self._game(root)
                out = root / "a.m360"
                info = m360.pack_m360(out, game_dir=game, compress=codec, block_size=65536, jobs=3)
                self.assertEqual(info.header.version, 2)
                e = {x.path: x for x in info.toc.entries}
                self.assertEqual(e["tiny.txt"].compression, "none")
                big = e["big.ff"]
                self.assertEqual((big.compression, big.size, big.block_size), (codec, len(payload), 65536))
                self.assertLess(big.stored, big.size)
                raw = out.read_bytes()[big.offset : big.offset + big.stored]
                n = struct.unpack_from("<I", raw)[0]
                words = struct.unpack_from(f"<{n}I", raw, 4)
                self.assertEqual(n, -(-len(payload) // 65536))
                self.assertTrue(any(w & m360.RAW_BLOCK_FLAG for w in words))  # random block stored raw
                self.assertTrue(any(not w & m360.RAW_BLOCK_FLAG for w in words))
                # decode every block and compare to the source
                pos, got = 4 + 4 * n, b""
                for i, w in enumerate(words):
                    ln, logical = w & 0x7FFFFFFF, min(65536, len(payload) - i * 65536)
                    blk = raw[pos : pos + ln]
                    pos += ln
                    got += blk if w & m360.RAW_BLOCK_FLAG else m360._decompress_block(codec, blk, logical)
                self.assertEqual(got, payload)
                self.assertEqual(pos, big.stored)
                m360.verify_m360(out)

    def test_inspect_reports_v2_and_verify_catches_corruption(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            out = root / "a.m360"
            m360.pack_m360(out, game_dir=game, compress="zlib")
            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(cli.main(["inspect-m360", str(out)]), 0)
            self.assertIn("M360 v2", buf.getvalue())
            self.assertIn("zlib", buf.getvalue())
            self.assertRegex(buf.getvalue(), r"Stored: .*% of .*saved")
            buf = io.StringIO()
            with redirect_stdout(buf):
                cli.main(["inspect-m360", "--json", str(out)])
            js = json.loads(buf.getvalue())
            self.assertLess(js["stored_bytes"], js["logical_bytes"])
            self.assertEqual(js["codecs"]["zlib"]["files"], 1)

            info = m360.inspect_m360(out)
            big = next(e for e in info.toc.entries if e.path == "big.ff")
            blob = bytearray(out.read_bytes())
            blob[big.offset + 4 + 4 * 5 + 16] ^= 0xFF  # inside the first compressed block
            out.write_bytes(blob)
            with self.assertRaises(m360.M360Error):
                m360.verify_m360(out)

    def test_merge_preserves_v2(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            base = root / "base.m360"
            m360.pack_m360(base, game_dir=game, compress="zlib")
            seeds = root / "seeds"
            seeds.mkdir()
            (seeds / "a.xsh").write_bytes(b"seed")
            info = m360.merge_m360(base, shader_seed_dirs=[seeds])
            self.assertEqual(info.header.version, 2)
            self.assertEqual(m360.verify_m360(base).header.version, 2)
            self.assertEqual({e.compression for e in info.toc.entries}, {"none", "zlib"})
            # v1 add-on into v2 base, and v2 add-on into v1 base
            v2 = root / "v2.m360"
            m360.pack_m360(v2, game_dir=game, compress="zlib")
            v1 = root / "v1.m360"
            m360.pack_m360(v1, game_dir=game)
            self.assertEqual(m360.merge_m360(v1, v2).header.version, 2)
            m360.verify_m360(v1)

    def test_compress_m360_roundtrip_and_in_place(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, payload = self._game(root)
            (root / "cover.png").write_bytes(b"\x89PNG" + b"c" * 6000)
            pre = root / "pre"
            pre.mkdir()
            (pre / "a.ios.metallib").write_bytes(b"m" * 9000)
            v1 = root / "v1.m360"
            m360.pack_m360(v1, game_dir=game, cover=root / "cover.png", shader_prebuild_dirs=[pre],
                           title_id="415608C3", display_name="T")
            for codec in ("zlib", "lz4", "lzfse"):
                if not m360.codec_available(codec):
                    continue
                with self.subTest(codec=codec):
                    v2, back = root / f"{codec}.m360", root / f"{codec}-back.m360"
                    before, after = m360.compress_m360(v1, v2, compress=codec, jobs=2)
                    self.assertEqual(after.header.version, 2)
                    self.assertLess(after.file_size, before.file_size)
                    self.assertEqual(after.toc.title_id, "415608C3")
                    self.assertTrue(after.toc.has_shader_prebuild)
                    ents = {e.path: e for e in after.toc.entries}
                    self.assertEqual(ents["big.ff"].compression, codec)
                    self.assertEqual(ents["cover.png"].compression, "none")
                    self.assertEqual(ents["shader_prebuild/a.ios.metallib"].compression, "none")
                    m360.compress_m360(v2, back, compress="none")
                    self.assertEqual(back.read_bytes(), v1.read_bytes())  # byte-for-byte uncompressed again
            if m360.codec_available("lz4") and m360.codec_available("zlib"):
                m360.compress_m360(root / "lz4.m360", root / "x.m360", compress="zlib")  # lz4 -> zlib
                self.assertEqual({e.compression for e in m360.verify_m360(root / "x.m360").toc.entries} - {"none"}, {"zlib"})
            # in-place: replaced atomically; a failure leaves the original untouched and no .tmp behind
            ip = root / "ip.m360"
            ip.write_bytes(v1.read_bytes())
            m360.compress_m360(ip, ip, compress="zlib", in_place=True)
            self.assertEqual(m360.verify_m360(ip).header.version, 2)
            self.assertFalse((root / "ip.m360.tmp").exists())
            orig = ip.read_bytes()
            with self.assertRaises(m360.M360Error):
                m360.compress_m360(ip, root / "bad.m360", compress="zlib", block_size=1000)
            with self.assertRaises(m360.M360Error):
                m360.compress_m360(ip, ip, compress="none")  # same path without in_place
            self.assertEqual(ip.read_bytes(), orig)
            with redirect_stdout(io.StringIO()) as buf:
                rc = cli.main(["compress-m360", str(v1), "--compress", "zlib", "-o", str(root / "c.m360")])
            self.assertEqual(rc, 0)
            self.assertIn("Saved:", buf.getvalue())

    def test_xex_and_xexp_stay_uncompressed(self) -> None:
        if not m360.codec_available("lz4"):
            self.skipTest("lz4 unavailable")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            (game / "default.xex").write_bytes(_make_minimal_xex2(0x415608C3) + b"\0" * 8192)
            (game / "DEFAULT.XEXP").write_bytes(b"p" * 8192)
            v1 = root / "v1.m360"
            m360.pack_m360(v1, game_dir=game)
            for out, info in (
                (root / "packed.m360", lambda o: m360.pack_m360(o, game_dir=game, compress="lz4")),
                (root / "lz4.m360", lambda o: m360.compress_m360(v1, o, compress="lz4")[1]),
            ):
                with self.subTest(out=out.name):
                    ents = {e.path: e for e in info(out).toc.entries}
                    self.assertEqual(ents["default.xex"].compression, "none")
                    self.assertEqual(ents["DEFAULT.XEXP"].compression, "none")
                    self.assertEqual(ents["big.ff"].compression, "lz4")
                    m360.verify_m360(out)

    def test_invalid_args(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game, _ = self._game(root)
            with self.assertRaises(m360.M360Error):
                m360.pack_m360(root / "a.m360", game_dir=game, compress="zlib", block_size=1000)


if __name__ == "__main__":
    unittest.main()
