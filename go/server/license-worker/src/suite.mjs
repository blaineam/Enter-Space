// Miller Suite Ultimate: an iOS subscription unlocks the Windows/Android apps.
//
//   POST /suite/link     { jws }                         iOS app -> short link code (10 min)
//   POST /suite/redeem   { code, secretHash, product }   Windows/Android -> { linkId, token }
//   POST /suite/refresh  { linkId, secret }              ~weekly -> fresh 35 day token, or 402 when lapsed
//   POST /suite/unlink   { jws, linkId }                 iOS app removes a device
//   POST /suite/notify   { signedPayload }               App Store Server Notifications V2 (refund/revoke)
//
// Privacy: the only identifiers kept are Apple's originalTransactionId and a SHA-256 of a random
// device secret. No email, name, IP, device name or Apple account data is read, logged or stored.
// Apple is the authority: the posted JWS only proves the caller holds a real transaction (so ids
// cannot be guessed); status always comes from the App Store Server API.
//
// Secrets (wrangler secret put): APPLE_KEY_P8 (PEM), APPLE_KEY_ID, APPLE_ISSUER_ID, APPLE_ROOT_SHA256
// (hex SHA-256 of Apple Root CA G3, DER). Vars: SUITE_BUNDLES (comma list of app bundle ids that sell
// Ultimate), SUITE_PRODUCTS (comma list of product claims a token may be minted for).
// Inert until those exist: every /suite route answers 503.
import { mint, b64u } from './sign.mjs';

const TTL_DAYS = 35;
const CODE_TTL = 600;
const MAX_LINKS = 5;
const ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; // no 0 O 1 I L
const enc = new TextEncoder();

const json = (obj, status = 200) => new Response(JSON.stringify(obj), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store' } });
const list = (s) => String(s || '').split(',').map((x) => x.trim()).filter(Boolean);
const sha256hex = async (data) => [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map((b) => b.toString(16).padStart(2, '0')).join('');
const fromB64 = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));

function safeEqual(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

// ---- minimal DER, enough to read an X.509 certificate's public key and signature ----
function node(buf, off) {
  const tag = buf[off];
  let len = buf[off + 1], hdr = 2;
  if (len & 0x80) { const n = len & 0x7f; len = 0; for (let i = 0; i < n; i++) len = len * 256 + buf[off + 2 + i]; hdr = 2 + n; }
  return { tag, start: off, body: off + hdr, end: off + hdr + len };
}
function kids(buf, n) { const out = []; for (let o = n.body; o < n.end;) { const c = node(buf, o); out.push(c); o = c.end; } return out; }
const hexOf = (buf, a, b) => [...buf.slice(a, b)].map((x) => x.toString(16).padStart(2, '0')).join('');

const OID_SHA256 = '2a8648ce3d040302', OID_SHA384 = '2a8648ce3d040303';
const CURVES = { '2a8648ce3d030107': ['P-256', 32], '2b81040022': ['P-384', 48] };

const oidHex = (buf, n) => hexOf(buf, n.body, n.end);
function derTime(buf, n) {
  const s = String.fromCharCode(...buf.slice(n.body, n.end));
  const m = n.tag === 0x17 ? /^(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)Z$/.exec(s) : n.tag === 0x18 ? /^(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)Z$/.exec(s) : null;
  if (!m) throw new Error('bad certificate time');
  const yy = Number(m[1]);
  return Date.UTC(n.tag === 0x17 ? (yy >= 50 ? 1900 + yy : 2000 + yy) : yy, Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6]));
}

