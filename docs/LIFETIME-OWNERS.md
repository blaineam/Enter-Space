# Mac/iOS Lifetime owners get every Windows pack

Decisions (owner, 2026-12-12): the code and licence issuance live in the shared Licensing
service (the Cloudflare Worker design), not the old Miller Suite / Lemon Squeezy worker;
Family Sharing recipients do **not** count; 10 Windows installs per Lifetime purchase.

Decision (owner, 2026-12-12): anyone who bought Enter Space **Lifetime** on the Mac/iOS
App Store gets the `all` entitlement on Windows at no extra charge. Design only; nothing
here is built or deployed. Subscription options for the packs are not planned until asked.

## What proves ownership

The Lifetime purchase is a non-consumable, product `com.blainemiller.ReSpace.lifetime`,
bundle `com.blainemiller.ReSpace`. Apple signs every transaction as a JWS (ES256, `x5c`
chain to Apple Root CA G3). Two facts are proven, and both must hold:

1. **The transaction is genuine**: verify the JWS chain to the pinned Apple root
   (`verifyAppleJWS` in `server/license-worker/src/suite.mjs` does exactly this), then
   check `bundleId`, `productId` and that `revocationDate` is absent.
2. **It is still not refunded**: ask the App Store Server API
   (`GET /inApps/v1/transactions/{transactionId}`, or order lookup) and require no
   revocation. A lifetime purchase has no expiry, so there is no renewal to watch; refunds
   arrive as ASN V2 `REFUND` and `REVOKE`, which the Licensing service already handles.

The Mac/iOS app sends the signed transaction (`Transaction.currentEntitlements` /
`AppTransaction` is not enough on its own: `AppTransaction` proves a download, not a
purchase, so it must not be used). The app never sees a licence key it could leak: it only
asks for a one-time code.

## Flow (the Ultimate link pattern in `suite.mjs`, built in the Licensing service)

1. Mac/iOS app, Settings → "Unlock Windows packs": sends the Lifetime transaction JWS to
   `POST /v1/link/apple` (service/app route) with the account's `apple_account_token`.
2. The service verifies as above, records the entitlement `{product: enterspace-light,
   plan: lifetime-owner, features: [all], source: apple, source_ref: originalTransactionId}`
   and returns a single-use code `XXXX-XXXX` (10 minute life).
3. Windows app, Settings → "I own Enter Space Lifetime": enters the code. It posts
   `/v1/claim`-style `{code, app}`; the service burns the code and issues a normal signed
   licence for `all` (`ESL1.…`, verified offline by the daemon exactly like a purchased key).
4. Refresh in the background like any licence. A refund flips the entitlement to
   `refunded`; the revocation list removes it within the usual window (licence ≤ 14 days,
   7 days offline grace).

Limits: at most 10 Windows installs per Lifetime purchase; the owner can unlink from the Mac
app. One `originalTransactionId` never mints more than one entitlement (idempotent).
A transaction with `ownershipType: FAMILY_SHARED` is rejected (403 `family_shared`).

## What the Windows app needs

- Settings gets a second activation path next to the licence-key box: "I own Enter Space
  Lifetime (Mac/iOS)". Same 9-language optional-support note; the `locked` view's buy link
  stays.
- The daemon needs no new gate: the result is an ordinary `all` licence, so every
  `requires()` route and 402 test already covers it.

## Tests to write when wiring

- Service: genuine Lifetime JWS → code → claim → `all` licence; wrong bundle, wrong
  product, expired cert chain, tampered payload, `revocationDate`, a Ultimate/other-app
  transaction → 403; refunded after issue → licence appears on the revocation list; code is
  single use and expires; eleventh install → 409; Family Shared transaction → 403; same transaction twice → same entitlement.
- Windows: Go test that a licence minted for `lifetime-owner` unlocks every pack route and
  that a revoked one returns 402; UI click-through step "claim a Lifetime code" against a
  stubbed service (extend `cloudsim`-style fake, no live Apple or Stripe).
- Apple side: sandbox test with a StoreKit-signed Lifetime transaction before any live use.

## Needed from the Licensing service

- Endpoints: `POST /v1/link/apple` for product `enterspace-light` (Lifetime JWS →
  `{code, ttl}`), `POST /v1/claim` accepting `{code, app}` (not only a Stripe `session_id`),
  `DELETE`/unlink of an install, entitlement `lifetime-owner` → features `[all]`.
- Catalog: product `enterspace-light`, plan `lifetime-owner`, `features: ["all"]`,
  `appleProductIds: ["com.blainemiller.ReSpace.lifetime"]`, bundle `com.blainemiller.ReSpace`,
  install limit 10. ES licence prefix and the Ed25519 public key the Go daemon embeds.
- Config: Apple Root CA G3 (`APPLE_ROOT_CERT_FILES`) and an App Store Server API key
  (`.p8`, key id, issuer id) for the transaction revocation lookup. Owner supplies the key.

## Status

The Windows side is built: `internal/license/client.go` (`ClaimCode`, `ListInstalls`, `Unlink`), `/api/license/redeem|installs|unlink`, the Settings box "Use Lifetime code" and the installs list, all tested against a stub of the service. The service side (section 5.1 of its design) and the owner's Apple key are still needed before it can run for real.
