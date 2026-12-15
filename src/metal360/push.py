# SPDX-License-Identifier: 0BSD
"""`metal360 push`: send an .m360 to an iPhone over Wi-Fi.

The iOS app's Wi-Fi Local Diagnostics server (Settings > Diagnostics) takes `PUT /assets/<name>`, streams it
to Documents/Metal360/Assets and answers with the SHA-256 it saw. Nothing here buffers the whole file."""

from __future__ import annotations

import getpass
import hashlib
import http.client
import json
import os
import re
import socket
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import quote

from .errors import Exit, Metal360Error

SERVICE = "_metal360-diag._tcp"
CHUNK = 1 << 20
MAGIC = b"M360"
HEADER = "X-Metal360-Token"
SETUP_HINT = "Open Metal360 on the iPhone, go to Settings > Diagnostics and turn on Wi-Fi Local Diagnostics (it shows the address and PIN)."


def check_archive(path: Path) -> int:
    """Return the file size after checking it is an M360 archive."""
    try:
        with open(path, "rb") as f:
            head = f.read(4)
        size = path.stat().st_size
    except OSError as e:
        raise Metal360Error(f"cannot read {path}: {e.strerror}. Pass the path of a packed .m360 file.", Exit.USAGE)
    if path.suffix != ".m360":
        raise Metal360Error(f"{path.name} does not end in .m360. Pack the game with `metal360 pack-m360` first.", Exit.USAGE)
    if head != MAGIC:
        raise Metal360Error(f"{path.name} is not an M360 archive (bad header). Pack the game with `metal360 pack-m360` first.", Exit.INPUT_REFUSED)
    return size


def _dns_sd(args: list[str], seconds: float) -> str:
    try:
        r = subprocess.run(["dns-sd", *args], capture_output=True, text=True, timeout=seconds)
        return r.stdout
    except subprocess.TimeoutExpired as e:  # dns-sd never exits on its own; the partial output is the answer
        out = e.stdout or ""
        return out.decode(errors="replace") if isinstance(out, bytes) else out
    except FileNotFoundError:
        raise Metal360Error("dns-sd not found, so iPhones cannot be discovered. Pass --host <ip:port>.", Exit.PREREQUISITES)


def discover(timeout: float = 3.0) -> list[tuple[str, str, int]]:
    """Find receivers on the LAN with macOS dns-sd: [(service name, ipv4, port)]."""
    names = []
    for line in _dns_sd(["-B", SERVICE, "local"], timeout).splitlines():
        m = re.search(r"\sAdd\s.*?\slocal\.\s+" + re.escape(SERVICE) + r"\.\s+(.+?)\s*$", line)
        if m and m.group(1) not in names:
            names.append(m.group(1))
    found = []
    for name in names:
        out = _dns_sd(["-L", name, SERVICE, "local"], 2.0)
        m = re.search(r"can be reached at\s+(\S+?)\.?:(\d+)", out)
        if not m:
            continue
        try:
            ip = socket.getaddrinfo(m.group(1).rstrip("."), None, socket.AF_INET)[0][4][0]
        except OSError:
            continue
        found.append((name, ip, int(m.group(2))))
    return found


def parse_host(host: str) -> tuple[str, int]:
    h, sep, port = host.rpartition(":")
    if not sep or not h or not port.isdigit():
        raise Metal360Error(f"--host {host!r} should look like 192.168.1.20:8765.", Exit.USAGE)
    return h, int(port)


