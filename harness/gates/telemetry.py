# SPDX-License-Identifier: 0BSD
"""Engine telemetry client for harness gates.

Reads frame count, FPS, and guest-variable values directly over the engine's
control socket (AF_UNIX stream socket) or file-based test-control directory
(REX_METAL_TEST_CONTROL_DIR), eliminating brittle OCR waits for state and
performance checks.
"""
from __future__ import annotations

import json
import os
import re
import socket
import stat
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable


class TelemetryError(RuntimeError):
    """Raised when the engine control channel cannot be reached or returns an error."""


@dataclass(frozen=True)
class TelemetrySnapshot:
    frames: int | None
    fps: float | None
    guest: dict[str, Any] = field(default_factory=dict)
    raw: str = ""
    timestamp: float = field(default_factory=time.monotonic)


_KV_RE = re.compile(r'([A-Za-z0-9_.-]+)=("[^"]*"|\S+)')


def _coerce_scalar(raw: str) -> Any:
    text = raw.strip()
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        return text[1:-1]
    low = text.lower()
    if low == "true":
        return True
    if low == "false":
        return False
    if re.fullmatch(r"[+-]?0x[0-9a-fA-F]+", text):
        return int(text, 16)
    if re.fullmatch(r"[+-]?\d+", text):
        return int(text)
    try:
        return float(text)
    except ValueError:
        return text


def parse_telemetry_reply(reply: str) -> TelemetrySnapshot:
    """Parse a JSON or key=value telemetry reply from the engine control channel."""
    text = reply.strip()
    if not text:
        raise TelemetryError("Empty reply from engine control channel.")
    if text.startswith("err") or text.startswith("error"):
        raise TelemetryError(f"Engine control channel returned error: {text}")

    # JSON form: {"ok": true, "frames": 120, "fps": 59.9, "guest": {"fov": 90.0}}
    if text.startswith("{"):
        try:
            obj = json.loads(text)
        except json.JSONDecodeError as exc:
            raise TelemetryError(f"Malformed JSON telemetry reply: {exc}") from exc
        if not isinstance(obj, dict):
            raise TelemetryError("Telemetry JSON reply must be an object.")
        if obj.get("ok") is False or "error" in obj:
            raise TelemetryError(f"Engine telemetry error: {obj.get('error', text)}")
        frames_val = obj.get("frames", obj.get("frame_count"))
        fps_val = obj.get("fps")
        guest_raw = obj.get("guest")
        guest = dict(guest_raw) if isinstance(guest_raw, dict) else {}
        return TelemetrySnapshot(
            frames=int(frames_val) if frames_val is not None else None,
            fps=float(fps_val) if fps_val is not None else None,
            guest=guest,
            raw=text,
        )

    # Line key=value form: "ok frames=120 fps=59.8 guest.fov=90.0"
    frames: int | None = None
    fps: float | None = None
    guest: dict[str, Any] = {}
    for key, val in _KV_RE.findall(text):
        parsed = _coerce_scalar(val)
        if key in ("frames", "frame_count"):
            frames = int(parsed)
        elif key == "fps":
            fps = float(parsed)
        elif key.startswith("guest."):
            guest[key[6:]] = parsed
    if frames is None and fps is None and not guest and not text.startswith("ok"):
        raise TelemetryError(f"Unrecognized telemetry reply: {text}")
    return TelemetrySnapshot(frames=frames, fps=fps, guest=guest, raw=text)


def parse_guest_var_reply(reply: str, name: str) -> Any:
    """Parse a reply to `guest get <name>` (JSON or `ok <value>` / `ok <name>=<value>`)."""
    text = reply.strip()
    if not text:
        raise TelemetryError(f"Empty reply reading guest variable '{name}'.")
    if text.startswith(("err", "error")):
        raise TelemetryError(f"Engine refused guest variable '{name}': {text}")
    if text.startswith("{"):
        try:
            obj = json.loads(text)
        except json.JSONDecodeError as exc:
            raise TelemetryError(f"Malformed JSON reply for guest variable '{name}': {exc}") from exc
        if not isinstance(obj, dict) or obj.get("ok") is False or "error" in obj:
            raise TelemetryError(f"Engine error for guest variable '{name}': {text}")
        if "value" in obj:
            return obj["value"]
        if name in obj:
            return obj[name]
        guest = obj.get("guest")
        if isinstance(guest, dict) and name in guest:
            return guest[name]
        raise TelemetryError(f"Guest variable '{name}' missing from reply: {text}")

    body = text[3:].strip() if text.startswith("ok ") else text
    if not body:
        raise TelemetryError(f"No value in reply for guest variable '{name}': {text}")
    kv = dict(_KV_RE.findall(body))
    if name in kv:
        return _coerce_scalar(kv[name])
    if f"guest.{name}" in kv:
        return _coerce_scalar(kv[f"guest.{name}"])
    if "value" in kv:
        return _coerce_scalar(kv["value"])
    return _coerce_scalar(body)


