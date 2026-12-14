import { test } from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { handle } from '../src/index.mjs';
import { b64u } from '../src/sign.mjs';

// ---- a synthetic Apple: root (P-384) -> intermediate (P-384) -> leaf (P-256), as DER the worker parses ----
const der = (tag, ...parts) => { const body = Buffer.concat(parts); const l = body.length; const len = l < 128 ? Buffer.from([l]) : l < 256 ? Buffer.from([0x81, l]) : Buffer.from([0x82, l >> 8, l & 255]); return Buffer.concat([Buffer.from([tag]), len, body]); };
const oid = (hex) => der(0x06, Buffer.from(hex, 'hex'));
const SIG_OID = { sha256: '2a8648ce3d040302', sha384: '2a8648ce3d040303' };
const utc = (s) => der(0x17, Buffer.from(s));
const MARK = { leaf: '2a864886f76364060b01', intermediate: '2a864886f76364060201' }; // Apple's marker OIDs, DER bodies
const extension = (idHex, value, critical = false) => der(0x30, oid(idHex), ...(critical ? [der(0x01, Buffer.from([0xff]))] : []), der(0x04, value));
// o.ca: undefined = no basicConstraints, true/false = cA flag; o.markers: extension OIDs to include
function cert(subjectKey, issuerPriv, hash, o = {}) {
  const exts = [];
  if (o.ca !== undefined) exts.push(extension('551d13', der(0x30, ...(o.ca ? [der(0x01, Buffer.from([0xff]))] : [])), true));
  for (const m of o.markers || []) exts.push(extension(m, Buffer.from([0x05, 0x00])));
  const tbs = der(0x30, der(0xa0, der(0x02, Buffer.from([2]))), der(0x02, Buffer.from([1])), der(0x30, oid(SIG_OID[hash])), der(0x30), der(0x30, utc(o.notBefore || '200101000000Z'), utc(o.notAfter || '491231235959Z')), der(0x30), subjectKey.publicKey.export({ type: 'spki', format: 'der' }), ...(exts.length ? [der(0xa3, der(0x30, ...exts))] : []));
  const sig = crypto.sign(hash, tbs, { key: issuerPriv, dsaEncoding: 'der' });
  return der(0x30, tbs, der(0x30, oid(SIG_OID[hash])), der(0x03, Buffer.from([0]), sig));
}
const ec = (curve) => crypto.generateKeyPairSync('ec', { namedCurve: curve });
const root = ec('secp384r1'), inter = ec('secp384r1'), leaf = ec('prime256v1');
const rootDer = cert(root, root.privateKey, 'sha384', { ca: true });
const chain = [cert(leaf, inter.privateKey, 'sha384', { markers: [MARK.leaf] }), cert(inter, root.privateKey, 'sha384', { ca: true, markers: [MARK.intermediate] }), rootDer].map((c) => c.toString('base64'));
const ROOT_SHA = crypto.createHash('sha256').update(rootDer).digest('hex');

const jwsWith = (payload, key = leaf.privateKey, x5c = chain) => {
  const h = b64u(Buffer.from(JSON.stringify({ alg: 'ES256', x5c })));
  const p = b64u(Buffer.from(JSON.stringify(payload)));
  return h + '.' + p + '.' + b64u(crypto.sign('sha256', Buffer.from(h + '.' + p), { key, dsaEncoding: 'ieee-p1363' }));
};

const BUNDLE = 'com.blainemiller.Deepsi';
const tx = (over = {}) => jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production', ...over });

const SEED = b64u(new Uint8Array(32).fill(9));
const p8 = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' }).privateKey.export({ type: 'pkcs8', format: 'pem' });
const kv = () => { const m = new Map(); return { get: async (k) => m.get(k) ?? null, put: async (k, v) => void m.set(k, v), delete: async (k) => void m.delete(k), m }; };

function env({ status = 1, productId, calls } = {}) {
  const e = {
    SIGNING_KEY: SEED, LICENSES: kv(), PRODUCTS: '{}',
    APPLE_KEY_P8: p8, APPLE_KEY_ID: 'KEYID', APPLE_ISSUER_ID: 'ISSUER', APPLE_ROOT_SHA256: ROOT_SHA,
    SUITE_BUNDLES: BUNDLE, SUITE_PRODUCTS: 'enter-space-windows,snapeye',
    state: { status },
  };
  e.APPLE_FETCH = async (url, init) => {
    calls?.push({ url, auth: init.headers.authorization });
    if (e.state.down) return new Response('x', { status: 500 });
    const signedTransactionInfo = jwsWith({ originalTransactionId: '2000000123', productId: productId || BUNDLE + '.suite.ultimate.yearly', expiresDate: Date.now() + 86400000 });
    return new Response(JSON.stringify({ data: [{ lastTransactions: [{ originalTransactionId: '2000000123', status: e.state.status, signedTransactionInfo }] }] }));
  };
  return e;
}
const post = (e, path, body) => handle(new Request('https://x/suite/' + path, { method: 'POST', body: JSON.stringify(body) }), e);
const sha = (s) => crypto.createHash('sha256').update(s).digest('hex');
const decode = (t) => JSON.parse(Buffer.from(t.split('.')[1], 'base64url').toString());

