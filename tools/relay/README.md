<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 System Link relay + Metal360 Live broker

One Worker serves both System Link (below) and the Metal360 Live session broker (end of file). A tiny Cloudflare Worker + Durable Object that relays System Link packets between players over the internet.
Each room code (`XXXX-XXXX`) is its own Durable Object. No dependencies, no accounts, no stored data.

## Deploy

```sh
cd tools/relay
npx wrangler login
npx wrangler deploy
```

Wrangler prints your `https://<name>.<subdomain>.workers.dev` URL. In Metal360 open
Settings > Play With Friends > Internet Room, enter it as `wss://<name>.<subdomain>.workers.dev`,
then Create Room and share the code. Turn on *Metal360 Live* in the same screen to use this Worker as the Xbox Live matchmaking broker too (the launcher turns `wss://` into `https://` itself).

## Protocol

WebSocket at `/room/<CODE>`. Binary frames use a 16-byte big-endian header: `"M360"`, version `1`,
`peer_slot`, `src_port`(u16), `dst_port`(u16), `flags` (`0x01` = broadcast, `0x02` = hello), reserved, `room_hash`(u32), then the UDP payload.

- The relay assigns each socket a slot `1..254` and rewrites byte 5 to the sender's slot. Every other byte is passed through unchanged.
- Broadcast frames go to every other peer. Otherwise the client puts the target slot in byte 5 (0 = broadcast).
- Hello frames (`0x02`, sent by the engine every 5 s) only keep the connection alive and are never forwarded.
- `room_hash` is FNV-1a 32 of the upper-cased `XXXX-XXXX` code (`ABCD-1234` = `0x634BC95C`); frames for another room are dropped.
- `node tools/relay/test.mjs` checks the forwarding rules without Cloudflare.
- Text control frames: `{"type":"welcome","slot":N,"peers":K}` on join, `{"type":"peers","peers":K}` when others join or leave (K counts everyone in the room).
- `GET /health` returns `{"ok":true}`.

## Metal360 Live session broker

Xbox Live `XSession*` matchmaking for games that use it. One Durable Object per title id (`SESSIONS` binding).
The engine reads the Worker URL from `REX_LIVE_API_URL` (plus `REX_LIVE_ROOM`, `REX_GAMERTAG`), which the launcher sets.
All bodies are JSON. Sessions expire 10 minutes after their last `POST`/`PATCH`; re-send a `PATCH` as a heartbeat.
`updated_at` is Unix milliseconds. `:titleId` is `[A-Za-z0-9_-]{1,32}` (case-insensitive), `:xnkid` is `[A-Za-z0-9_-]{1,64}`.

| Route | Result |
| --- | --- |
| `POST /v1/titles/:titleId/sessions` | Store a session: `xnkid`, `xnkey`, `host_ip`, `host_port`, `flags`, `max_public`, `max_private`, `filled_public`, `filled_private`, `room`, `gamertag`, `contexts`, `properties`. `201` + the stored session. |
| `POST /v1/titles/:titleId/sessions/search` | Body `{"room":"ABCD-2345","max_results":50}` (both optional, max 100). `200` `{"sessions":[...]}`, newest first. |
| `GET /v1/titles/:titleId/sessions/:xnkid` | `200` session, or `404`. |
| `PATCH /v1/titles/:titleId/sessions/:xnkid` | Update any of `flags`, `max_public`, `max_private`, `filled_public`, `filled_private`, `host_ip`, `state`; refreshes the TTL. `200` session, or `404`. |
| `DELETE /v1/titles/:titleId/sessions/:xnkid` | `200` `{"deleted":true}`. |

Errors are `{"error":"..."}` with `400` (bad JSON or `xnkid`), `404`, or `413` (body over 16 KB).
There is no authentication: anyone with the URL can list sessions, so keep the Worker URL private to your friends.
