# SPDX-License-Identifier: 0BSD
"""Content-safety scanner rules. Every forbidden pattern is built in memory;
no forbidden bytes are ever written into the repository."""

import hashlib
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("scan", ROOT / "tools" / "safety" / "scan.py")
scan = importlib.util.module_from_spec(spec)
sys.modules["scan"] = scan
spec.loader.exec_module(scan)

EMPTY = scan.Config(frozenset(), frozenset(), [])
SPDX = "# SPDX-License-Identifier: 0BSD\n"


def rules(path, data, cfg=EMPTY, size=None):
    return sorted({f.rule for f in scan.scan_blob(path, data, cfg, size)})


class MagicTests(unittest.TestCase):
    def test_xex(self):
        self.assertIn("S001", rules("a/thing.dat", b"XE" + b"X2" + bytes(60)))

    def test_stfs(self):
        for magic in (b"CO" + b"N ", b"LI" + b"VE", b"PI" + b"RS"):
            self.assertIn("S002", rules("dlc", magic + bytes(60)))

    def test_disc_image(self):
        data = bytearray(scan.DISC_SECTOR + 64)
        data[scan.DISC_SECTOR:scan.DISC_SECTOR + 20] = b"MICROSOFT*" + b"XBOX*MEDIA"
        self.assertIn("S003", rules("game.img", bytes(data)))

    def test_pe(self):
        data = bytearray(0x100)
        data[0:2] = b"MZ"
        data[0x3C:0x40] = (0x80).to_bytes(4, "little")
        data[0x80:0x84] = b"PE\0\0"
        self.assertIn("S004", rules("tool.dat", bytes(data)))

    def test_mz_text_is_not_pe(self):
        self.assertNotIn("S004", rules("notes.txt", b"MZ is a postcode prefix" + b" " * 80))


class NameTests(unittest.TestCase):
    def test_blocked_extensions(self):
        for name in ("default.xex", "game.iso", "dump.bin", "x.stfs", "a.XEX"):
            self.assertIn("S005", rules(name, b"x"), name)

    def test_generated_names(self):
        for name in ("games/x/gaps.toml", "out/ppc_recomp.12.cpp", "build/generated/default/a.h"):
            self.assertIn("S005", rules(name, b"x"), name)

    def test_ordinary_names_pass(self):
        self.assertEqual(rules("docs/readme.md", b"hello\n"), [])


class KeyTests(unittest.TestCase):
    def setUp(self):
        self.key = os.urandom(16)
        self.cfg = scan.Config(frozenset({hashlib.sha256(self.key).hexdigest()}), frozenset(), [])

    def test_raw_bytes(self):
        self.assertIn("S006", rules("blob.dat", b"\1\2" + self.key + b"\3", self.cfg))

    def test_c_array(self):
        arr = ", ".join(f"0x{b:02X}" for b in self.key)
        text = f"static const unsigned char k[16] = {{{arr}}};\n"
        self.assertIn("S006", rules("k.txt", text.encode(), self.cfg))

    def test_hex_string(self):
        self.assertIn("S006", rules("k.txt", f"value {self.key.hex()} end\n".encode(), self.cfg))

    def test_hex_near_key_word_without_hash_list(self):
        self.assertIn("S006", rules("cfg.txt", f"aes = {os.urandom(16).hex()}\n".encode()))

    def test_commit_sha_near_key_word_is_fine(self):
        line = f"key commit = {os.urandom(20).hex()}\n"
        self.assertNotIn("S006", rules("pins.txt", line.encode()))

    def test_shipped_hash_list_loads(self):
        cfg = scan.load_config(ROOT / "tools/safety/key-hashes.sha256", ROOT / "x", ROOT / "x")
        self.assertTrue(all(len(h) == 64 for h in cfg.key_hashes))
        self.assertGreaterEqual(len(cfg.key_hashes), 1)


