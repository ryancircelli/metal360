// SPDX-License-Identifier: 0BSD
// Metal360 System Link relay: one Durable Object per room code, binary "M360" frames fanned out between sockets.
// Also the Metal360 Live session broker: one Durable Object per title id serving /v1/titles/:titleId/sessions.

const HEADER = 16;
const MAX_FRAME = HEADER + 65491; // largest UDP payload the engine frames
const FLAG_BROADCAST = 0x01;
const FLAG_HELLO = 0x02;
const CODE_RE = /^[0-9A-HJKMNP-TV-Z]{4}-?[0-9A-HJKMNP-TV-Z]{4}$/i;

/** FNV-1a 32 over the upper-cased code, same as the engine's room_hash (test: "ABCD-1234" -> 0x634bc95c). */
export function roomHash(code) {
  let h = 0x811c9dc5;
  for (const b of new TextEncoder().encode(code.toUpperCase())) h = Math.imul(h ^ b, 0x01000193) >>> 0;
  return h >>> 0;
}

const canonicalCode = (raw) => raw.toUpperCase().replace("-", "").replace(/^(.{4})/, "$1-");

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/health") return Response.json({ ok: true });
    const t = url.pathname.match(/^\/v1\/titles\/([\w-]{1,32})\/sessions(\/search|\/[\w-]{1,64})?$/);
    if (t) return env.SESSIONS.get(env.SESSIONS.idFromName(t[1].toLowerCase())).fetch(request);
    const m = url.pathname.match(/^\/room\/([^/]+)$/);
    if (!m) return new Response("not found", { status: 404 });
    if (request.headers.get("Upgrade") !== "websocket") return new Response("expected websocket", { status: 426 });
    const raw = decodeURIComponent(m[1]).toUpperCase();
    if (!CODE_RE.test(raw)) return new Response("bad room code", { status: 400 });
    const code = canonicalCode(raw);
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

  async fetch(request) {
    const hash = roomHash(canonicalCode(decodeURIComponent(new URL(request.url).pathname.split("/")[2] || "")));
    const taken = new Set(this.live().map((w) => w.deserializeAttachment()?.slot));
    let slot = 1;
    while (taken.has(slot) && slot < 255) slot++;
    if (slot > 254) return new Response("room full", { status: 503 });

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.state.acceptWebSocket(server);
    server.serializeAttachment({ slot, hash });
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
  // (0 = no target, treated as broadcast). Byte 5 is always rewritten to the sender's slot; other bytes pass through.
  // Hello/keep-alive frames (flag 0x02) only keep the member alive and are never forwarded. Frames for another
  // room hash are dropped.
  webSocketMessage(ws, data) {
    if (typeof data === "string" || data.byteLength < HEADER || data.byteLength > MAX_FRAME) return;
    const frame = new Uint8Array(data.slice(0));
    if (frame[0] !== 0x4d || frame[1] !== 0x33 || frame[2] !== 0x36 || frame[3] !== 0x30 || frame[4] !== 1) return;
    if (frame[10] & FLAG_HELLO) return;
    const me = ws.deserializeAttachment();
    const hash = ((frame[12] << 24) | (frame[13] << 16) | (frame[14] << 8) | frame[15]) >>> 0;
    if (hash !== me.hash) return;
    const target = frame[5];
    frame[5] = me.slot;
    const unicast = !(frame[10] & FLAG_BROADCAST) && target !== 0;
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

export const SESSION_TTL_MS = 10 * 60 * 1000;
const MAX_BODY = 16384;
const INT_FIELDS = ["flags", "max_public", "max_private", "filled_public", "filled_private"];
const json = (body, status = 200) => Response.json(body, { status });

const int = (v, d = 0) => (Number.isFinite(Number(v)) ? Math.min(Math.max(Math.trunc(Number(v)), 0), 0xffffffff) : d);

/** Pure session logic (no I/O) so it can be smoke-tested under plain node. */
export function newSession(b, now) {
  if (typeof b.xnkid !== "string" || !/^[\w-]{1,64}$/.test(b.xnkid)) return null;
  const s = { xnkid: b.xnkid, xnkey: typeof b.xnkey === "string" ? b.xnkey.slice(0, 128) : "" };
  s.host_ip = typeof b.host_ip === "string" ? b.host_ip.slice(0, 64) : "";
  s.host_port = int(b.host_port) & 0xffff;
  for (const k of INT_FIELDS) s[k] = int(b[k]);
  s.room = typeof b.room === "string" ? b.room.toUpperCase().slice(0, 16) : "";
  s.gamertag = typeof b.gamertag === "string" ? b.gamertag.slice(0, 15) : "";
  s.contexts = Array.isArray(b.contexts) ? b.contexts : [];
  s.properties = Array.isArray(b.properties) ? b.properties : [];
  s.updated_at = now;
  return s;
}

export function patchSession(s, b, now) {
  for (const k of INT_FIELDS) if (b[k] !== undefined) s[k] = int(b[k]);
  if (typeof b.host_ip === "string") s.host_ip = b.host_ip.slice(0, 64);
  if (typeof b.state === "string") s.state = b.state.slice(0, 32);
  s.updated_at = now;
  return s;
}

export function searchSessions(all, q, now) {
  const room = typeof q.room === "string" && q.room ? q.room.toUpperCase() : null;
  const max = Math.min(Math.max(int(q.max_results, 50), 1), 100);
  return all
    .filter((s) => now - s.updated_at < SESSION_TTL_MS && (!room || s.room === room))
    .sort((a, b) => b.updated_at - a.updated_at)
    .slice(0, max);
}

export class SessionBrokerDurableObject {
  constructor(state) {
    this.state = state;
  }

  async fetch(request) {
    const path = new URL(request.url).pathname.split("/"); // ["", "v1", "titles", id, "sessions", x?]
    const sub = path[5];
    const now = Date.now();
    let body = {};
    if (request.method === "POST" || request.method === "PATCH") {
      const text = await request.text();
      if (text.length > MAX_BODY) return json({ error: "too large" }, 413);
      try { body = JSON.parse(text || "{}"); } catch { return json({ error: "bad json" }, 400); }
      if (body === null || typeof body !== "object" || Array.isArray(body)) return json({ error: "bad json" }, 400);
    }
    const st = this.state.storage;

    if (sub === undefined && request.method === "POST") {
      const s = newSession(body, now);
      if (!s) return json({ error: "bad xnkid" }, 400);
      await st.put("s:" + s.xnkid, s);
      await st.setAlarm(now + SESSION_TTL_MS + 1000);
      return json(s, 201);
    }
    if (sub === "search" && request.method === "POST") {
      const all = [...(await st.list({ prefix: "s:" })).values()];
      return json({ sessions: searchSessions(all, body, now) });
    }
    if (sub && sub !== "search") {
      const key = "s:" + sub;
      const s = await st.get(key);
      const live = s && now - s.updated_at < SESSION_TTL_MS;
      if (request.method === "DELETE") {
        await st.delete(key);
        return json({ deleted: true });
      }
      if (request.method === "GET" || request.method === "PATCH") {
        if (!live) return json({ error: "not found" }, 404);
        if (request.method === "PATCH") {
          patchSession(s, body, now);
          await st.put(key, s);
          await st.setAlarm(now + SESSION_TTL_MS + 1000);
        }
        return json(s);
      }
    }
    return json({ error: "not found" }, 404);
  }

  async alarm() {
    const now = Date.now();
    const all = await this.state.storage.list({ prefix: "s:" });
    const dead = [...all].filter(([, s]) => now - s.updated_at >= SESSION_TTL_MS).map(([k]) => k);
    if (dead.length) await this.state.storage.delete(dead);
    if (all.size > dead.length) await this.state.storage.setAlarm(now + SESSION_TTL_MS + 1000);
  }
}