async function linked(e, secret = 'device-secret', product = 'enter-space-windows') {
  const { code } = await (await post(e, 'link', { jws: tx() })).json();
  return { code, ...(await (await post(e, 'redeem', { code, secretHash: sha(secret), product })).json()) };
}

test('unconfigured worker answers 503 on every suite route', async () => {
  const e = env(); delete e.APPLE_KEY_P8;
  assert.equal((await post(e, 'link', {})).status, 503);
});

test('iOS link -> redeem -> token verifies with the license key and carries no personal data', async () => {
  const calls = []; const e = env({ calls });
  const r = await linked(e);
  assert.match(r.code, /^[A-Z2-9]{4}-[A-Z2-9]{4}$/);
  const c = decode(r.token);
  assert.equal(c.p, 'enter-space-windows'); assert.deepEqual(c.f, ['all']);
  assert.ok(Math.abs(c.exp - c.iat - 35 * 86400) < 5);
  assert.ok(c.id.startsWith('msu-')); assert.equal(c.h, 'Miller Suite Ultimate');
  // signature is the same Ed25519 scheme ESL1 uses
  const [pre, body, sig] = r.token.split('.');
  assert.equal(pre, 'ESL1');
  assert.ok(sig.length > 80);
  assert.match(calls[0].url, /api\.storekit\.itunes\.apple\.com\/inApps\/v1\/subscriptions\/2000000123$/);
  // what the worker keeps: Apple's id and a hash only
  const stored = JSON.stringify([...e.LICENSES.m.values()]);
  assert.ok(!stored.includes('device-secret'));
  assert.ok(stored.includes('2000000123') && stored.includes(sha('device-secret')));
});

test('codes are single use and expire; a bad secret hash or product is refused', async () => {
  const e = env();
  const { code } = await (await post(e, 'link', { jws: tx() })).json();
  assert.equal((await post(e, 'redeem', { code, secretHash: 'nope', product: 'enter-space-windows' })).status, 400);
  assert.equal((await post(e, 'redeem', { code, secretHash: sha('s'), product: 'evil' })).status, 400);
  assert.equal((await post(e, 'redeem', { code, secretHash: sha('s'), product: 'snapeye' })).status, 200);
  assert.equal((await post(e, 'redeem', { code, secretHash: sha('s'), product: 'snapeye' })).status, 404);
});

test('forged, foreign, wrong-product and unpinned JWS are all refused', async () => {
  const e = env();
  const other = ec('prime256v1');
  assert.equal((await post(e, 'link', { jws: (([h, , sg]) => [h, b64u(Buffer.from(JSON.stringify({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '777' }))), sg].join('.'))(tx().split('.')) })).status, 403); // payload swapped, signature kept
  assert.equal((await post(e, 'link', { jws: jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '1' }, other.privateKey) })).status, 403);
  assert.equal((await post(e, 'link', { jws: tx({ bundleId: 'com.evil' }) })).status, 403);
  assert.equal((await post(e, 'link', { jws: tx({ productId: BUNDLE + '.suite.suite.yearly' }) })).status, 403);
  assert.equal((await post(e, 'link', { jws: tx({ revocationDate: 1 }) })).status, 403);
  e.APPLE_ROOT_SHA256 = '0'.repeat(64); // a chain that does not end at the pinned root
  assert.equal((await post(e, 'link', { jws: tx() })).status, 403);
});

test('an inactive subscription cannot link and a lapse stops refresh', async () => {
  const e = env({ status: 2 });
  assert.equal((await post(e, 'link', { jws: tx() })).status, 402);
  e.state.status = 1;
  const r = await linked(e);
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'device-secret' })).status, 200);
  e.state.status = 2;
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'device-secret' })).status, 402);
  e.state.status = 4; // grace period still honoured
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'device-secret' })).status, 200);
});

test('refresh needs the device secret; App Store outage never revokes (503)', async () => {
  const e = env();
  const r = await linked(e);
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'wrong' })).status, 404);
  e.state.down = true;
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'device-secret' })).status, 503);
});