class SizeAndGeneratedTests(unittest.TestCase):
    def test_large_binary(self):
        self.assertIn("S007", rules("big.dat", b"\0\1" * 10, size=scan.MAX_BYTES + 1))

    def test_large_text(self):
        self.assertIn("S007", rules("big.txt", b"a" * 10, size=scan.MAX_BYTES + 1))

    def test_generated_macro(self):
        src = SPDX.replace("#", "//") + "PPC_" + "FUNC_IMPL(__imp" + "__sub_82000000) {\n"
        self.assertIn("S008", rules("x.cpp", src.encode()))

    def test_disassembly_listing(self):
        self.assertIn("S008", rules("notes.txt", ("  8200" + "1234:  7c08" + "02a6  mf" + "lr r0\n").encode()))

    def test_many_sub_symbols(self):
        body = " ".join(f"sub_8{i:07X}" for i in range(scan.SUB_LIMIT + 1))
        self.assertIn("S008", rules("list.txt", body.encode()))

    def test_few_sub_symbols_fine(self):
        self.assertNotIn("S008", rules("notes.md", b"the hang is in sub_8310C340\n"))


class AssetTests(unittest.TestCase):
    def test_known_asset_hash(self):
        data = os.urandom(64)
        cfg = scan.Config(frozenset(), frozenset({hashlib.sha256(data).hexdigest()}), [])
        self.assertIn("S009", rules("docs/whatever.dat", data, cfg))

    def test_media_outside_docs(self):
        self.assertIn("S009", rules("src/icon.png", b"\x89PNG"))

    def test_media_in_docs_ok(self):
        self.assertNotIn("S009", rules("docs/diagram.png", b"\x89PNG"))


class SpdxTests(unittest.TestCase):
    def test_missing(self):
        self.assertIn("S010", rules("src/a.py", b"print(1)\n"))

    def test_allowed(self):
        self.assertEqual(rules("src/a.py", (SPDX + "print(1)\n").encode()), [])

    def test_gpl_refused(self):
        self.assertIn("S010", rules("src/a.cpp", b"// SPDX-License-Identifier: GPL-3.0-only\n"))

    def test_dual_with_gpl_refused(self):
        self.assertIn("S010", rules("src/a.h", b"// SPDX-License-Identifier: MIT OR GPL-2.0-only\n"))

    def test_data_files_exempt(self):
        self.assertEqual(rules("compat/x.toml", b"schema = 1\n"), [])


class AllowListTests(unittest.TestCase):
    def test_allow_entry_matches_exact_version(self):
        data = b"payload"
        sha = hashlib.sha256(data).hexdigest()
        cfg = scan.Config(frozenset(), frozenset(), [{"path": "tests/fixtures/a.bin", "rule": "S005", "sha256": sha}])
        self.assertEqual(rules("tests/fixtures/a.bin", data, cfg), [])
        self.assertIn("S005", rules("tests/fixtures/a.bin", data + b"!", cfg))


