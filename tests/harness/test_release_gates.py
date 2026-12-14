# SPDX-License-Identifier: 0BSD
"""No-game fixture for the release gates: pure checks plus a fake .app run end to end (no GPU, no game files)."""
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "harness"))
import release_gates as rg  # noqa: E402

SHA = "a" * 64


class PureChecks(unittest.TestCase):
    def test_build_record(self):
        good = {"sdk": "c94f5ebd", "metal360": "0.1.0", "packages": [{"name": "x.pkg", "sha256": SHA}]}
        self.assertEqual(rg.check_build_record(good), [])
        self.assertTrue(rg.check_build_record({**good, "unpinned_sdk": True}))
        self.assertTrue(rg.check_build_record({**good, "unoptimised": True}))
        self.assertTrue(rg.check_build_record({"sdk": "", "metal360": "0.1.0"}))
        self.assertTrue(rg.check_build_record({**good, "packages": [{"name": "x", "sha256": "short"}]}))

    def test_capture_digests(self):
        with tempfile.TemporaryDirectory() as d:
            a, b = Path(d, "a"), Path(d, "b")
            for p in (a, b):
                p.mkdir()
                (p / "f1.png").write_bytes(b"one")
                (p / "f2.png").write_bytes(b"two")
            da, db = rg.digest_captures(a), rg.digest_captures(b)
            self.assertEqual(rg.compare_digests(da, db), [])
            self.assertEqual(rg.combined_digest(da), rg.combined_digest(db))
            (b / "f2.png").write_bytes(b"TWO")
            self.assertEqual(rg.compare_digests(da, rg.digest_captures(b)), ["f2.png: frame differs"])
            (b / "f3.png").write_bytes(b"x")
            self.assertTrue(any("only in" in x for x in rg.compare_digests(da, rg.digest_captures(b))))

    def test_analysis(self):
        with tempfile.TemporaryDirectory() as d:
            a, b = Path(d, "a"), Path(d, "b")
            a.mkdir(); b.mkdir()
            ok = json.dumps({"status": "derived"})
            for p in (a, b):
                (p / "barriers.json").write_text(ok)
            self.assertEqual(rg.check_analysis(a, b), [])
            (b / "barriers.json").write_text(json.dumps({"status": "derived", "x": 1}))
            self.assertIn("differs", rg.check_analysis(a, b)[0])
            bad = json.dumps({"status": "underivable"})
            (a / "barriers.json").write_text(bad); (b / "barriers.json").write_text(bad)
            self.assertIn("not 'derived'", rg.check_analysis(a, b)[0])
            (a / "extra.json").write_text(ok)
            self.assertTrue(any("only one build" in x for x in rg.check_analysis(a, b)))
            self.assertTrue(rg.check_analysis(Path(d, "empty"), b))

    def test_dlc(self):
        rec = {"packages": [{"name": "map1.pkg", "kind": "dlc"}, {"name": "map2.pkg", "kind": "dlc"}]}
        self.assertEqual(rg.check_dlc(rec, "content: map1.pkg\ncontent: map2.pkg"), [])
        self.assertEqual(len(rg.check_dlc(rec, "content: map1.pkg")), 1)
        self.assertTrue(rg.check_dlc({"packages": []}, ""))

    def test_budget(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d, "s.json")
            f.write_text(json.dumps({"summary": {"ft_p99": 20.0}}))
            self.assertEqual(rg.frame_budget(f), [])
            f.write_text(json.dumps({"summary": {"ft_p99": 250.0}}))
            self.assertEqual(len(rg.frame_budget(f)), 1)
            self.assertEqual(len(rg.frame_budget(Path(d, "none.json"))), 1)


def fake_app(root: Path, body: str) -> Path:
    app = root / "Fake.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/Info.plist").write_text(
        '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>fake</string></dict></plist>')
    exe = app / "Contents/MacOS/fake"
    exe.write_text("#!/bin/bash\n" + body)
    exe.chmod(exe.stat().st_mode | stat.S_IXUSR)
    return app


@unittest.skipUnless((ROOT / "harness/boot_gate.py").is_file(), "boot_gate.py not present")
class EndToEnd(unittest.TestCase):
    def run_gates(self, body, *extra):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            app = fake_app(d, body)
            res = d / "results"
            rc = rg.main(["faketitle", "--app", str(app), "--results", str(res), "--no-runq", *extra])
            ev = list(res.rglob("evidence.txt"))
            return rc, ev[0].read_text() if ev else ""

    GOOD = f'cp "{ROOT}/harness/fixtures/perf_ok.tsv" "$REX_PERF_LOG"; trap "exit 0" TERM; sleep 100 & wait\n'

    @unittest.skipUnless(sys.platform == "darwin", "the boot gate runs games only on a macOS host")
    def test_boot_pass_writes_evidence(self):
        rc, ev = self.run_gates(self.GOOD, "--gates", "boot", "--route-boot", self.short_route())
        self.assertEqual(rc, 0, ev)
        self.assertRegex(ev, r"^faketitle boot pass [0-9a-f]{64} \d{8}-\d{6}$")

    def test_boot_crash_fails(self):
        rc, ev = self.run_gates(f'cp "{ROOT}/harness/fixtures/perf_ok.tsv" "$REX_PERF_LOG"; sleep 1; kill -SEGV $$\n',
                                "--gates", "boot", "--route-boot", self.short_route())
        self.assertEqual(rc, 1)
        self.assertIn("faketitle boot fail", ev)

    def test_skips_do_not_fail(self):
        rc, ev = self.run_gates(self.GOOD, "--gates", "gameplay,replay,derivation,dlc,build")
        self.assertEqual(rc, 0)
        self.assertEqual(ev.count(" skip "), 5)

    def short_route(self):
        p = Path(tempfile.mkdtemp()) / "t.route"
        p.write_text("duration_s = 3\n")
        return str(p)


if __name__ == "__main__":
    unittest.main()
