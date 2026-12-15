// SPDX-License-Identifier: 0BSD
// Metal360 System Link relay: one Durable Object per room code, binary "M360" frames fanned out between sockets.

const HEADER = 16;
const MAX_FRAME = 4096;
const CODE_RE = /^[0-9A-HJKMNP-TV-Z]{4}-?[0-9A-HJKMNP-TV-Z]{4}$/i;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/health") return Response.json({ ok: true });
    const m = url.pathname.match(/^\/room\/([^/]+)$/);
    if (!m) return new Response("not found", { status: 404 });
    if (request.headers.get("Upgrade") !== "websocket") return new Response("expected websocket", { status: 426 });
    const raw = decodeURIComponent(m[1]).toUpperCase();
    if (!CODE_RE.test(raw)) return new Response("bad room code", { status: 400 });
    const code = raw.replace("-", "").replace(/^(.{4})/, "$1-");
    return env.ROOMS.get(env.ROOMS.idFromName(code)).fetch(request);
  },
};

export class RoomDurableObject {
  constructor(state) {
    this.state = state;
  }

  live(except) {
    return this.state.getWebSockets().filter((w) => w !== except && w.readyState === 1);
  }

  async fetch() {
    const taken = new Set(this.live().map((w) => w.deserializeAttachment()?.slot));
    let slot = 1;
    while (taken.has(slot) && slot < 255) slot++;
    if (slot > 254) return new Response("room full", { status: 503 });

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.state.acceptWebSocket(server);
    server.serializeAttachment({ slot });
    const total = this.live().length;
    server.send(JSON.stringify({ type: "welcome", slot, peers: total }));
    this.announce(server, total);
    return new Response(null, { status: 101, webSocket: client });
  }

  announce(except, total) {
    const msg = JSON.stringify({ type: "peers", peers: total });
    for (const w of this.live(except)) w.send(msg);
  }

  // Clients send M360 frames: broadcast flag -> all others; otherwise byte 5 names the target slot
  // (0 = no target, treated as broadcast). Byte 5 is always rewritten to the sender's slot.
  webSocketMessage(ws, data) {
    if (typeof data === "string" || data.byteLength < HEADER || data.byteLength > MAX_FRAME) return;
    const frame = new Uint8Array(data.slice(0));
    if (frame[0] !== 0x4d || frame[1] !== 0x33 || frame[2] !== 0x36 || frame[3] !== 0x30 || frame[4] !== 1) return;
    const target = frame[5];
    frame[5] = ws.deserializeAttachment().slot;
    const unicast = !(frame[10] & 1) && target !== 0;
    for (const peer of this.live(ws)) {
      if (!unicast || peer.deserializeAttachment().slot === target) peer.send(frame);
    }
  }

  webSocketClose(ws) {
    try { ws.close(); } catch {}
    this.announce(ws, this.live(ws).length);
  }

  webSocketError(ws) {
    this.webSocketClose(ws);
  }
}
