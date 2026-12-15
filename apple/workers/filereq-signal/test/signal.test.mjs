// Unit tests for the file-request signaling relay (no wrangler, no network).
//
// Run: node --test workers/filereq-signal/test/
//
// The Durable Object runtime pieces (WebSocketPair, state.acceptWebSocket /
// getWebSockets with tags, serializeAttachment) are replaced with small
// in-memory fakes that follow the Cloudflare semantics the relay relies on.

import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";

// ---- Fakes -----------------------------------------------------------------

class FakeSocket {
  constructor() { this.sent = []; this.closed = null; this.attachment = undefined; }
  send(text) { if (this.closed) throw new Error("closed"); this.sent.push(JSON.parse(text)); }
  close(code, reason) { this.closed = { code, reason }; }
  serializeAttachment(v) { this.attachment = structuredClone(v); }
  deserializeAttachment() { return this.attachment; }
}

globalThis.WebSocketPair = class {
  constructor() { this[0] = new FakeSocket(); this[1] = new FakeSocket(); }
};

// Node's Response rejects status 101 and the `webSocket` init field; the
// Workers runtime accepts both. Wrap it so the relay's handshake is observable.
const NodeResponse = globalThis.Response;
globalThis.Response = class extends NodeResponse {
  constructor(body, init = {}) {
    const { status = 200, webSocket, ...rest } = init;
    super(body, { ...rest, status: status === 101 ? 200 : status });
    this.realStatus = status;
    this.webSocket = webSocket;
  }
};

class FakeState {
  constructor() { this.sockets = []; }
  acceptWebSocket(ws, tags) { this.sockets.push({ ws, tags }); }
  getWebSockets(tag) {
    return this.sockets.filter((s) => !s.ws.closed && (tag === undefined || s.tags.includes(tag))).map((s) => s.ws);
  }
}

const { SignalRoom, default: worker } = await import("../src/index.js");

function upgrade(query, headers = { Upgrade: "websocket" }) {
  return new Request(`https://relay.test/r/abcdefgh12345678?${query}`, { headers });
}

let room, state;
beforeEach(() => { state = new FakeState(); room = new SignalRoom(state); });

async function connect(query) {
  const resp = await room.fetch(upgrade(query));
  assert.equal(resp.realStatus, 101, `handshake for ${query}`);
  // server end is the last accepted socket
  return state.sockets.at(-1).ws;
}

// ---- Handshake validation --------------------------------------------------

test("non-websocket requests get 426", async () => {
  const resp = await room.fetch(upgrade("role=host", {}));
  assert.equal(resp.realStatus, 426);
  assert.equal(state.sockets.length, 0);
});

test("unknown or missing role gets 400", async () => {
  for (const q of ["role=admin", "", "role=HOST"]) {
    const resp = await room.fetch(upgrade(q));
    assert.equal(resp.realStatus, 400, q);
  }
  assert.equal(state.sockets.length, 0);
});

test("a sender cannot claim the host's session tag", async () => {
  const host = await connect("role=host");
  const resp = await room.fetch(upgrade("role=sender&session=host"));
  assert.equal(resp.realStatus, 400);
  // Only the real host is tagged "host": a later sender's offer must not leak.
  await connect("role=sender&session=s-1");
  assert.deepEqual(state.getWebSockets("host"), [host]);
  assert.deepEqual(host.sent, [{ type: "peer-joined", from: "s-1" }]);
});

test("sender without a session gets a generated one", async () => {
  await connect("role=host");
  const s = await connect("role=sender");
  const { session } = s.deserializeAttachment();
  assert.match(session, /^[0-9a-f-]{36}$/);
});

// ---- Relaying ---------------------------------------------------------------

test("host is told when a sender joins and leaves", async () => {
  const host = await connect("role=host");
  const s = await connect("role=sender&session=s-1");
  assert.deepEqual(host.sent, [{ type: "peer-joined", from: "s-1" }]);
  room.webSocketClose(s);
  assert.deepEqual(host.sent.at(-1), { type: "peer-gone", from: "s-1" });
});