class CliTests(unittest.TestCase):
    def run_scan(self, *args, cwd):
        return subprocess.run([sys.executable, str(ROOT / "tools/safety/scan.py"), *args],
                              cwd=cwd, capture_output=True, text=True)

    def test_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "ok.md").write_text("fine\n")
            Path(d, "bad.xex").write_bytes(b"x")
            self.assertEqual(self.run_scan("--root", d, "ok.md", cwd=d).returncode, 0)
            r = self.run_scan("--root", d, "bad.xex", cwd=d)
            self.assertEqual(r.returncode, 1)
            self.assertIn("bad.xex:S005:", r.stdout)
            self.assertEqual(self.run_scan(cwd=d).returncode, 2)

    def test_packages_dir_is_refused_by_all(self):
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "init", "-q", d], check=True)
            Path(d, "ok.md").write_text("fine\n")
            subprocess.run(["git", "-C", d, "add", "."], check=True)
            self.assertEqual(self.run_scan("--all", "--root", d, cwd=d).returncode, 0)
            Path(d, "packages", "demo").mkdir(parents=True)
            r = self.run_scan("--all", "--root", d, cwd=d)
            self.assertEqual(r.returncode, 1)
            self.assertIn("packages:S016:", r.stdout)
            self.assertIn("fix the bug in src/metal360", r.stdout)

    def test_history_mode(self):
        with tempfile.TemporaryDirectory() as d:
            git = ["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
            subprocess.run(["git", "init", "-q", d], check=True)
            Path(d, "a.md").write_text("one\n")
            subprocess.run(git + ["add", "."], check=True)
            subprocess.run(git + ["commit", "-qm", "one"], check=True)
            Path(d, "game.xex").write_bytes(b"x")
            subprocess.run(git + ["add", "."], check=True)
            subprocess.run(git + ["commit", "-qm", "two"], check=True)
            Path(d, "game.xex").unlink()
            subprocess.run(git + ["commit", "-qam", "three"], check=True)
            r = self.run_scan("--root", d, "--history", "HEAD~2..HEAD", cwd=d)
            self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
            self.assertIn("game.xex@", r.stdout)


class PublicHygieneTests(unittest.TestCase):
    """S011-S015. Offending strings are assembled here so this file never matches its own rules."""

    HOME = "/Us" + "ers/" + "ryanc"
    TMP = "/tm" + "p/bo" + "2"

    def test_personal_paths(self):
        self.assertIn("S011", rules("scripts/run.sh", f"cd {self.HOME}/dev\n".encode()))
        self.assertIn("S011", rules("scripts/run.sh", f'OUT="${{1:-{self.TMP}/out}}"\n'.encode()))
        self.assertIn("S011", rules("docs/a.md", f"see {self.HOME}/x\n".encode()))

    def test_personal_paths_no_false_positives(self):
        for line in (b"/Users/x/.local/bin", b"/Users/runner/work", b"/tmp/bo2zm", b"/var/tmp/bo2/x", b"/tmp/other"):
            self.assertNotIn("S011", rules("scripts/run.sh", line + b"\n"), line)
        self.assertNotIn("S011", rules("tests/unit/test_x.py", f"{self.HOME}/x\n".encode()))
        self.assertNotIn("S011", rules("tools/dev/test_sim.py", f"{self.TMP}/x\n".encode()))

    def test_tailnet_and_email(self):
        self.assertIn("S012", rules("a.toml", b"host = 'box.tail1234.ts" + b".net'\n"))
        self.assertNotIn("S012", rules("a.toml", b"https://example.com/ts-net\n"))
        self.assertIn("S013", rules("a.md", b"mail me: someone@gmail" + b".com\n"))
        self.assertNotIn("S013", rules("a.md", b"1234+name@users.noreply.github.com\n"))

    def test_signing_files_and_team_ids(self):
        for ext in (".mobileprovision", ".p12", ".cer", ".pem", ".key"):
            self.assertIn("S014", rules("apps/x/sign" + ext, b"x"), ext)
        self.assertIn("S014", rules("a.xcconfig", b"DEVELOPMENT_TEAM = AB12" + b"CD34EF\n"))
        self.assertIn("S014", rules("a.plist", b"<key>TeamIdentifier</key><string>AB12CD34EF</string>\n"))
        self.assertNotIn("S014", rules("a.xcconfig", b"DEVELOPMENT_TEAM = $(TEAM_ID)\n"))
        self.assertNotIn("S014", rules("a.sh", b"team_id = ABCDEFGHIJ\n"))  # no digit: not an ID

    def test_private_repo_ref(self):
        self.assertIn("S015", rules("deps/p.toml", b'repo = "https://github.com/me/thing-pri' + b'vate.git"\n'))
        self.assertNotIn("S015", rules("deps/p.toml", b'repo = "https://github.com/me/thing.git"\n'))

    def test_safety_dir_exempt(self):
        self.assertNotIn("S011", rules("tools/safety/x.py", f"{self.HOME}\n".encode()))

    def test_allow_pins_file_version(self):
        data = f"cd {self.HOME}\n".encode()
        cfg = scan.Config(frozenset(), frozenset(), [
            {"path": "a.md", "rule": "S011", "sha256": hashlib.sha256(data).hexdigest()}])
        self.assertEqual(rules("a.md", data, cfg), [])
        self.assertIn("S011", rules("a.md", data + b"#\n", cfg))


class RepoIsCleanTest(unittest.TestCase):
    """The repository itself passes its own scanner."""

    def test_repo_clean(self):
        if not (ROOT / ".git").exists():
            self.skipTest("not a git checkout")
        r = subprocess.run([sys.executable, str(ROOT / "tools/safety/scan.py"), "--all", "--root", str(ROOT)],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