function parseCert(der) {
  const top = node(der, 0);
  const [tbs, sigAlg, sigBits] = kids(der, top);
  const t = kids(der, tbs);
  const base = t[0].tag === 0xa0 ? 1 : 0;
  const spki = t[base + 5];
  const validity = kids(der, t[base + 3]);
  const notBefore = derTime(der, validity[0]), notAfter = derTime(der, validity[1]);
  // Extensions: [3] EXPLICIT SEQUENCE OF Extension. Collect every OID and the basicConstraints cA flag.
  const extOids = new Set(); let isCa = false;
  for (const x of t.slice(base + 6)) {
    if (x.tag !== 0xa3) continue;
    for (const ext of kids(der, kids(der, x)[0])) {
      const e = kids(der, ext);
      const id = oidHex(der, e[0]);
      extOids.add(id);
      if (id === '551d13') { // 2.5.29.19 basicConstraints
        const body = e[e.length - 1]; // OCTET STRING wrapping the BasicConstraints SEQUENCE
        const bc = kids(der, node(der, body.body));
        isCa = bc.length > 0 && bc[0].tag === 0x01 && der[bc[0].body] !== 0;
      }
    }
  }
  const [algId, keyBits] = kids(der, spki);
  const curveOid = node(der, kids(der, algId)[1].start);
  const curve = CURVES[hexOf(der, curveOid.body, curveOid.end)];
  const hashOid = hexOf(der, kids(der, sigAlg)[0].body, kids(der, sigAlg)[0].end);
  if (!curve || (hashOid !== OID_SHA256 && hashOid !== OID_SHA384)) throw new Error('unsupported certificate');
  // DER ECDSA-Sig-Value -> fixed-width r||s, the form WebCrypto verifies.
  const sig = der.slice(sigBits.body + 1, sigBits.end);
  const [r, s] = kids(sig, node(sig, 0)).map((n) => sig.slice(n.body, n.end));
  return {
    tbs: der.slice(tbs.start, tbs.end),
    spki: der.slice(spki.start, spki.end),
    curve: curve[0],
    hash: hashOid === OID_SHA384 ? 'SHA-384' : 'SHA-256',
    size: curve[1],
    rs: [r, s],
    notBefore, notAfter, extOids, isCa,
  };
}
// The signature's width follows the issuer's curve (a P-256 leaf is signed by a P-384 intermediate).
function rawSig([r, s], size) {
  const fix = (x) => { while (x.length > size && x[0] === 0) x = x.slice(1); const o = new Uint8Array(size); o.set(x, size - x.length); return o; };
  const o = new Uint8Array(size * 2); o.set(fix(r)); o.set(fix(s), size); return o;
}
const importPub = (c) => crypto.subtle.importKey('spki', c.spki, { name: 'ECDSA', namedCurve: c.curve }, false, ['verify']);

// Apple marks the certificates it issues for App Store signing with private marker OIDs (leaf 1.2.840.113635.100.6.11.1, intermediate
// 1.2.840.113635.100.6.2.1), the same check Apple's app-store-server-library makes. Without them any certificate that chains to Apple's
// root (other Apple programs issue ECDSA P-256 certificates under it) could sign a purchase or a refund notification.
const MARKER_LEAF = '2a864886f76364060b01', MARKER_INTERMEDIATE = '2a864886f76364060201'; // DER bodies of 1.2.840.113635.100.6.11.1 and 1.2.840.113635.100.6.2.1

// Each certificate is signed by the next; the last must be exactly the pinned Apple root. Every certificate must be valid now, every
// certificate above the leaf must be a CA, the leaf must not be, and the leaf and intermediate must carry Apple's markers.
async function verifyChain(x5c, pinnedHex, nowMs = Date.now()) {
  if (x5c.length < 3 || x5c.length > 4 || !pinnedHex) return null;
  const ders = x5c.map((c) => Uint8Array.from(atob(c), (ch) => ch.charCodeAt(0)));
  if (!safeEqual(await sha256hex(ders[ders.length - 1]), pinnedHex.toLowerCase())) return null;
  const certs = ders.map(parseCert);
  if (!certs.every((c) => c.notBefore <= nowMs && nowMs <= c.notAfter)) return null;
  if (certs[0].isCa || !certs.slice(1).every((c) => c.isCa)) return null;
  if (!certs[0].extOids.has(MARKER_LEAF) || !certs[1].extOids.has(MARKER_INTERMEDIATE)) return null;
  for (let i = 0; i < certs.length - 1; i++) {
    const issuer = await importPub(certs[i + 1]);
    if (!(await crypto.subtle.verify({ name: 'ECDSA', hash: certs[i].hash }, issuer, rawSig(certs[i].rs, certs[i + 1].size), certs[i].tbs))) return null;
  }
  return certs[0];
}

// Verifies an Apple-signed JWS (chain to the pinned root, ES256) and returns its payload.
export async function verifyAppleJWS(token, env) {
  try {
    const [h, p, s] = String(token).split('.');
    if (!h || !p || !s) return null;
    const header = JSON.parse(new TextDecoder().decode(fromB64(h)));
    if (header.alg !== 'ES256' || !Array.isArray(header.x5c)) return null;
    const leaf = await verifyChain(header.x5c, env.APPLE_ROOT_SHA256);
    if (!leaf || leaf.curve !== 'P-256') return null;
    const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, await importPub(leaf), fromB64(s), enc.encode(h + '.' + p));
    return ok ? JSON.parse(new TextDecoder().decode(fromB64(p))) : null;
  } catch (e) { if (globalThis.__SUITE_DEBUG) console.error(e); return null; }
}