test("sender messages reach the host with an unforgeable `from`", async () => {
  const host = await connect("role=host");
  const s = await connect("role=sender&session=s-1");
  host.sent = [];
  room.webSocketMessage(s, JSON.stringify({ type: "offer", sdp: "v=0", from: "someone-else" }));
  assert.deepEqual(host.sent, [{ type: "offer", sdp: "v=0", from: "s-1" }]);
});

test("host messages are routed only to the addressed sender, `to` stripped", async () => {
  const host = await connect("role=host");
  const a = await connect("role=sender&session=s-a");
  const b = await connect("role=sender&session=s-b");
  room.webSocketMessage(host, JSON.stringify({ type: "answer", sdp: "ans", to: "s-b" }));
  assert.deepEqual(b.sent, [{ type: "answer", sdp: "ans" }]);
  assert.deepEqual(a.sent, []);
});

test("host messages without a usable `to` are dropped", async () => {
  const host = await connect("role=host");
  const a = await connect("role=sender&session=s-a");
  for (const m of [{ type: "x" }, { type: "x", to: 42 }, { type: "x", to: "host" }]) {
    room.webSocketMessage(host, JSON.stringify(m));
  }
  assert.deepEqual(a.sent, []);
  assert.deepEqual(host.sent.filter((m) => m.type === "x"), [], "host must not echo to itself");
});

test("oversized, binary, non-JSON and non-object messages are ignored", async () => {
  const host = await connect("role=host");
  const s = await connect("role=sender&session=s-1");
  host.sent = [];
  room.webSocketMessage(s, "x".repeat(256 * 1024 + 1));
  room.webSocketMessage(s, new ArrayBuffer(8));
  room.webSocketMessage(s, "{not json");
  room.webSocketMessage(s, "null");
  room.webSocketMessage(s, "42");
  assert.deepEqual(host.sent, []);
  // A message right at the cap still goes through.
  const pad = "y".repeat(256 * 1024 - JSON.stringify({ type: "c", p: "" }).length);
  room.webSocketMessage(s, JSON.stringify({ type: "c", p: pad }));
  assert.equal(host.sent.length, 1);
});

test("a reconnecting host replaces the stale host socket", async () => {
  const old = await connect("role=host");
  const fresh = await connect("role=host");
  assert.deepEqual(old.closed, { code: 1000, reason: "replaced" });
  assert.equal(fresh.closed, null);
  const s = await connect("role=sender&session=s-1");
  assert.deepEqual(fresh.sent, [{ type: "peer-joined", from: "s-1" }]);
  assert.deepEqual(old.sent, []);
});

test("errors behave like closes and a dead host socket does not throw", async () => {
  const host = await connect("role=host");
  const s = await connect("role=sender&session=s-1");
  host.close(1006, "gone");
  assert.doesNotThrow(() => room.webSocketError(s));
});

// ---- Router -----------------------------------------------------------------

test("router: health, ICE without TURN, room id validation", async () => {
  const forwarded = [];
  const env = {
    ROOMS: {
      idFromName: (n) => `id:${n}`,
      get: (id) => ({ fetch: async () => { forwarded.push(id); return new Response("ok"); } }),
    },
  };
  assert.equal((await worker.fetch(new Request("https://relay.test/"), env)).status, 200);

  const ice = await worker.fetch(new Request("https://relay.test/ice"), env);
  assert.equal(ice.headers.get("access-control-allow-origin"), "*");
  const body = await ice.json();
  assert.ok(body.iceServers.length >= 1);
  assert.ok(body.iceServers.every((s) => String(s.urls).startsWith("stun:")), "no TURN without a configured key");

  for (const bad of ["/r/short", "/r/has.dots.in.it", "/r/" + "a".repeat(65), "/r/abcdefgh/extra", "/x"]) {
    assert.equal((await worker.fetch(new Request("https://relay.test" + bad), env)).status, 404, bad);
  }
  await worker.fetch(new Request("https://relay.test/r/0123456789abcdef"), env);
  assert.deepEqual(forwarded, ["id:0123456789abcdef"]);
});
