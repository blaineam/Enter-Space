# license-worker: superseded, do not deploy

This is the first licensing design for the Windows edition: a Cloudflare Worker that turns Lemon Squeezy and Paddle webhooks into
`ESL1` keys, plus `/suite/*` routes that link an Apple Miller Suite Ultimate subscription to a Windows device.

**It is not the live path and it is not deployed.** Windows purchases, trials, Lifetime-owner links and Miller Suite Ultimate are
handled by the shared **Licensing service** (Stripe, `licensed.wemiller.com`, test at `licensed-test.wemiller.com`). The app reaches
it through `internal/license/endpoints.json` and pins its public keys. Nothing in the app calls this worker.

Decided 2026-12-14: leave it undeployed. It has no KV namespace, no product ids, no signing key and no webhook secrets, and deploying
it would only add a second, unused public endpoint.

## Why the code is still here

- `test/` holds the golden vector the Go verifier (`internal/license`) is checked against, so the `ESL1` format stays compatible
  between the JavaScript signer and the Go verifier.
- `src/suite.mjs` is the reference for the Apple JWS chain checks (Apple marker OIDs, CA flags, validity dates, Sandbox opt-in) that
  were ported into the Licensing service. See `SECURITY-AUDIT.md`.

## If you ever do need it

Treat it as a new deployment: create the KV namespace, fill `PRODUCTS`, set `SIGNING_KEY` and the processor's webhook secret as
Worker secrets, and run its tests (`node --test test/`) first. Keep `SUITE_ALLOW_SANDBOX` unset in production.
