// Mints license keys in the exact format internal/license verifies (see
// internal/license/license.go). Ed25519 via WebCrypto, no dependencies.

const PRODUCT = 'enter-space-windows';
const KNOWN = ['theater', 'photos', 'music', 'doppel', 'inspector'];

export const b64u = (bytes) => btoa(String.fromCharCode(...new Uint8Array(bytes))).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
const fromB64u = (s) => Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0));

// PKCS#8 wrapper for a raw 32-byte Ed25519 seed.
const PKCS8_PREFIX = Uint8Array.from([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]);

export async function importSeed(seedB64u) {
  const seed = fromB64u(seedB64u.trim());
  if (seed.length !== 32) throw new Error('signing key must be a 32-byte seed');
  const der = new Uint8Array(PKCS8_PREFIX.length + 32);
  der.set(PKCS8_PREFIX); der.set(seed, PKCS8_PREFIX.length);
  return crypto.subtle.importKey('pkcs8', der, { name: 'Ed25519' }, false, ['sign']);
}

export function normalize(features) {
  const out = [...new Set(features)].filter((f) => f === 'all' || KNOWN.includes(f));
  return out.sort();
}

// Keys are signed over the exact ASCII of "ESL1.<claims>", like the Go side.
// Field order does not matter to the verifier, which re-reads the JSON.
export async function mint(key, { id, features, holder = '', expires = 0, issued = Math.floor(Date.now() / 1000), product = PRODUCT }) {
  const f = normalize(features);
  if (!id || !f.length) throw new Error('id and at least one known feature are required');
  const claims = { v: 1, id, p: product, f, iat: issued };
  if (expires) claims.exp = expires;
  if (holder) claims.h = holder;
  const payload = 'ESL1.' + b64u(new TextEncoder().encode(JSON.stringify(claims)));
  const sig = await crypto.subtle.sign('Ed25519', key, new TextEncoder().encode(payload));
  return payload + '.' + b64u(sig);
}

export async function signRevocations(key, ids, issued = Math.floor(Date.now() / 1000)) {
  const payload = 'ESLR1.' + b64u(new TextEncoder().encode(JSON.stringify({ iat: issued, ids })));
  const sig = await crypto.subtle.sign('Ed25519', key, new TextEncoder().encode(payload));
  return payload + '.' + b64u(sig);
}

// "jane.doe@example.com" -> "j***@example.com": enough to recognise, not to harvest.
export function maskEmail(email = '') {
  const [u, d] = String(email).split('@');
  if (!u || !d) return '';
  return u[0] + '***@' + d;
}