// ---- App Store Server API ----
async function appleJWT(env) {
  const pem = env.APPLE_KEY_P8.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '');
  const key = await crypto.subtle.importKey('pkcs8', fromB64(pem), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const now = Math.floor(Date.now() / 1000);
  const head = b64u(enc.encode(JSON.stringify({ alg: 'ES256', kid: env.APPLE_KEY_ID, typ: 'JWT' })));
  const body = b64u(enc.encode(JSON.stringify({ iss: env.APPLE_ISSUER_ID, iat: now, exp: now + 300, aud: 'appstoreconnect-v1', bid: list(env.SUITE_BUNDLES)[0] })));
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, enc.encode(head + '.' + body));
  return head + '.' + body + '.' + b64u(sig);
}

// Returns { active, tier, expires } or null when Apple cannot be reached or does not know the id.
// Status codes: 1 active, 2 expired, 3 billing retry, 4 grace period, 5 revoked.
export async function appleStatus(env, originalTransactionId, environment) {
  const f = env.APPLE_FETCH || fetch;
  const host = environment === 'Sandbox' ? 'api.storekit-sandbox.itunes.apple.com' : 'api.storekit.itunes.apple.com';
  let res;
  try {
    res = await f(`https://${host}/inApps/v1/subscriptions/${encodeURIComponent(originalTransactionId)}`, { headers: { authorization: 'Bearer ' + (await appleJWT(env)) } });
  } catch { return null; }
  if (!res.ok) return null;
  const data = await res.json();
  for (const group of data.data || []) for (const t of group.lastTransactions || []) {
    if (String(t.originalTransactionId) !== String(originalTransactionId)) continue;
    const info = JSON.parse(new TextDecoder().decode(fromB64(String(t.signedTransactionInfo).split('.')[1])));
    const tier = String(info.productId || '').split('.').slice(-2, -1)[0];
    return { active: t.status === 1 || t.status === 4, tier, expires: info.expiresDate || 0 };
  }
  return null;
}

// ---- helpers ----
function newCode() {
  // Rejection sampling: skip bytes past the largest multiple of the alphabet size, so no character is favoured.
  const limit = 256 - (256 % ALPHABET.length);
  let c = '';
  while (c.length < 8) {
    for (const b of crypto.getRandomValues(new Uint8Array(16))) {
      if (b < limit && c.length < 8) c += ALPHABET[b % ALPHABET.length];
    }
  }
  return c.slice(0, 4) + '-' + c.slice(4);
}
const newLinkId = () => b64u(crypto.getRandomValues(new Uint8Array(12)));
const getJSON = async (env, k) => JSON.parse((await env.LICENSES.get(k)) || 'null');
const putJSON = (env, k, v, opts) => env.LICENSES.put(k, JSON.stringify(v), opts);

async function ultimateSubscriber(jws, env) {
  const p = await verifyAppleJWS(jws, env);
  if (!p || !list(env.SUITE_BUNDLES).includes(p.bundleId)) return null;
  const parts = String(p.productId || '').split('.');
  if (parts.slice(-3, -2)[0] !== 'suite' || parts.slice(-2, -1)[0] !== 'ultimate' || parts.slice(0, -3).join('.') !== p.bundleId.replace(/-/g, '_')) return null;
  if (p.revocationDate) return null;
  // Sandbox purchases are free (TestFlight and sandbox testers get them): they unlock nothing unless the owner opts in for testing.
  if (p.environment === 'Sandbox' && env.SUITE_ALLOW_SANDBOX !== '1') return null;
  return { otid: String(p.originalTransactionId), environment: p.environment === 'Sandbox' ? 'Sandbox' : 'Production' };
}

async function mintFor(env, key, link) {
  const exp = Math.floor(Date.now() / 1000) + TTL_DAYS * 86400;
  return mint(key, { id: 'msu-' + link.id, features: ['all'], holder: 'Miller Suite Ultimate', expires: exp, product: link.product });
}

