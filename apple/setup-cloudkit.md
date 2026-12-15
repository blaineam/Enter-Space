# CloudKit Setup — Apple TV Unlock Notifications

One-time manual setup so the Apple TV "Show Hidden Remotes" flow can
fire local notifications on iPhone / Mac with **Approve / Deny**
actions even when the receiving app is force-quit.

The push pipeline rides Apple's CloudKit (not a server you operate):
the Apple TV writes a `TVUnlockRequest` `CKRecord` to your private
CloudKit database, Apple's servers wrap it as an APNs silent push,
and the iPhone / Mac wakes long enough to post the local notification.

## What's already handled in code

These pieces ship in 5.2.0 and don't need any manual configuration:

- CloudKit entitlement on main app + tvOS (`com.apple.developer.icloud-services` includes `CloudKit`)
- `aps-environment` on main app + tvOS for APNs delivery
- `remote-notification` `UIBackgroundModes` on iOS for silent-push wake
- `CKQuerySubscription` registration on iOS / macOS (`TVUnlockCloudKit.registerSubscriptionIfNeeded`)
- Record publish + fetch from tvOS (`TVUnlockCloudKit.publishRequest`)
- Silent-push handler that posts the local notification (`TVUnlockCloudKit.handleRemoteNotification`)
- App delegate adapters: `IOSPushDelegate` (iOS), the macOS `AppDelegate` extension

## What you have to do once, by hand

### Step 1 — Run a dev build that triggers the first record write

CloudKit's **Development** environment auto-infers the record schema
from the first write. Until that happens there's nothing for the
console to show.

```bash
# Install the latest Debug build on your Apple TV
xcodebuild -project EnterSpace.xcodeproj \
  -scheme EnterSpaceTV \
  -destination 'generic/platform=tvOS' \
  -configuration Debug \
  -derivedDataPath /tmp/tvos-build \
  -allowProvisioningUpdates \
  build

xcrun devicectl device install app \
  --device CA37EB90-DF94-5245-B1BC-697D1F62FD6E \
  /tmp/tvos-build/Build/Products/Debug-appletvos/EnterSpaceTV.app
```

On the Apple TV: tap into Home → tap "Show Hidden Remotes" on any
remote (or the menu). That fires `TVUnlockCloudKit.publishRequest()`
which writes the first `TVUnlockRequest` record. From then on the
record type exists in your dev environment's schema.

### Step 2 — Add the Queryable index on `deviceId`

`CKQuerySubscription` requires at least one queryable field on its
record type. The dev environment's auto-schema **creates the fields
but doesn't mark them queryable** — without this index the subscription
registration silently fails with `serverRejectedRequest` and silent
push never fires.

1. Visit <https://icloud.developer.apple.com>
2. CloudKit Console → select container `iCloud.com.blainemiller.ReSpace`
3. Environment: **Development**
4. Schema → Record Types → **TVUnlockRequest**
5. Click the `deviceId` field → **Add Index** → Index Type: **Queryable** → Save

While you're here, verify the schema looks right:

| Record Type        | Field         | Type      | Notes                              |
|--------------------|---------------|-----------|------------------------------------|
| `TVUnlockRequest`  | `deviceId`    | String    | Queryable (required, step above)   |
| `TVUnlockRequest`  | `claimedName` | String    | Auto-created from first write      |
| `TVUnlockRequest`  | `expiresAt`   | Date/Time | Auto-created from first write      |
| `TVUnlockLock`     | `deviceId`    | String    | Queryable (required for lock-side subscription) |
| `TVUnlockLock`     | `lockedAt`    | Date/Time | Auto-created from first write      |

The `TVUnlockLock` type carries the reverse-direction signal: when
iPhone/Mac taps Lock, a record gets written matching the TV's
deviceId. The TV's subscription on that record type delivers an APNs
silent push within seconds — far faster than waiting for iCloud KVS
to propagate, which can take 30s-2min.

