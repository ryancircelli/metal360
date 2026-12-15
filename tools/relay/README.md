<!-- SPDX-License-Identifier: 0BSD -->
# Metal360 System Link relay

A tiny Cloudflare Worker + Durable Object that relays System Link packets between players over the internet.
Each room code (`XXXX-XXXX`) is its own Durable Object. No dependencies, no accounts, no stored data.

## Deploy

```sh
cd tools/relay
npx wrangler login
npx wrangler deploy
```

Wrangler prints your `https://<name>.<subdomain>.workers.dev` URL. In Metal360 open
Settings > Play With Friends > Internet Room, enter it as `wss://<name>.<subdomain>.workers.dev`,
then Create Room and share the code.

## Protocol

WebSocket at `/room/<CODE>`. Binary frames use a 16-byte big-endian header: `"M360"`, version `1`,
`peer_slot`, `src_port`(u16), `dst_port`(u16), `flags` (`0x01` = broadcast), reserved, `room_hash`(u32), then the UDP payload.

- The relay assigns each socket a slot `1..254` and rewrites byte 5 to the sender's slot.
- Broadcast frames go to every other peer. Otherwise the client puts the target slot in byte 5 (0 = broadcast).
- Text control frames: `{"type":"welcome","slot":N,"peers":K}` on join, `{"type":"peers","peers":K}` when others join or leave (K counts everyone in the room).
- `GET /health` returns `{"ok":true}`.
