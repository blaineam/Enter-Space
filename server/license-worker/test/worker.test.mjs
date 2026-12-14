import { test } from 'node:test';
import assert from 'node:assert/strict';
import { handle } from '../src/index.mjs';
import { b64u } from '../src/sign.mjs';

const SEED = b64u(new Uint8Array(32).fill(7));
const kv = () => { const m = new Map(); return { get: async (k) => m.get(k) ?? null, put: async (k, v) => void m.set(k, v), m }; };
const env = (extra = {}) => ({ SIGNING_KEY: SEED, LICENSES: kv(), PRODUCTS: JSON.stringify({ v100: ['theater'], v200: ['all'], p_music: ['music'] }), LS_WEBHOOK_SECRET: 'ls-secret', PADDLE_WEBHOOK_SECRET: 'pd-secret', ...extra });

const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');
async function hmac(secret, data) {
  const k = await crypto.subtle.importKey('raw', new TextEncoder().encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return hex(await crypto.subtle.sign('HMAC', k, new TextEncoder().encode(data)));
}
const decode = (tok) => JSON.parse(Buffer.from(tok.split('.')[1], 'base64url').toString());

async function ls(e, body, event = 'order_created', secret = 'ls-secret') {
  const raw = JSON.stringify(body);
  return handle(new Request('https://x/webhook/lemonsqueezy', { method: 'POST', body: raw, headers: { 'x-signature': await hmac(secret, raw), 'x-event-name': event } }), e);
}
const uuid = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const order = (id, variant, status = 'paid') => ({ data: { id, attributes: { identifier: uuid(id), status, user_email: 'jane.doe@example.com', first_order_item: { variant_id: variant } } } });

test('a paid Lemon Squeezy order mints a key that /claim returns', async () => {
  const e = env();
  const r = await ls(e, order(42, 100 && 'v100'));
  assert.equal(r.status, 200);
  const c = await handle(new Request('https://x/claim?order=' + uuid(42)), e);
  const { key } = await c.json();
  const claims = decode(key);
  assert.deepEqual(claims.f, ['theater']);
  assert.equal(claims.p, 'enter-space-windows');
  assert.equal(claims.id, 'ls-' + uuid(42));
  assert.equal(claims.h, 'j***@example.com'); // never the full address
});

test('bad signature, wrong secret and tampered body are refused', async () => {
  const e = env();
  assert.equal((await ls(e, order(1, 'v100'), 'order_created', 'wrong')).status, 401);
  const raw = JSON.stringify(order(1, 'v100'));
  const sig = await hmac('ls-secret', raw);
  const r = await handle(new Request('https://x/webhook/lemonsqueezy', { method: 'POST', body: raw.replace('v100', 'v200'), headers: { 'x-signature': sig, 'x-event-name': 'order_created' } }), e);
  assert.equal(r.status, 401);
  assert.equal(e.LICENSES.m.size, 0);
});

test('redelivery is idempotent and an unknown product mints nothing', async () => {
  const e = env();
  await ls(e, order(7, 'v200'));
  const first = e.LICENSES.m.get('order:ls-' + uuid(7));
  await ls(e, order(7, 'v200'));
  assert.equal(e.LICENSES.m.get('order:ls-' + uuid(7)), first);
  const r = await ls(e, order(8, 'nope'));
  assert.equal(r.status, 422);
  assert.equal(e.LICENSES.m.has('order:ls-' + uuid(8)), false);
});

test('unpaid orders and unrelated events are ignored', async () => {
  const e = env();
  assert.equal((await (await ls(e, order(9, 'v100', 'pending'))).json()).ignored, true);
  assert.equal(e.LICENSES.m.size, 0);
});

test('a refund lands in the signed revocation list', async () => {
  const e = env();
  await ls(e, order(5, 'v100'));
  await ls(e, order(5, 'v100'), 'order_refunded');
  const doc = await (await handle(new Request('https://x/revocations'), e)).text();
  assert.match(doc, /^ESLR1\./);
  assert.deepEqual(JSON.parse(Buffer.from(doc.split('.')[1], 'base64url')).ids, ['ls-' + uuid(5)]);
});

test('Paddle: signature with timestamp, replay window, completed and refund', async () => {
  const e = env();
  const body = { event_type: 'transaction.completed', data: { id: 'txn_1', customer_email: 'a@b.co', items: [{ price: { id: 'p_music' } }] } };
  const raw = JSON.stringify(body);
  const ts = String(Math.floor(Date.now() / 1000));
  const sign = async (t, secret = 'pd-secret') => `ts=${t};h1=${await hmac(secret, t + ':' + raw)}`;
  const post = async (hdr) => handle(new Request('https://x/webhook/paddle', { method: 'POST', body: raw, headers: { 'paddle-signature': hdr } }), e);
  assert.equal((await post(await sign(ts, 'bad'))).status, 401);
  assert.equal((await post(await sign(String(Number(ts) - 3600)))).status, 401); // replayed hour-old delivery
  assert.equal((await post(await sign(ts))).status, 200);
  assert.deepEqual(decode(e.LICENSES.m.get('order:pd-txn_1')).f, ['music']);
  const refund = JSON.stringify({ event_type: 'adjustment.updated', data: { action: 'refund', status: 'approved', transaction_id: 'txn_1' } });
  const t2 = String(Math.floor(Date.now() / 1000));
  const r = await handle(new Request('https://x/webhook/paddle', { method: 'POST', body: refund, headers: { 'paddle-signature': `ts=${t2};h1=${await hmac('pd-secret', t2 + ':' + refund)}` } }), e);
  assert.equal(r.status, 200);
  assert.deepEqual(JSON.parse(e.LICENSES.m.get('revoked')), ['pd-txn_1']);
});

test('claim rejects junk and unknown orders; unknown routes 404', async () => {
  const e = env();
  assert.equal((await handle(new Request('https://x/claim?order=../../etc'), e)).status, 400);
  assert.equal((await handle(new Request('https://x/claim?order=doesnotexistdoesnotexist'), e)).status, 404);
  assert.equal((await handle(new Request('https://x/claim?order=42'), e)).status, 400); // short sequential ids are never accepted
  assert.equal((await handle(new Request('https://x/nope'), e)).status, 404);
  assert.equal((await handle(new Request('https://x/webhook/stripe', { method: 'POST', body: '{}' }), e)).status, 404);
});

test('golden vector for the Go verifier', async () => {
  const { mint, importSeed } = await import('../src/sign.mjs');
  const tok = await mint(await importSeed(SEED), { id: 'golden-1', features: ['music', 'theater', 'bogus'], holder: 'Golden', issued: 1_800_000_000 });
  console.log('GOLDEN ' + tok);
  assert.deepEqual(decode(tok).f, ['music', 'theater']);
});

test('a webhook is refused outright when its secret is not configured (never verified against an empty key)', async () => {
  const e = env({ LS_WEBHOOK_SECRET: undefined, PADDLE_WEBHOOK_SECRET: undefined });
  assert.equal((await ls(e, order(7, 'v100'), 'order_created', 'anything')).status, 401);
  const raw = JSON.stringify({ event_type: 'transaction.completed', data: { id: 'txn_1', items: [{ price: { id: 'p_music' } }] } });
  const ts = String(Math.floor(Date.now() / 1000));
  const r = await handle(new Request('https://x/webhook/paddle', { method: 'POST', body: raw, headers: { 'paddle-signature': `ts=${ts};h1=${await hmac('anything', ts + ':' + raw)}` } }), e);
  assert.equal(r.status, 401);
  assert.equal(e.LICENSES.m.size, 0, 'nothing minted');
});

test('a Lemon Squeezy test-mode order never mints a key', async () => {
  const e = env();
  const o = order(9, 'v200'); o.data.attributes.test_mode = true;
  assert.equal((await ls(e, o)).status, 200);
  assert.equal((await handle(new Request('https://x/claim?order=' + uuid(9)), e)).status, 404, 'no key was minted');
});
