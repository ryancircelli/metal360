# SPDX-License-Identifier: 0BSD
"""Unit tests for manifest-driven gate metadata (#6) and the engine telemetry client."""
from __future__ import annotations

import json
import os
import socket
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

import gate
import telemetry
from metal360 import packages
from metal360.errors import Metal360Error


class ManifestDrivenGamesTest(unittest.TestCase):
    def test_bo2_resolves_plain_by_default_and_owner_identity(self):
        self.assertEqual(gate.GAMES["bo2"]["app"], "BO2 Plain.app")
        self.assertEqual(gate.GAMES["bo2"]["identities"]["owner"], "Call of Duty Black Ops II.app")
        self.assertIn("BO2 Zombies.app", gate.GAMES["bo2"]["alt_apps"])

        with tempfile.TemporaryDirectory() as tmp:
            launchers = Path(tmp)
            # Nothing installed yet: default resolves to BO2 Plain.app, owner to Call of Duty Black Ops II.app
            self.assertEqual(
                gate.installed_app("bo2", launchers_dir=tmp),
                str(launchers / "BO2 Plain.app"),
            )
            self.assertEqual(
                gate.installed_app("bo2", identity="owner", launchers_dir=tmp),
                str(launchers / "Call of Duty Black Ops II.app"),
            )
            # Legacy BO2 Zombies.app present on disk: falls back cleanly for both default and owner
            (launchers / "BO2 Zombies.app").mkdir()
            self.assertEqual(
                gate.installed_app("bo2", launchers_dir=tmp),
                str(launchers / "BO2 Zombies.app"),
            )
            self.assertEqual(
                gate.installed_app("bo2", identity="owner", launchers_dir=tmp),
                str(launchers / "BO2 Zombies.app"),
            )
            # Once BO2 Plain.app is installed, default prefers BO2 Plain.app while owner prefers owner identity
            (launchers / "BO2 Plain.app").mkdir()
            (launchers / "Call of Duty Black Ops II.app").mkdir()
            self.assertEqual(
                gate.installed_app("bo2", launchers_dir=tmp),
                str(launchers / "BO2 Plain.app"),
            )
            self.assertEqual(
                gate.installed_app("bo2", identity="owner", launchers_dir=tmp),
                str(launchers / "Call of Duty Black Ops II.app"),
            )

    def test_new_game_package_discovered_without_editing_gate_py(self):
        with tempfile.TemporaryDirectory() as tmp:
            pkg_dir = Path(tmp) / "pgr4"
            pkg_dir.mkdir()
            (pkg_dir / "metal360-package.toml").write_text(
                'schema = 1\n'
                '[package]\n'
                'id = "pgr4"\n'
                'name = "Project Gotham Racing 4"\n'
                'version = "0.1.0"\n'
                'core_api = ">=2,<3"\n'
                'licence = "0BSD"\n'
                '[title]\n'
                'title_ids = ["4D5307F9"]\n'
                'accepted_executables = [{ sha256 = "' + ("a" * 64) + '" }]\n'
                '[app]\n'
                'bundle_name = "PGR4"\n'
                'support_name = "pgr4-360"\n'
                '[test]\n'
                'drive = "pgr4-drive"\n'
                'scene_s = 190\n'
                'settle_s = 50\n'
                'guide_after = "[ui] ready"\n'
                'legacy_apps = ["PGR4 Legacy.app"]\n',
                encoding="utf-8",
            )
            loaded = gate.load_games(packages_dir=tmp, fallback={})
            self.assertIn("pgr4", loaded)
            entry = loaded["pgr4"]
            self.assertEqual(entry["app"], "PGR4.app")
            self.assertEqual(entry["drive"], "pgr4-drive")
            self.assertEqual(entry["scene_s"], 190)
            self.assertEqual(entry["settle_s"], 50)
            self.assertEqual(entry["seed"], "pgr4-360")
            self.assertEqual(entry["guide_after"], "[ui] ready")
            self.assertEqual(entry["alt_apps"], ["PGR4 Legacy.app"])

    def test_manifest_test_section_validation(self):
        base = {
            "schema": 1,
            "package": {"id": "pgr4", "name": "PGR4", "version": "0.1.0", "core_api": ">=2,<3", "licence": "0BSD"},
            "title": {"title_ids": ["4D5307F9"], "accepted_executables": [{"sha256": "a" * 64}]},
            "test": {"drive": "pgr4-drive", "scene_s": 120, "legacy_apps": ["PGR4.app"]},
        }
        m = packages.validate_manifest(base)
        self.assertEqual(m.test["drive"], "pgr4-drive")

        for bad_test in (
            {"scene_s": 0},
            {"settle_s": -5},
            {"scene_s": True},
            {"legacy_apps": ["not-an-app"]},
            {"legacy_apps": ["dir/Escape.app"]},
            {"unknown_key": "x"},
        ):
            bad = {**base, "test": bad_test}
            with self.subTest(bad_test=bad_test), self.assertRaises(Metal360Error):
                packages.validate_manifest(bad)


