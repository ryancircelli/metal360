# SPDX-License-Identifier: 0BSD
"""`metal360 push` against a real local HTTP receiver that mimics the iOS Wi-Fi server."""

import contextlib
import hashlib
import io
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

from metal360 import cli, push
from metal360.errors import Exit, Metal360Error

PIN = "123456"


class Receiver(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    store: dict
    lie_about_sha = False
    reject = None

    def log_message(self, *a):
        pass

    def _reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.headers.get("X-Metal360-Token") != PIN:
            return self._reply(401, {"error": "unauthorized"})
        files = [{"name": n, "bytes": len(d)} for n, d in self.store["files"].items()]
        self._reply(200, {"ok": True, "files": files})

    def do_PUT(self):
        if self.headers.get("X-Metal360-Token") != PIN:
            return self._reply(401, {"error": "unauthorized"})
        total, h, n, body = int(self.headers["Content-Length"]), hashlib.sha256(), 0, bytearray()
        while n < total:
            chunk = self.rfile.read(min(65536, total - n))
            h.update(chunk)
            n += len(chunk)
            body.extend(chunk)
        if self.reject:
            return self._reply(400, {"ok": False, "error": self.reject})
        name = self.path.removeprefix("/assets/")
        self.store["files"][name] = bytes(body)
        self.store["puts"] = self.store.get("puts", 0) + 1
        self._reply(200, {"ok": True, "filename": name, "bytes": n, "sha256": "0" * 64 if self.lie_about_sha else h.hexdigest()})


class PushTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, ignore_errors=True))
        self.store = {"files": {}}
        handler = type("H", (Receiver,), {"store": self.store, "lie_about_sha": False, "reject": None})
        self.handler = handler
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.addCleanup(self.srv.server_close)
        self.addCleanup(self.srv.shutdown)
        self.host = f"127.0.0.1:{self.srv.server_address[1]}"

    def archive(self, name="game.m360", size=3 * 1048576 + 5, magic=b"M360"):
        p = self.tmp / name
        p.write_bytes(magic + bytes((i * 7) % 251 for i in range(size)))
        return p

    def push(self, path, **kw):
        out = io.StringIO()
        kw.setdefault("host", self.host)
        kw.setdefault("pin", PIN)
        return push.push(path, out=out, **kw), out.getvalue()

    def test_streams_file_and_verifies_sha256(self):
        p = self.archive()
        result, out = self.push(p)
        self.assertTrue(result["ok"])
        self.assertEqual(self.store["files"]["game.m360"], p.read_bytes())
        self.assertEqual(result["sha256"], hashlib.sha256(p.read_bytes()).hexdigest())
        self.assertIn("MB/s", out)
        self.assertIn("ETA", out)
        self.assertIn("SHA-256 verified", out)

    def test_skips_same_size_file_unless_forced(self):
        p = self.archive()
        self.push(p)
        result, out = self.push(p)
        self.assertTrue(result.get("skipped"))
        self.assertIn("already on the iPhone", out)
        self.push(p, force=True)
        self.assertEqual(self.store["puts"], 2)

    def test_bad_magic_refused_before_any_request(self):
        with self.assertRaises(Metal360Error) as cm:
            self.push(self.archive(magic=b"NOPE"))
        self.assertEqual(cm.exception.code, Exit.INPUT_REFUSED)
        self.assertNotIn("puts", self.store)

    def test_wrong_extension_and_missing_file(self):
        p = self.archive("game.bin")
        with self.assertRaises(Metal360Error) as cm:
            self.push(p)
        self.assertEqual(cm.exception.code, Exit.USAGE)
        with self.assertRaises(Metal360Error):
            self.push(self.tmp / "nope.m360")

    def test_sha_mismatch_is_an_error(self):
        self.handler.lie_about_sha = True
        with self.assertRaises(Metal360Error) as cm:
            self.push(self.archive(size=1000))
        self.assertIn("does not match", cm.exception.message)
        self.assertEqual(cm.exception.code, Exit.INSTALL)

    def test_wrong_pin_explained(self):
        with self.assertRaises(Metal360Error) as cm:
            self.push(self.archive(size=100), pin="000000")
        self.assertIn("PIN", cm.exception.message)

    def test_phone_rejection_reported(self):
        self.handler.reject = "invalid_m360"
        with self.assertRaises(Metal360Error) as cm:
            self.push(self.archive(size=100))
        self.assertIn("not an M360 archive", cm.exception.message)

    def test_unreachable_host(self):
        self.srv.shutdown()
        self.srv.server_close()
        with self.assertRaises(Metal360Error) as cm:
            self.push(self.archive(size=100), timeout=2)
        self.assertEqual(cm.exception.code, Exit.PREREQUISITES)
        self.assertIn("Wi-Fi Local Diagnostics", cm.exception.message)

    def test_bad_host_string(self):
        with self.assertRaises(Metal360Error):
            push.parse_host("192.168.1.20")

    def test_discover_parses_dns_sd(self):
        browse = ("Timestamp     A/R    Flags  if Domain  Service Type  Instance Name\n"
                  "10:00:00.000  Add        3   6 local.  _metal360-diag._tcp.  Metal360-Ryans-iPhone\n")
        lookup = "Metal360-Ryans-iPhone._metal360-diag._tcp.local. can be reached at localhost.:8765 (interface 6)\n"
        with mock.patch.object(push, "_dns_sd", side_effect=[browse, lookup]):
            self.assertEqual(push.discover(), [("Metal360-Ryans-iPhone", "127.0.0.1", 8765)])

    def test_no_receiver_found_tells_user_what_to_enable(self):
        with mock.patch.object(push, "discover", return_value=[]):
            with self.assertRaises(Metal360Error) as cm:
                push.push(self.archive(size=10), pin=PIN, out=io.StringIO())
        self.assertIn("Wi-Fi Local Diagnostics", cm.exception.message)
        self.assertEqual(cm.exception.code, Exit.PREREQUISITES)

    def test_cli_push(self):
        p = self.archive(size=2048)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code = cli.main(["push", str(p), "--host", self.host, "--pin", PIN])
        self.assertEqual(code, 0)
        self.assertIn("game.m360", self.store["files"])


if __name__ == "__main__":
    unittest.main()