class TelemetryClient:
    """Client for reading frame count, FPS, and guest variables over the engine control channel.

    Supports both:
      - Unix domain control sockets (AF_UNIX, SOCK_STREAM)
      - Directory-based Metal test control channels (REX_METAL_TEST_CONTROL_DIR)
    """

    def __init__(self, target: str | Path, timeout: float = 5.0, *, mode: str = "auto") -> None:
        self.target = Path(target)
        self.timeout = float(timeout)
        if mode not in ("auto", "socket", "dir"):
            raise ValueError(f"mode must be 'auto', 'socket', or 'dir', got {mode!r}")
        self._mode = mode

    @classmethod
    def from_socket(cls, sock_path: str | Path, timeout: float = 5.0) -> TelemetryClient:
        return cls(sock_path, timeout=timeout, mode="socket")

    @classmethod
    def from_control_dir(cls, control_dir: str | Path, timeout: float = 5.0) -> TelemetryClient:
        return cls(control_dir, timeout=timeout, mode="dir")

    def _resolved_mode(self) -> str:
        if self._mode != "auto":
            return self._mode
        try:
            st = os.stat(self.target)
        except OSError:
            return "socket" if self.target.suffix == ".sock" else "dir"
        if stat.S_ISSOCK(st.st_mode):
            return "socket"
        if stat.S_ISDIR(st.st_mode):
            return "dir"
        return "socket"

    def _send_socket(self, cmd: str, timeout: float) -> str:
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(timeout)
                sock.connect(str(self.target))
                sock.sendall((cmd.rstrip("\n") + "\n").encode("utf-8"))
                chunks: list[bytes] = []
                while True:
                    data = sock.recv(4096)
                    if not data:
                        break
                    chunks.append(data)
                    if b"\n" in data:
                        break
        except OSError as exc:
            raise TelemetryError(f"Control socket {self.target} failed for {cmd!r}: {exc}") from exc
        raw = b"".join(chunks).decode("utf-8", errors="replace")
        return raw.splitlines()[0].strip() if raw.splitlines() else ""

    def _send_dir(self, cmd: str, timeout: float) -> str:
        if not self.target.is_dir():
            raise TelemetryError(f"Control directory does not exist: {self.target}")
        stem = uuid.uuid4().hex
        tmp = self.target / f"{stem}.tmp"
        req = self.target / f"{stem}.req"
        reply = self.target / f"{stem}.reply"
        tmp.write_text(cmd.rstrip("\n") + "\n", encoding="utf-8")
        os.replace(tmp, req)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if reply.is_file():
                text = reply.read_text(encoding="utf-8", errors="replace").strip()
                try:
                    reply.unlink()
                except OSError:
                    pass
                return text
            time.sleep(0.02)
        try:
            req.unlink()
        except OSError:
            pass
        raise TelemetryError(f"Timed out waiting for control dir reply to {cmd!r}")

    def command(self, cmd: str, timeout: float | None = None) -> str:
        effective = self.timeout if timeout is None else float(timeout)
        if self._resolved_mode() == "socket":
            return self._send_socket(cmd, effective)
        return self._send_dir(cmd, effective)

    def ping(self, timeout: float | None = None) -> bool:
        try:
            reply = self.command("ping", timeout=timeout)
        except TelemetryError:
            return False
        if reply.startswith("ok"):
            return True
        if reply.startswith("{"):
            try:
                return bool(json.loads(reply).get("ok"))
            except json.JSONDecodeError:
                return False
        return False

    def snapshot(self, timeout: float | None = None) -> TelemetrySnapshot:
        """Fetch a telemetry snapshot (frames, fps, guest vars) from the engine."""
        reply = self.command("telemetry", timeout=timeout)
        if reply.startswith(("err", "error")) or not reply:
            reply = self.command("state", timeout=timeout)
        return parse_telemetry_reply(reply)

    def frame_count(self, timeout: float | None = None) -> int:
        snap = self.snapshot(timeout=timeout)
        if snap.frames is None:
            raise TelemetryError(f"Engine telemetry reply did not include frame count: {snap.raw}")
        return snap.frames

    def fps(self, timeout: float | None = None) -> float:
        snap = self.snapshot(timeout=timeout)
        if snap.fps is None:
            raise TelemetryError(f"Engine telemetry reply did not include FPS: {snap.raw}")
        return snap.fps

    def guest_var(self, name: str, timeout: float | None = None) -> Any:
        """Read a manifest-declared guest variable directly over the control channel."""
        if not isinstance(name, str) or not re.fullmatch(r"[a-zA-Z0-9_.-]+", name):
            raise ValueError(f"Invalid guest variable name: {name!r}")
        reply = self.command(f"guest get {name}", timeout=timeout)
        if reply and not reply.startswith(("err", "error")):
            return parse_guest_var_reply(reply, name)
        # Fallback: some engines embed guest variables in the telemetry snapshot.
        snap = self.snapshot(timeout=timeout)
        if name in snap.guest:
            return snap.guest[name]
        raise TelemetryError(f"Guest variable '{name}' unavailable (reply: {reply!r})")

    def wait_frames(self, delta: int, timeout: float = 15.0, poll_s: float = 0.05) -> TelemetrySnapshot:
        """Block until the engine has presented at least `delta` additional frames."""
        if delta < 0:
            raise ValueError("delta must be >= 0")
        start = self.snapshot()
        if start.frames is None:
            raise TelemetryError("Engine telemetry did not report frame count.")
        target_frames = start.frames + delta
        if delta == 0:
            return start
        deadline = time.monotonic() + timeout
        last = start
        while time.monotonic() < deadline:
            last = self.snapshot()
            if last.frames is not None and last.frames >= target_frames:
                return last
            time.sleep(poll_s)
        raise TelemetryError(
            f"Timed out waiting for +{delta} frames (started at {start.frames}, ended at {last.frames})."
        )

    def wait_guest_var(
        self,
        name: str,
        predicate: Callable[[Any], bool],
        timeout: float = 15.0,
        poll_s: float = 0.05,
    ) -> Any:
        """Poll a guest variable until predicate(value) is truthy; raises TelemetryError on timeout."""
        deadline = time.monotonic() + timeout
        last_val: Any = None
        while time.monotonic() < deadline:
            last_val = self.guest_var(name)
            if predicate(last_val):
                return last_val
            time.sleep(poll_s)
        raise TelemetryError(f"Timed out waiting for guest.{name} (last value: {last_val!r}).")