class _UnixMockServer:
    """Minimal AF_UNIX line-oriented mock engine control server for unit tests."""

    def __init__(self, path: Path, handler):
        self.path = path
        self.handler = handler
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(str(path))
        self._sock.listen(8)
        self._sock.settimeout(0.1)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                data = conn.recv(4096).decode("utf-8", errors="replace").strip()
                reply = self.handler(data)
                if reply is not None:
                    conn.sendall((reply + "\n").encode("utf-8"))

    def close(self):
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=1.0)


class TelemetryClientTest(unittest.TestCase):
    def test_unix_socket_json_telemetry_and_waits(self):
        state = {"frames": 10, "fps": 59.8, "fov": 65.0, "in_match": 0}

        def handle(cmd: str) -> str:
            if cmd == "ping":
                return "ok"
            if cmd == "telemetry":
                state["frames"] += 5
                return json.dumps({
                    "ok": True,
                    "frames": state["frames"],
                    "fps": state["fps"],
                    "guest": {"fov": state["fov"], "in_match": state["in_match"]},
                })
            if cmd == "guest get fov":
                return json.dumps({"ok": True, "value": state["fov"]})
            if cmd == "guest get in_match":
                state["in_match"] += 1
                return f"ok in_match={state['in_match']}"
            return "err unknown command"

        with tempfile.TemporaryDirectory() as tmp:
            sock_path = Path(tmp) / "control.sock"
            srv = _UnixMockServer(sock_path, handle)
            self.addCleanup(srv.close)

            client = telemetry.TelemetryClient(sock_path, timeout=2.0)
            self.assertTrue(client.ping())
            self.assertEqual(client.frame_count(), 15)
            self.assertAlmostEqual(client.fps(), 59.8)
            self.assertAlmostEqual(client.guest_var("fov"), 65.0)

            snap = client.wait_frames(10, timeout=2.0, poll_s=0.01)
            self.assertGreaterEqual(snap.frames, 30)

            val = client.wait_guest_var("in_match", lambda v: v >= 3, timeout=2.0, poll_s=0.01)
            self.assertEqual(val, 3)

    def test_kv_line_protocol_and_state_fallback(self):
        def handle(cmd: str) -> str:
            if cmd == "telemetry":
                return "err unknown"
            if cmd == "state":
                return "ok frames=420 fps=60.0 guest.map_loaded=1 guest.fov=90.5"
            if cmd.startswith("guest get "):
                return "err unsupported"
            return "err unknown"

        with tempfile.TemporaryDirectory() as tmp:
            sock_path = Path(tmp) / "ctl.sock"
            srv = _UnixMockServer(sock_path, handle)
            self.addCleanup(srv.close)

            client = telemetry.TelemetryClient.from_socket(sock_path, timeout=2.0)
            snap = client.snapshot()
            self.assertEqual(snap.frames, 420)
            self.assertAlmostEqual(snap.fps, 60.0)
            self.assertEqual(snap.guest["map_loaded"], 1)
            # Falls back to snapshot guest dict when `guest get` is unsupported
            self.assertAlmostEqual(client.guest_var("fov"), 90.5)

    def test_control_dir_transport(self):
        with tempfile.TemporaryDirectory() as tmp:
            ctl_dir = Path(tmp)
            stop = threading.Event()

            def responder():
                while not stop.is_set():
                    for req in ctl_dir.glob("*.req"):
                        cmd = req.read_text(encoding="utf-8").strip()
                        req.unlink(missing_ok=True)
                        reply = req.with_suffix(".reply")
                        if cmd == "telemetry":
                            reply.write_text("ok frames=99 fps=58.5\n", encoding="utf-8")
                        elif cmd == "guest get bots":
                            reply.write_text("ok 4\n", encoding="utf-8")
                        else:
                            reply.write_text("ok\n", encoding="utf-8")
                    stop.wait(0.01)

            t = threading.Thread(target=responder, daemon=True)
            t.start()
            self.addCleanup(lambda: (stop.set(), t.join(timeout=1.0)))

            client = telemetry.TelemetryClient.from_control_dir(ctl_dir, timeout=2.0)
            self.assertTrue(client.ping())
            self.assertEqual(client.frame_count(), 99)
            self.assertEqual(client.guest_var("bots"), 4)

    def test_errors_on_missing_socket_and_bad_replies(self):
        client = telemetry.TelemetryClient.from_socket("/nonexistent/metal360-test.sock", timeout=0.2)
        self.assertFalse(client.ping())
        with self.assertRaises(telemetry.TelemetryError):
            client.snapshot()
        with self.assertRaises(telemetry.TelemetryError):
            telemetry.parse_telemetry_reply("err failed")
        with self.assertRaises(telemetry.TelemetryError):
            telemetry.parse_guest_var_reply("err not found", "fov")


if __name__ == "__main__":
    unittest.main()