def _fmt_eta(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def _progress(sent: int, total: int, started: float, out) -> None:
    rate = sent / max(time.monotonic() - started, 1e-6)
    eta = _fmt_eta((total - sent) / rate) if rate > 0 else "--:--"
    out.write(f"\r{sent / 1048576:,.0f} / {total / 1048576:,.0f} MB  {rate / 1048576:5.1f} MB/s  ETA {eta}   ")
    out.flush()


def _request(host: str, port: int, pin: str, method: str, path: str, timeout: float) -> tuple[int, dict]:
    c = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        c.request(method, path, headers={HEADER: pin})
        r = c.getresponse()
        return r.status, _json(r.read())
    finally:
        c.close()


def _json(body: bytes) -> dict:
    try:
        v = json.loads(body)
        return v if isinstance(v, dict) else {}
    except ValueError:
        return {}


def _explain(status: int, body: dict) -> str:
    err = body.get("error", "")
    return {
        "unauthorized": "the PIN was refused. Use the PIN shown on the iPhone (it changes each time the server starts).",
        "invalid_m360": "the iPhone rejected the file as not an M360 archive.",
        "insufficient_storage": "the iPhone does not have enough free space.",
        "upload_in_progress": "that file is already being received.",
        "stalled": "the transfer stalled and was dropped. Keep the iPhone unlocked with Metal360 open.",
    }.get(err, f"the iPhone answered HTTP {status} {err}".strip())


def push(path: Path, host: str | None = None, pin: str | None = None, timeout: float = 30.0,
         force: bool = False, out=None) -> dict:
    out = out or sys.stderr
    size = check_archive(path)
    if host:
        ip, port = parse_host(host)
    else:
        found = discover()
        if not found:
            raise Metal360Error(f"No Metal360 iPhone found on this network. {SETUP_HINT} Or pass --host <ip:port>.", Exit.PREREQUISITES)
        name, ip, port = found[0]
        out.write(f"Found {name} at {ip}:{port}" + (f" (and {len(found) - 1} more; use --host to pick)" if len(found) > 1 else "") + "\n")
    pin = pin or os.environ.get("METAL360_PIN") or (getpass.getpass("PIN shown on the iPhone: ") if sys.stdin.isatty() else "")
    if not pin:
        raise Metal360Error("A PIN is required. Pass --pin <PIN> (shown next to the address on the iPhone).", Exit.USAGE)
    name = path.name

    try:
        status, listing = _request(ip, port, pin, "GET", "/assets/list", timeout)
        if status == 401:
            raise Metal360Error(f"Cannot push: {_explain(status, listing)}", Exit.USAGE)
        have = {f.get("name"): f.get("bytes") for f in listing.get("files", [])}
        if not force and have.get(name) == size:
            out.write(f"{name} is already on the iPhone ({size / 1048576:,.0f} MB). Use --force to send it again.\n")
            return {"ok": True, "filename": name, "bytes": size, "skipped": True}

        sha, sent, started = hashlib.sha256(), 0, time.monotonic()
        c = http.client.HTTPConnection(ip, port, timeout=timeout)
        try:
            c.putrequest("PUT", "/assets/" + quote(name, safe=""))
            c.putheader(HEADER, pin)
            c.putheader("Content-Type", "application/octet-stream")
            c.putheader("Content-Length", str(size))
            c.endheaders()
            last = 0.0
            try:
                with open(path, "rb") as f:
                    while chunk := f.read(CHUNK):
                        sha.update(chunk)
                        c.send(chunk)
                        sent += len(chunk)
                        if time.monotonic() - last >= 0.25:
                            _progress(sent, size, started, out)
                            last = time.monotonic()
            except (BrokenPipeError, ConnectionResetError):
                pass  # the phone answered early (e.g. rejected the file); its reply says why
            _progress(sent, size, started, out)
            out.write("\n")
            resp = c.getresponse()
            body = _json(resp.read())
        finally:
            c.close()
    except (OSError, http.client.HTTPException) as e:
        raise Metal360Error(f"Cannot reach the iPhone at {ip}:{port} ({e}). {SETUP_HINT}", Exit.PREREQUISITES)

    if resp.status != 200 or not body.get("ok"):
        raise Metal360Error(f"Push failed: {_explain(resp.status, body)}", Exit.INSTALL)
    if body.get("sha256") != sha.hexdigest() or body.get("bytes") != size:
        raise Metal360Error(f"The iPhone's copy of {name} does not match (it saw {body.get('bytes')} bytes, sha256 {body.get('sha256')}; "
                            f"local is {size} bytes, {sha.hexdigest()}). Push it again.", Exit.INSTALL)
    secs = time.monotonic() - started
    out.write(f"Pushed {name}: {size / 1048576:,.0f} MB in {secs:.0f}s, SHA-256 verified.\n")
    return body