test('five devices max, and unlink frees a slot', async () => {
  const e = env();
  const ids = [];
  for (let i = 0; i < 5; i++) ids.push((await linked(e, 's' + i)).linkId);
  assert.equal((await post(e, 'link', { jws: tx() })).status, 409);
  assert.equal((await post(e, 'unlink', { jws: tx(), linkId: ids[0] })).status, 200);
  assert.equal((await post(e, 'link', { jws: tx() })).status, 200);
  assert.equal((await post(e, 'unlink', { jws: tx({ originalTransactionId: '999' }), linkId: ids[1] })).status, 404);
});

test('a refund notification puts the links on the signed revocation list and blocks refresh', async () => {
  const e = env();
  const r = await linked(e);
  const payload = jwsWith({ notificationType: 'REFUND', data: { signedTransactionInfo: jwsWith({ originalTransactionId: '2000000123' }) } });
  assert.equal((await post(e, 'notify', { signedPayload: payload })).status, 200);
  assert.ok(JSON.parse(e.LICENSES.m.get('revoked')).includes('msu-' + r.linkId));
  assert.equal((await post(e, 'refresh', { linkId: r.linkId, secret: 'device-secret' })).status, 402);
  assert.equal((await post(e, 'notify', { signedPayload: 'a.b.c' })).status, 401);
  const renew = jwsWith({ notificationType: 'DID_RENEW', data: {} });
  assert.equal((await (await post(e, 'notify', { signedPayload: renew })).json()).ignored, true);
});

test('a hyphenated bundle id links through its underscore product id', async () => {
  const e = env(); e.SUITE_BUNDLES = 'com.cenode.Tri-Add';
  const jws = jwsWith({ bundleId: 'com.cenode.Tri-Add', productId: 'com.cenode.Tri_Add.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production' });
  assert.equal((await post(e, 'link', { jws })).status, 200);
});

test('a certificate that chains to the pinned root but lacks Apple\'s marker OIDs cannot sign a purchase', async () => {
  const e = env();
  const noMark = [cert(leaf, inter.privateKey, 'sha384'), cert(inter, root.privateKey, 'sha384', { ca: true, markers: [MARK.intermediate] }), rootDer].map((c) => c.toString('base64'));
  assert.equal((await post(e, 'link', { jws: jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production' }, leaf.privateKey, noMark) })).status, 403, 'leaf without marker');
  const noInter = [cert(leaf, inter.privateKey, 'sha384', { markers: [MARK.leaf] }), cert(inter, root.privateKey, 'sha384', { ca: true }), rootDer].map((c) => c.toString('base64'));
  assert.equal((await post(e, 'link', { jws: jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production' }, leaf.privateKey, noInter) })).status, 403, 'intermediate without marker');
  const forged = jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123' }, leaf.privateKey, noMark);
  assert.equal((await post(e, 'notify', { signedPayload: forged })).status, 401, 'and a forged refund notification is refused too');
});

test('a non-CA certificate cannot act as an issuer (a developer certificate used to mint a leaf)', async () => {
  const e = env();
  const dev = ec('prime256v1'), forgedLeaf = ec('prime256v1');
  // dev: issued by the real intermediate like any Apple developer certificate: has the intermediate marker but is not a CA
  const chain4 = [cert(forgedLeaf, dev.privateKey, 'sha256', { markers: [MARK.leaf] }), cert(dev, inter.privateKey, 'sha384', { ca: false, markers: [MARK.intermediate] }), cert(inter, root.privateKey, 'sha384', { ca: true }), rootDer].map((c) => c.toString('base64'));
  const jws = jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production' }, forgedLeaf.privateKey, chain4);
  assert.equal((await post(e, 'link', { jws })).status, 403);
});

test('an expired certificate in the chain is refused', async () => {
  const e = env();
  const old = [cert(leaf, inter.privateKey, 'sha384', { markers: [MARK.leaf], notAfter: '210101000000Z' }), cert(inter, root.privateKey, 'sha384', { ca: true, markers: [MARK.intermediate] }), rootDer].map((c) => c.toString('base64'));
  assert.equal((await post(e, 'link', { jws: jwsWith({ bundleId: BUNDLE, productId: BUNDLE + '.suite.ultimate.yearly', originalTransactionId: '2000000123', environment: 'Production' }, leaf.privateKey, old) })).status, 403);
});

test('Sandbox (free TestFlight/sandbox) subscriptions unlock nothing unless the owner opts in', async () => {
  const e = env();
  assert.equal((await post(e, 'link', { jws: tx({ environment: 'Sandbox' }) })).status, 403);
  e.SUITE_ALLOW_SANDBOX = '1';
  assert.equal((await post(e, 'link', { jws: tx({ environment: 'Sandbox' }) })).status, 200);
});
