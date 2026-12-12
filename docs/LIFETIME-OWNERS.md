# Mac/iOS Lifetime owners get every Windows pack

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

## Flow (reuses the Ultimate link pattern in `suite.mjs`)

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

Limits: at most 3 Windows installs per Lifetime purchase (matches `MAX_LINKS`); the owner
can unlink from the Mac app. One `originalTransactionId` never mints more than one
entitlement (idempotent), and Family Sharing recipients are accepted only if Apple marks the
transaction `ownershipType: FAMILY_SHARED` and we choose to allow it (decision: default off).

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
  single use and expires; fourth install → 409; same transaction twice → same entitlement.
- Windows: Go test that a licence minted for `lifetime-owner` unlocks every pack route and
  that a revoked one returns 402; UI click-through step "claim a Lifetime code" against a
  stubbed service (extend `cloudsim`-style fake, no live Apple or Stripe).
- Apple side: sandbox test with a StoreKit-signed Lifetime transaction before any live use.

## Needs the owner

- Where the code lives: the shared Licensing service (preferred; needs its Apple root and
  App Store key configured) or the existing ES worker `/suite/*` pattern. Not both.
- Family Sharing recipients: allowed or not (default: not).
- Confirm install limit (3).
