// Merchant-of-record adapters. Each turns a verified webhook into one of
// { type: 'paid', orderId, email, items: [productKey] } | { type: 'refund', orderId } | null.
// The merchant of record is the seller: it takes payment, handles VAT/sales
// tax and EU trader duties, and issues refunds. We only mint keys.

const enc = new TextEncoder();
const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');

async function hmacHex(secret, data) {
  const k = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return hex(await crypto.subtle.sign('HMAC', k, enc.encode(data)));
}

function safeEqual(a, b) {
  if (a.length !== b.length) return false;
  let d = 0;
  for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

// Lemon Squeezy: X-Signature = hex HMAC-SHA256(secret, rawBody); event in X-Event-Name.
export const lemonsqueezy = {
  name: 'lemonsqueezy',
  async verify(req, raw, env) {
    if (!env.LS_WEBHOOK_SECRET) return false; // never verify against an empty key
    const sig = req.headers.get('x-signature') || '';
    return safeEqual(sig, await hmacHex(env.LS_WEBHOOK_SECRET, raw));
  },
  parse(req, body) {
    const ev = req.headers.get('x-event-name') || body?.meta?.event_name;
    const a = body?.data?.attributes || {};
    // The UUID identifier, not the sequential numeric id: /claim treats the order id as the secret.
    const orderId = String(a.identifier || '');
    if (!/^[0-9a-f-]{32,40}$/i.test(orderId)) return null;
    if (a.test_mode === true || body?.meta?.test_mode === true) return null; // a test-mode order never mints or revokes a real key
    if (ev === 'order_created' && a.status === 'paid') {
      const variant = String(a.first_order_item?.variant_id || '');
      return { type: 'paid', orderId: 'ls-' + orderId, email: a.user_email || '', items: [variant] };
    }
    if (ev === 'order_refunded') return { type: 'refund', orderId: 'ls-' + orderId };
    return null;
  },
};

// Paddle Billing: Paddle-Signature "ts=...;h1=..." with h1 = HMAC-SHA256(secret, ts + ":" + rawBody).
export const paddle = {
  name: 'paddle',
  async verify(req, raw, env) {
    if (!env.PADDLE_WEBHOOK_SECRET) return false; // never verify against an empty key
    const header = req.headers.get('paddle-signature') || '';
    const parts = Object.fromEntries(header.split(';').map((p) => p.split('=')));
    if (!parts.ts || !parts.h1) return false;
    if (Math.abs(Date.now() / 1000 - Number(parts.ts)) > 300) return false; // replay window
    return safeEqual(parts.h1, await hmacHex(env.PADDLE_WEBHOOK_SECRET, parts.ts + ':' + raw));
  },
  parse(_req, body) {
    const d = body?.data || {};
    if (body?.event_type === 'transaction.completed') {
      return { type: 'paid', orderId: 'pd-' + d.id, email: d.customer_email || '', items: (d.items || []).map((i) => i.price?.id || i.price_id).filter(Boolean) };
    }
    if (body?.event_type === 'adjustment.updated' && d.action === 'refund' && d.status === 'approved' && d.transaction_id) {
      return { type: 'refund', orderId: 'pd-' + d.transaction_id };
    }
    return null;
  },
};

export const providers = { lemonsqueezy, paddle };
