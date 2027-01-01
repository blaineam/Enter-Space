// How the sender page (docs/file-request-uploader) asks the relay to connect.
//
// Run: node --test workers/filereq-signal/test/

import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const root = new URL("../../../", import.meta.url);
const html = readFileSync(new URL("docs/file-request-uploader/index.html", root), "utf8");
const script = html.match(/<script>([\s\S]*)<\/script>/)[1];

/** Runs the page for one dropped file; `answer(call)` is the relay. */
async function send(answer) {
  const made = {};
  const el = () => { const e = { style: {}, classList: { add() {}, remove() {} }, textContent: "", appendChild(k) { (e.kids ||= []).push(k); },
    querySelector: (q) => (e[q] ||= el()) }; return e; };
  const ids = {};
  let clock = 0;
  const calls = [];
  const payload = { v: 1, mode: "p2p", from: "A", message: "", expires: 4e9, maxBytes: 1e9, signal: "wss://relay.test/r/abcdefgh12345678" };
  const context = {
    document: { getElementById: (id) => (ids[id] ||= el()), createElement: el },
    location: { hash: "#" + Buffer.from(JSON.stringify(payload)).toString("base64url") },
    atob, TextDecoder, TextEncoder, Uint8Array, Uint32Array, crypto, Map, JSON,
    Date: class extends Date { static now() { return clock; } },
    setTimeout: (f, ms) => { if (ms === 4000) { clock += ms; setImmediate(f); } }, setInterval() {}, clearInterval() {},
    fetch: async (url, { method }) => {
      calls.push(`${method} ${url}`);
      const body = answer(calls.length);
      return { ok: body !== null, json: async () => body };
    },
    WebSocket: class { constructor(url) { made.socket = url; } },
    RTCPeerConnection: class { constructor(c) { made.ice = c.iceServers; } createDataChannel() { return {}; } },
  };
  vm.runInNewContext(script, context);
  ids.pick.files = [{ name: "a.txt", size: 1 }];
  ids.pick.onchange();
  for (let i = 0; i < 60; i++) await new Promise(setImmediate);
  return { calls, made, row: ids.list.kids[0] };
}

const servers = [{ urls: "turn:turn.test" }];

test("the page asks the room, and waits until the requester listens", async () => {
  const { calls, made } = await send((n) => (n < 3 ? { host: false, iceServers: [] } : { host: true, iceServers: servers }));
  assert.deepEqual(calls, Array(3).fill("POST https://relay.test/r/abcdefgh12345678/ice"));
  assert.deepEqual(made.ice, servers);
  assert.match(made.socket, /^wss:\/\/relay\.test\/r\/abcdefgh12345678\?role=sender&session=/);
});

test("a relay without room answers has the plain address", async () => {
  const { calls, made } = await send((n) => (n === 1 ? null : { iceServers: servers }));
  assert.deepEqual(calls, ["POST https://relay.test/r/abcdefgh12345678/ice", "GET https://relay.test/ice"]);
  assert.deepEqual(made.ice, servers);
});

test("no answer at all still tries with STUN", async () => {
  const { made } = await send(() => null);
  assert.ok(made.ice.every((s) => s.urls.startsWith("stun:")));
});

test("nobody listening ends with the reason", async () => {
  const { calls, made, row } = await send(() => ({ host: false, iceServers: [] }));
  assert.ok(calls.length > 5 && calls.length < 20);
  assert.equal(made.socket, undefined);
  assert.equal(row.className, "fail");
  assert.match(row[".st"].textContent, /ask them to open Enter Space/);
});
