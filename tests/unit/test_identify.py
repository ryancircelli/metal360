# SPDX-License-Identifier: 0BSD
"""identify, layout (DLC / title update) and build stages 1-5, on synthetic input."""

import argparse
import contextlib
import hashlib
import io
import json
import os
import struct
import tempfile
import unittest
from pathlib import Path

from metal360 import build, cli, identify, layout
from metal360.errors import Exit, Metal360Error
from tests.fixtures.formats import synth

ROOT = Path(__file__).resolve().parents[2]
TID = 0x415608C3


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = cli.main(list(argv))
    return code, out.getvalue(), err.getvalue()


class Base(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.tmp = Path(d.name)

    def folder(self, tid=TID, name="game"):
        g = self.tmp / name
        (g / "media").mkdir(parents=True)
        (g / "Default.XEX").write_bytes(synth.make_xex(tid))
        (g / "media" / "a.ff").write_bytes(b"data")
        return g

    def iso(self, tid=TID, name="g.iso"):
        p = self.tmp / name
        p.write_bytes(synth.make_xiso({"default.xex": synth.make_xex(tid), "media/a.ff": b"data"}))
        return p

    def pkg(self, name, **kw):
        p = self.tmp / "pk" / name
        p.parent.mkdir(exist_ok=True)
        kw.setdefault("title_id", TID)
        p.write_bytes(synth.make_stfs(kw.pop("files", {"f.bin": b"x" * 5000}), **kw))
        return p


class BuildOrderTests(Base):
    def test_unavailable_tools_fail_before_data_layout(self):
        work = self.tmp / "work"
        old_checks, old_cache = build.doctor.run_checks, os.environ.get("METAL360_CACHE")
        build.doctor.run_checks = lambda **kw: []
        from metal360.pipeline import stages
        old_tools = stages.ensure_tools

        def no_tools(*a, **kw):  # no network in unit tests: stand in for an unreachable SDK
            raise Metal360Error("Pinned rexglue-sdk could not be fetched; pass --sdk-dir.", Exit.DEPENDENCY)
        stages.ensure_tools = no_tools
        os.environ["METAL360_CACHE"] = str(self.tmp / "cache")
        os.environ.pop("METAL360_SDK_DIR", None)
        try:
            code, _, err = run("build", str(self.folder(0x12345678)), "--generic", "--work", str(work))
        finally:
            build.doctor.run_checks = old_checks
            stages.ensure_tools = old_tools
            if old_cache is None:
                os.environ.pop("METAL360_CACHE", None)
            else:
                os.environ["METAL360_CACHE"] = old_cache
        self.assertEqual(code, Exit.DEPENDENCY)
        self.assertIn("--sdk-dir", err)
        self.assertFalse((work / "data").exists())


class IdentifyTests(Base):
    def test_folder_and_image_give_same_identity(self):
        a = identify.read_identity(self.folder())
        b = identify.read_identity(self.iso())
        self.assertEqual((a.title_id, a.executable_sha256), (b.title_id, b.executable_sha256))
        self.assertEqual((a.kind, b.kind), ("folder", "image"))

    def test_cli_prints_package_and_level(self):
        code, out, _ = run("identify", str(self.iso()))
        self.assertEqual(code, 0)
        self.assertIn("415608C3", out)
        self.assertIn("Call of Duty: Black Ops II", out)
        self.assertIn("bo2", out)

    def test_unknown_title_names_generic(self):
        code, out, _ = run("identify", str(self.folder(0x12345678)))
        self.assertEqual(code, 0)
        self.assertIn("--generic", out)

    def test_refusals_are_one_sentence_exit_4(self):
        empty = self.tmp / "empty"
        empty.mkdir()
        junk = self.tmp / "junk.iso"
        junk.write_bytes(b"\0" * 300000)
        for path in (self.tmp / "missing", empty, junk):
            code, _, err = run("identify", str(path))
            self.assertEqual(code, Exit.INPUT_REFUSED, path)
            self.assertEqual(err.count("\n"), 1)

    def test_image_without_executable_refused(self):
        p = self.tmp / "n.iso"
        p.write_bytes(synth.make_xiso({"readme.txt": b"hi"}))
        code, _, err = run("identify", str(p))
        self.assertEqual(code, Exit.INPUT_REFUSED)
        self.assertIn("default.xex", err)


class SelectionTests(Base):
    def test_dlc_folder_and_mismatches(self):
        self.pkg("good1")
        self.pkg("good2", files={"g.bin": b"y" * 100})
        self.pkg("other", title_id=0x11111111)
        self.pkg("tu", content_type=0xB0000)
        (self.tmp / "pk" / "notes.txt").write_text("not a package")
        sel = layout.select_packages(f"{TID:08X}",
                                     [self.tmp / "pk"], [], strict=False)
        self.assertEqual(len(sel.dlc), 2)
        self.assertTrue(any("other is DLC for title 11111111" in n for n in sel.notes))
        self.assertTrue(any("tu is a title update" in n for n in sel.notes))

    def test_strict_refuses_any_skip(self):
        self.pkg("other", title_id=0x11111111)
        with self.assertRaises(Metal360Error) as cm:
            layout.select_packages(f"{TID:08X}", [self.tmp / "pk" / "other"], [], strict=True)
        self.assertEqual(cm.exception.code, Exit.INPUT_REFUSED)

    def test_explicit_non_stfs_refused(self):
        f = self.tmp / "x.bin"
        f.write_bytes(b"nope" * 100)
        with self.assertRaises(Metal360Error):
            layout.select_packages(f"{TID:08X}", [f], [], strict=False)

    def test_highest_update_wins_rest_reported(self):
        a = self.pkg("tu1", content_type=0xB0000, version=3)
        b = self.pkg("tu2", content_type=0xB0000, version=7, files={"u.ff": b"u"})
        sel = layout.select_packages(f"{TID:08X}", [], [a, b], strict=False)
        self.assertEqual(sel.title_update.version, 7)
        self.assertTrue(any("tu1" in n and "older" in n for n in sel.notes))

    def test_duplicate_dlc_skipped(self):
        a = self.pkg("one")
        b = self.pkg("two")  # identical bytes
        sel = layout.select_packages(f"{TID:08X}", [a, b], [], strict=False)
        self.assertEqual(len(sel.dlc), 1)


class LayoutTests(Base):
    def ident(self, source):
        return identify.read_identity(source)

    def test_lay_out_folder_dlc_and_update(self):
        game = self.folder()
        dlc = self.pkg("dlcpack")
        tu = self.pkg("update", content_type=0xB0000,
                      files={"patch.ff": b"P" * 6000, "sub/q.ff": b"Q", "default.xexp": b"XEX2patch"})
        ident = self.ident(game)
        sel = layout.select_packages(ident.title_id, [dlc], [tu], False)
        work = self.tmp / "work"
        work.mkdir()
        rec = layout.lay_out(ident, sel, work)
        data = work / "data"
        self.assertEqual((data / "game" / "media" / "a.ff").read_bytes(), b"data")
        tid = ident.title_id
        placed = data / "content" / "0000000000000000" / tid / "00000002" / "dlcpack"
        self.assertEqual((placed / "f.bin").read_bytes(), b"x" * 5000)  # unpacked: the SDK lists folders
        header = (data / "content" / "0000000000000000" / tid / "Headers" / "00000002" / "dlcpack.header").read_bytes()
        self.assertEqual(struct.unpack_from(">II", header, 0), (1, 2))
        self.assertEqual(header[0x108:0x108 + 7], b"dlcpack")
        self.assertEqual(struct.unpack_from(">QI", header, 0x138), (0, int(tid, 16)))
        self.assertEqual((data / "update" / "patch.ff").read_bytes(), b"P" * 6000)
        self.assertEqual((data / "update" / "sub" / "q.ff").read_bytes(), b"Q")
        self.assertEqual((data / "game" / "default.xexp").read_bytes(), b"XEX2patch")  # beside default.xex
        self.assertEqual(len(rec["dlc"]), 1)
        self.assertEqual(rec["title_update"]["version"], 1)
        # inputs untouched, not hard-linked
        self.assertEqual(os.stat(game / "media" / "a.ff").st_nlink, 1)
        # unchanged second run is skipped
        again = layout.lay_out(ident, sel, work)
        self.assertTrue(again["skipped"])

    def test_lay_out_from_image(self):
        ident = self.ident(self.iso())
        sel = layout.Selection()
        work = self.tmp / "w2"
        work.mkdir()
        layout.lay_out(ident, sel, work)
        self.assertEqual((work / "data" / "game" / "media" / "a.ff").read_bytes(), b"data")
        self.assertTrue((work / "data" / "game" / "default.xex").is_file())

    def test_changed_dlc_relays_out(self):
        game = self.folder()
        ident = self.ident(game)
        work = self.tmp / "w3"
        work.mkdir()
        layout.lay_out(ident, layout.Selection(), work)
        dlc = self.pkg("p")
        sel = layout.select_packages(ident.title_id, [dlc], [], False)
        rec = layout.lay_out(ident, sel, work)
        self.assertFalse(rec["skipped"])
        self.assertEqual(len(rec["dlc"]), 1)

    def test_bad_title_update_refused_cleanly(self):
        game = self.folder()
        ident = self.ident(game)
        tu = self.pkg("bad", content_type=0xB0000)
        tu.write_bytes(tu.read_bytes()[:0xA000 + 100])
        sel = layout.select_packages(ident.title_id, [], [tu], False)
        work = self.tmp / "w4"
        work.mkdir()
        with self.assertRaises(Metal360Error) as cm:
            layout.lay_out(ident, sel, work)
        self.assertEqual(cm.exception.code, Exit.INPUT_REFUSED)
        self.assertFalse((work / "data").exists())
        self.assertFalse((work / "data.tmp").exists())


class BuildTests(Base):
    def test_dry_run_prints_plan_and_builds_nothing(self):
        work = self.tmp / "dw"
        code, out, _ = run("build", str(self.iso()), "--generic", "--dry-run", "--work", str(work))
        self.assertEqual(code, 0)
        self.assertIn("Plan: package generic", out)
        self.assertFalse(work.exists())

    def test_dry_run_checks_in_repo_bo2_manifest_executable_hash(self):
        work = self.tmp / "dw_bo2"
        code, _, err = run("build", str(self.iso()), "--dry-run", "--work", str(work))
        self.assertEqual(code, Exit.INPUT_REFUSED)
        self.assertIn("bo2 package", err)
        self.assertFalse(work.exists())

    def test_dry_run_selects_named_package_identity_without_changing_default(self):
        game = self.folder()
        xex_hash = hashlib.sha256((game / "Default.XEX").read_bytes()).hexdigest()
        pkg = self.tmp / "plain-package"
        pkg.mkdir()
        manifest = pkg / "metal360-package.toml"
        manifest.write_text(f'''schema = 1
[package]
id = "plain"
name = "Plain"
version = "1.0.0"
core_api = ">=2,<3"
licence = "0BSD"
[title]
title_ids = ["{TID:08X}"]
executable = "default.xex"
[[title.accepted_executables]]
sha256 = "{xex_hash}"
[app]
bundle_name = "Plain"
bundle_id = "io.example.plain"
support_name = "plain"
[app.identities.owner]
bundle_name = "Owner App"
bundle_id = "io.example.owner"
support_name = "owner-app"
''')
        code, out, err = run("build", str(game), "--package", str(manifest), "--dry-run")
        self.assertEqual(code, 0, err)
        self.assertIn("App identity: Plain; bundle id io.example.plain; support folder plain", out)
        code, out, err = run("build", str(game), "--package", str(manifest), "--identity", "owner", "--dry-run")
        self.assertEqual(code, 0, err)
        self.assertIn("App identity: Owner App; bundle id io.example.owner; support folder owner-app", out)

    def test_no_package_needs_generic(self):
        game = self.folder(0x12345678)
        code, _, err = run("build", str(game), "--dry-run", "--work", str(self.tmp / "w"))
        self.assertEqual(code, Exit.INPUT_REFUSED)
        self.assertIn("--generic", err)
        code, out, _ = run("build", str(game), "--dry-run", "--generic", "--work", str(self.tmp / "w"))
        self.assertEqual(code, 0)
        self.assertIn("generic", out)

    def test_unknown_package_and_dlc_missing(self):
        game = self.folder()
        code, _, err = run("build", str(game), "--dry-run", "--package", "nope")
        self.assertEqual(code, Exit.USAGE)
        code, _, err = run("build", str(game), "--dry-run", "--dlc", str(self.tmp / "missing"))
        self.assertEqual(code, Exit.INPUT_REFUSED)

    def test_executable_hash_checked_against_manifest(self):
        pkgdir = self.tmp / "pkg"
        pkgdir.mkdir()
        (pkgdir / "metal360-package.toml").write_text(f'''schema = 1
[package]
id = "t"
name = "T"
version = "1.0.0"
core_api = ">=2,<3"
licence = "0BSD"
[title]
title_ids = ["{TID:08X}"]
executable = "default.xex"
[[title.accepted_executables]]
sha256 = "{'a' * 64}"
label = "retail"
''')
        game = self.folder()
        code, _, err = run("build", str(game), "--dry-run", "--package", str(pkgdir))
        self.assertEqual(code, Exit.INPUT_REFUSED, err)
        self.assertIn("is not a version the t package knows", err)
        self.assertIn("retail", err)


if __name__ == "__main__":
    unittest.main()