System fields (`recordName`, `recordType`, `createdTimestamp`, etc.)
appear automatically — leave them alone.

### Step 3 — Promote schema from Development to Production

App Store / TestFlight builds run against the **Production**
environment and won't see anything you only set up in Development.

1. Same CloudKit Console session, same container
2. Schema → **Deploy Schema Changes** (top right)
3. Review the diff. Should show:
   - Add Record Type: `TVUnlockRequest`
   - Add field `deviceId`, `claimedName`, `expiresAt`
   - Add Queryable index on `deviceId`
4. Click **Deploy**

This step is required **once after every schema change**. If you add
or rename a field on `TVUnlockRequest` later, you'll have to
re-deploy.

### Step 4 — Verify the production aps-environment after CI archive

When `Scripts/local-ci-archive.sh` archives for App Store distribution,
Xcode managed signing should swap the entitlement from `development`
to `production`. Sanity-check after the first CI run:

```bash
unzip -p "build/local-ci/ios-export/EnterSpace.ipa" \
  "Payload/EnterSpace.app/embedded.mobileprovision" \
  | security cms -D | plutil -p - | grep aps-environment
```

Expected: `"aps-environment" => "production"`. If it says
`development`, the provisioning profile got out of sync — open the
project in Xcode, let it regenerate, re-archive.

## How to verify it's working

After Steps 1-3:

1. Have an iPhone or Mac signed into the same iCloud account as the
   Apple TV. The app must have been opened at least once on that
   device since the build that includes CloudKit support
   (5.2.0+) — that's when `registerSubscriptionIfNeeded` runs.
2. Force-quit the iPhone or Mac app.
3. On the Apple TV: tap "Show Hidden Remotes".
4. Within a few seconds you should see a notification banner on the
   iPhone or Mac titled **"Apple TV wants to show hidden remotes"**
   with **Approve** / **Deny** actions.
5. Tap **Approve** → Face ID / Touch ID prompts → hidden remotes
   unlock on the Apple TV.

## Troubleshooting

**Symptom**: KVS-observer notification fires when app is alive, but
killed-app push never arrives.
- Likely: missing Queryable index (Step 2) or schema not deployed to
  production (Step 3).
- Check the iPhone / Mac's console log for `[TVUnlockCloudKit]
  subscription install failed:` — a `serverRejectedRequest` is the
  classic missing-index error.

**Symptom**: nothing happens on iPhone / Mac, even when foregrounded.
- The receiving app must have run at least once on this version (5.2.0+)
  so `registerSubscriptionIfNeeded` could install the subscription.
  Open the app, then test again.

**Symptom**: notification arrives but tapping Approve does nothing.
- Action handler runs `LAContext.evaluatePolicy` first. If the user
  bailed out of Face ID / passcode, the unlock token isn't written
  and the TV keeps polling. Re-tap the notification or grant via
  Settings.

**Symptom**: `unknown record type "TVUnlockRequest"` in tvOS console.
- Production schema not deployed. Run Step 3.

**Symptom**: build fails with "Provisioning profile doesn't support
the iCloud.com.blainemiller.ReSpace iCloud Container".
- Build with `-allowProvisioningUpdates` so Xcode regenerates the
  profile to include the CloudKit container. The local-ci script
  passes this flag automatically.

## Why CloudKit, not a server you run

The killed-app push requirement leaves exactly two paths:

1. **Your own APNs server** — provision an APNs cert, build a
   server that watches some external event source (database, Redis,
   etc.) and pushes via APNs.
2. **CloudKit subscriptions + silent push** — write a CKRecord, Apple
   pushes for you.

Option 2 has no infrastructure you own. CloudKit Free Tier gives every
Apple Developer Program member 100 MB of storage, 25K subscriptions,
and ~1 push/sec/subscription — far beyond what this feature uses
(one transient record per unlock attempt, one subscription per
device, both auto-cleaned).