export async function handleSuite(req, env, url, key) {
  if (!env.APPLE_KEY_P8 || !env.APPLE_KEY_ID || !env.APPLE_ISSUER_ID || !env.APPLE_ROOT_SHA256 || !env.SUITE_BUNDLES) return json({ error: 'not configured' }, 503);
  if (req.method !== 'POST') return json({ error: 'not found' }, 404);
  const raw = await req.text();
  if (raw.length > 20_000) return json({ error: 'too large' }, 413);
  let b;
  try { b = JSON.parse(raw); } catch { return json({ error: 'bad json' }, 400); }
  const route = url.pathname.slice('/suite/'.length);

  if (route === 'link') {
    const sub = await ultimateSubscriber(b.jws, env);
    if (!sub) return json({ error: 'not an Ultimate subscription' }, 403);
    const status = await appleStatus(env, sub.otid, sub.environment);
    if (!status) return json({ error: 'App Store unavailable, try again' }, 503);
    if (!status.active || status.tier !== 'ultimate') return json({ error: 'subscription is not active' }, 402);
    const links = (await getJSON(env, 'sub:' + sub.otid)) || [];
    if (links.length >= MAX_LINKS) return json({ error: 'device limit reached', max: MAX_LINKS }, 409);
    const code = newCode();
    await putJSON(env, 'code:' + code, { otid: sub.otid, environment: sub.environment }, { expirationTtl: CODE_TTL });
    return json({ code, ttl: CODE_TTL });
  }

  if (route === 'redeem') {
    const code = String(b.code || '').toUpperCase().trim();
    const entry = await getJSON(env, 'code:' + code);
    if (!entry) return json({ error: 'code not found or expired' }, 404);
    if (!/^[0-9a-f]{64}$/.test(b.secretHash || '')) return json({ error: 'bad secretHash' }, 400);
    if (!list(env.SUITE_PRODUCTS).includes(b.product)) return json({ error: 'unknown product' }, 400);
    const links = (await getJSON(env, 'sub:' + entry.otid)) || [];
    if (links.length >= MAX_LINKS) return json({ error: 'device limit reached', max: MAX_LINKS }, 409);
    await env.LICENSES.delete('code:' + code); // single use
    const link = { id: newLinkId(), otid: entry.otid, environment: entry.environment, secretHash: b.secretHash, product: b.product, created: Math.floor(Date.now() / 1000) };
    await putJSON(env, 'link:' + link.id, link);
    await putJSON(env, 'sub:' + entry.otid, [...links, link.id]);
    return json({ linkId: link.id, token: await mintFor(env, key, link) });
  }

  if (route === 'refresh') {
    const link = await getJSON(env, 'link:' + String(b.linkId || ''));
    if (!link || !safeEqual(await sha256hex(enc.encode(String(b.secret || ''))), link.secretHash)) return json({ error: 'unknown link' }, 404);
    const status = await appleStatus(env, link.otid, link.environment);
    if (!status) return json({ error: 'App Store unavailable, keep your current token' }, 503);
    if (!status.active || status.tier !== 'ultimate') return json({ error: 'subscription lapsed' }, 402);
    const revoked = JSON.parse((await env.LICENSES.get('revoked')) || '[]');
    if (revoked.includes('msu-' + link.id)) return json({ error: 'subscription refunded' }, 402);
    return json({ token: await mintFor(env, key, link) });
  }

  if (route === 'unlink') {
    const sub = await ultimateSubscriber(b.jws, env);
    const link = sub && (await getJSON(env, 'link:' + String(b.linkId || '')));
    if (!link || link.otid !== sub.otid) return json({ error: 'unknown link' }, 404);
    await env.LICENSES.delete('link:' + link.id);
    await putJSON(env, 'sub:' + sub.otid, ((await getJSON(env, 'sub:' + sub.otid)) || []).filter((x) => x !== link.id));
    return json({ ok: true });
  }

  if (route === 'notify') {
    const n = await verifyAppleJWS(b.signedPayload, env);
    if (!n) return json({ error: 'bad signature' }, 401);
    if (n.notificationType !== 'REFUND' && n.notificationType !== 'REVOKE') return json({ ok: true, ignored: true });
    const tx = n.data && n.data.signedTransactionInfo && JSON.parse(new TextDecoder().decode(fromB64(String(n.data.signedTransactionInfo).split('.')[1])));
    if (!tx) return json({ ok: true, ignored: true });
    const ids = ((await getJSON(env, 'sub:' + tx.originalTransactionId)) || []).map((x) => 'msu-' + x);
    const revoked = JSON.parse((await env.LICENSES.get('revoked')) || '[]');
    for (const id of ids) if (!revoked.includes(id)) revoked.push(id);
    await env.LICENSES.put('revoked', JSON.stringify(revoked));
    return json({ ok: true, revoked: ids.length });
  }
  return json({ error: 'not found' }, 404);
}
