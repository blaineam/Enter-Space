// Enter Space for Windows: license worker.
//
//   POST /webhook/<provider>  verified MoR webhook -> mint key (paid) or revoke (refund)
//   GET  /claim?order=<id>    the key for an order (shown on the post-checkout page)
//   GET  /revocations         signed list of refunded order ids
//
// Secrets (wrangler secret put): SIGNING_KEY (base64url 32-byte seed),
// LS_WEBHOOK_SECRET and/or PADDLE_WEBHOOK_SECRET. Vars: PRODUCTS, a JSON map from the
// processor's product/variant/price id to the packs it grants, e.g.
//   {"123456":["theater"],"123457":["all"]}
// KV binding: LICENSES.
import { importSeed, mint, signRevocations, maskEmail } from './sign.mjs';
import { providers } from './providers.mjs';
import { handleSuite } from './suite.mjs';

const json = (obj, status = 200, extra = {}) =>
  new Response(JSON.stringify(obj), { status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store', ...extra } });

export async function handle(req, env) {
  const url = new URL(req.url);
  const key = await importSeed(env.SIGNING_KEY);

  if (req.method === 'POST' && url.pathname.startsWith('/webhook/')) {
    const provider = providers[url.pathname.slice('/webhook/'.length)];
    if (!provider) return json({ error: 'unknown provider' }, 404);
    const raw = await req.text();
    if (raw.length > 100_000 || !(await provider.verify(req, raw, env))) return json({ error: 'bad signature' }, 401);
    let body;
    try { body = JSON.parse(raw); } catch { return json({ error: 'bad json' }, 400); }
    const ev = provider.parse(req, body);
    if (!ev) return json({ ok: true, ignored: true });

    if (ev.type === 'refund') {
      const list = JSON.parse((await env.LICENSES.get('revoked')) || '[]');
      if (!list.includes(ev.orderId)) list.push(ev.orderId);
      await env.LICENSES.put('revoked', JSON.stringify(list));
      return json({ ok: true, revoked: ev.orderId });
    }
    // Idempotent: a redelivered webhook returns the key it already minted.
    const existing = await env.LICENSES.get('order:' + ev.orderId);
    if (existing) return json({ ok: true, existing: true });
    const map = JSON.parse(env.PRODUCTS || '{}');
    const features = ev.items.flatMap((i) => map[i] || []);
    if (!features.length) return json({ error: 'no pack matches this purchase', items: ev.items }, 422);
    const token = await mint(key, { id: ev.orderId, features, holder: maskEmail(ev.email) });
    await env.LICENSES.put('order:' + ev.orderId, token);
    return json({ ok: true, minted: ev.orderId });
  }

  if (req.method === 'GET' && url.pathname === '/claim') {
    const order = url.searchParams.get('order') || '';
    // Order ids are unguessable (UUID / Paddle txn ids), never sequential numbers, and only reach
    // the buyer's checkout redirect and receipt. Treat the id as the secret.
    if (!/^[A-Za-z0-9_-]{16,64}$/.test(order)) return json({ error: 'bad order' }, 400);
    const token = (await env.LICENSES.get('order:' + order)) || (await env.LICENSES.get('order:ls-' + order)) || (await env.LICENSES.get('order:pd-' + order));
    if (!token) return json({ error: 'not ready yet, try again in a minute' }, 404);
    return json({ key: token });
  }

  if (url.pathname.startsWith('/suite/')) return handleSuite(req, env, url, key);

  if (req.method === 'GET' && url.pathname === '/revocations') {
    const list = JSON.parse((await env.LICENSES.get('revoked')) || '[]');
    return new Response(await signRevocations(key, list), { headers: { 'content-type': 'text/plain', 'cache-control': 'public, max-age=300' } });
  }
  return json({ error: 'not found' }, 404);
}

export default { fetch: (req, env) => handle(req, env).catch((e) => json({ error: 'server error' }, 500)) };
