// SPDX-License-Identifier: 0BSD
// Run: node tools/relay/test.mjs
// Drives RoomDurableObject.webSocketMessage with fake sockets: hello dropped, wrong hash dropped, unicast/broadcast routing + slot rewrite.
import { RoomDurableObject, roomHash } from "./src/index.js";
import assert from "node:assert/strict";
const mk = (slot) => ({ slot, sent: [], readyState: 1, deserializeAttachment() { return { slot, hash: roomHash("ABCD-1234") }; }, send(f) { this.sent.push(f); } });
const a = mk(1), b = mk(2), c = mk(3);
const room = new RoomDurableObject({ getWebSockets: () => [a, b, c] });
const frame = (slot, flags, hash = roomHash("ABCD-1234")) => { const f = new Uint8Array(18); f.set([0x4d,0x33,0x36,0x30,1,slot,0x0c,0x02,0x36,0xb1,flags,0, hash>>>24, (hash>>>16)&255, (hash>>>8)&255, hash&255, 0x68, 0x69]); return f.buffer; };
room.webSocketMessage(a, frame(0, 0x02));            // hello
room.webSocketMessage(a, frame(0, 0x01, 0x11223344)); // wrong room
assert.equal(b.sent.length + c.sent.length, 0);
room.webSocketMessage(a, frame(0, 0x01));            // broadcast
assert.equal(b.sent.length, 1); assert.equal(c.sent.length, 1); assert.equal(a.sent.length, 0);
assert.equal(b.sent[0][5], 1); assert.equal(b.sent[0][10], 1);
room.webSocketMessage(b, frame(3, 0x00));            // unicast to slot 3
assert.equal(c.sent.length, 2); assert.equal(a.sent.length, 0); assert.equal(c.sent[1][5], 2);
assert.deepEqual([...c.sent[1].slice(6)], [0x0c,0x02,0x36,0xb1,0,0,0x63,0x4b,0xc9,0x5c,0x68,0x69]);
console.log("relay smoke OK");
