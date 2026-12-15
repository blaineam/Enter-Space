//
//  TVUnlockCloudKit.swift
//  Enter Space
//
//  CloudKit-backed "Apple TV unlock request" pipeline. Lets iPhone /
//  Mac receive a silent APNs push the moment a TV writes an unlock
//  request — even if the receiving app was force-quit. Apple's
//  CloudKit infra (CKQuerySubscription → APNs push) does all the
//  heavy lifting; this app holds no server, no APNs cert, no
//  subscription registry of its own.
//
//  Flow:
//
//    Apple TV:
//      user opens TVHiddenRemotesUnlockPromptView
//      → TVUnlockCloudKit.shared.publishRequest(...) writes a
//        `UnlockRequest` CKRecord to the user's private CloudKit
//        database (zone: default)
//      → also writes to KVS (legacy fast path for when the receiver
//        is already foregrounded — KVS observer beats CloudKit by
//        a couple of seconds in that case)
//
//    iCloud / Apple infra:
//      CloudKit detects the new record matching the iPhone/Mac's
//      registered CKQuerySubscription → wraps it as an APNs silent
//      push → delivers to every subscribed device, regardless of app
//      foreground state
//
//    iPhone / Mac:
//      iOS / macOS receives the silent push and wakes the app in the
//      background (~30s execution budget)
//      → application(_:didReceiveRemoteNotification:fetchCompletionHandler:)
//        forwards to TVUnlockCloudKit.shared.handleRemoteNotification(...)
//      → fetches the matching UnlockRequest records
//      → posts a local UNNotificationRequest with Approve / Deny
//        actions and biometric-required Approve option
//      → calls completion(.newData)
//
//    User taps Approve:
//      → TVUnlockRequestObserver action handler runs the biometric
//        prompt (LAContext) — Approve is .authenticationRequired so
//        the OS already gated it on device-unlock auth, but we ALSO
//        require an explicit biometric/passcode prompt before writing
//        the unlock token. Defense in depth.
//      → on success: TVHiddenRemotesUnlock.unlock(deviceId:) writes
//        the KVS token (which the TV polls)
//      → in both cases: TVUnlockCloudKit.shared.clearRequest(...) +
//        TVHiddenRemotesUnlock.clearUnlockRequest(...) tear down the
//        CKRecord and the KVS request entry
//
//  Schema (one-time CloudKit Dashboard step):
//    Record type: "TVUnlockRequest" (private DB)
//      - deviceId:    String (queryable, indexed)
//      - claimedName: String
//      - expiresAt:   Date (sortable so we can read most-recent first)
//    The first dev-environment write auto-creates this schema. Promote
//    to production once via the Schema → Deploy Schema Changes UI in
//    CloudKit Dashboard.
//

import Foundation
import CloudKit
import Security
#if !os(tvOS)
import UserNotifications
#endif

public final class TVUnlockCloudKit: NSObject {

    public static let shared = TVUnlockCloudKit()

    // MARK: - Schema

    /// Record type for unlock requests. The user creates this in CloudKit
    /// Dashboard via Schema → Deploy Schema Changes on the first
    /// production run; development auto-infers it from the first write.
    public static let recordType = "TVUnlockRequest"

    /// Record type for the reverse-direction "lock now" signal:
    /// iPhone/Mac writes a TVUnlockLock record when the user taps
    /// Lock on a registered TV, CloudKit pushes to that TV's
    /// subscription, the TV reacts instantly (sub-5s typically vs
    /// the 30s-2min iCloud KVS propagation we were hitting).
    public static let lockRecordType = "TVUnlockLock"

    /// Subscription id. CloudKit stores the subscription itself in your
    /// CKDatabase, scoped to your app + device. Re-creating with the
    /// same id is idempotent (CloudKit returns the existing one).
    private static let subscriptionID = "TVUnlockRequestSubscription"
    private static let lockSubscriptionID = "TVUnlockLockSubscription"

    /// CloudKit container identifier — matches the entry in every target's
    /// entitlements file.
    public static let containerIdentifier = "iCloud.com.blainemiller.ReSpace"

    /// Whether the *running binary* actually carries the iCloud container
    /// entitlement.
    ///
    /// `CKContainer(identifier:)` is not a throwing or failable initializer —
    /// it traps the whole process (EXC_BREAKPOINT / SIGTRAP) when the container
    /// id isn't in the running build's entitlements (e.g. a dev build whose
    /// provisioning profile lacks the iCloud capability), and on a simulator
    /// when no iCloud account is signed in. So we must *never* construct it
    /// unless we've confirmed it's safe. Entitlements can't change while the
    /// process is alive, so this is read once.
    private static let hasICloudEntitlement: Bool = {
        #if os(macOS)
        // SecTask entitlement introspection is macOS-only. This is exactly the
        // platform where it matters: dev/Xcode builds are frequently signed
        // without the iCloud container provisioned, which is what traps
        // CKContainer.init.
        guard let task = SecTaskCreateFromSelf(nil),
              let ids = SecTaskCopyValueForEntitlement(
                  task,
                  "com.apple.developer.icloud-container-identifiers" as CFString,
                  nil
              ) as? [String]
        else { return false }
        return ids.contains("iCloud.com.blainemiller.ReSpace")
        #else
        // iOS/tvOS: the SecTask entitlement APIs aren't in the public SDK, and
        // App Store / TestFlight provisioning always carries the iCloud
        // container entitlement. The signed-out case (the only realistic trap
        // here) is handled by the ubiquityIdentityToken check in `container`.
        return true
        #endif
    }()

    /// The CloudKit container, or `nil` when CloudKit isn't usable in this
    /// build/session (missing entitlement, or no signed-in iCloud account).
    /// Computed rather than stored so the singleton's `init` never touches
    /// CloudKit (the original crash site) and so a sign-in that happens after
    /// launch is still picked up; `CKContainer(identifier:)` is itself cheap and
    /// internally cached by CloudKit.
    private var container: CKContainer? {
        // Live-UI-verification suppression: reading `ubiquityIdentityToken`
        // (below) triggers an iCloud account evaluation that raises the
        // "Sign in to Apple Account" modal on an account-less simulator,
        // blocking the whole UI. `registerSubscriptionIfNeeded()` runs at
        // launch, so this accessor was the remaining un-gated iCloud touch
        // that kept the modal appearing under -uiTestNoICloud. Production
        // launches never pass the flag, so behaviour is unchanged there.
        if ICloudKVSGate.isSuppressed { return nil }
        guard Self.hasICloudEntitlement else { return nil }
        // A signed-out account traps CKContainer.init on the simulator; require
        // an iCloud identity token before we ever construct the container.
        guard FileManager.default.ubiquityIdentityToken != nil else { return nil }
        return CKContainer(identifier: Self.containerIdentifier)
    }

    private var privateDB: CKDatabase? { container?.privateCloudDatabase }

    /// Per-device flag so we don't re-create the subscription on every
    /// app launch. CloudKit's CKModifySubscriptionsOperation is
    /// idempotent but expensive (round-trip) — cache the success.
    private static let subscriptionInstalledDefaultsKey = "enter-space-cloudkit-unlock-subscription-installed"
    private static let lockSubscriptionInstalledDefaultsKey = "enter-space-cloudkit-lock-subscription-installed"

    // MARK: - Subscription registration (iPhone/Mac side)

    /// Register the CKQuerySubscription on first launch. Subsequent
    /// launches early-out via the UserDefaults flag. No-op on tvOS
    /// (tvOS publishes requests but doesn't subscribe — it's the
    /// requester, not the responder).
    ///
    /// The subscription fires for every new `TVUnlockRequest` record in
    /// the user's private database. The push payload is silent
    /// (content-available: 1, no alert) because we want to wake the
    /// app and let it decide whether to post a user-visible local
    /// notification — that way the local notification can carry our
    /// Approve / Deny actions and biometric requirement.
    public func registerSubscriptionIfNeeded() {
        #if os(tvOS)
        // tvOS doesn't receive unlock pushes.
        return
        #else
        let defaults = UserDefaults(suiteName: ESAppGroup.id) ?? UserDefaults.standard
        if defaults.bool(forKey: Self.subscriptionInstalledDefaultsKey) {
            return
        }

        let predicate = NSPredicate(value: true)  // match every new request
        let subscription = CKQuerySubscription(
            recordType: Self.recordType,
            predicate: predicate,
            subscriptionID: Self.subscriptionID,
            options: [.firesOnRecordCreation]
        )
        let info = CKSubscription.NotificationInfo()
        // Silent push — content-available, no alert. We wake in
        // background, fetch the record, then fire a local
        // notification with the proper Approve / Deny actions.
        info.shouldSendContentAvailable = true
        // Push the full record fields so we don't need a follow-up
        // CKQuery in the background-budget window — sometimes there
        // isn't time.
        info.desiredKeys = ["deviceId", "claimedName", "expiresAt"]
        subscription.notificationInfo = info

        let op = CKModifySubscriptionsOperation(subscriptionsToSave: [subscription], subscriptionIDsToDelete: nil)
        op.modifySubscriptionsResultBlock = { result in
            switch result {
            case .success:
                defaults.set(true, forKey: Self.subscriptionInstalledDefaultsKey)
                print("[TVUnlockCloudKit] subscription installed")
            case .failure(let error):
                // .serverRejectedRequest on a duplicate subscription is
                // common when the subscription already exists from a
                // prior install. Treat as installed.
                if let cke = error as? CKError, cke.code == .serverRejectedRequest {
                    defaults.set(true, forKey: Self.subscriptionInstalledDefaultsKey)
                    print("[TVUnlockCloudKit] subscription already installed (server rejected duplicate)")
                } else {
                    print("[TVUnlockCloudKit] subscription install failed: \(error)")
                }
            }
        }
        op.qualityOfService = .userInitiated
        guard let privateDB else {
            print("[TVUnlockCloudKit] CloudKit unavailable — skipping subscription install")
            return
        }
        privateDB.add(op)
        #endif
    }

    // MARK: - Publish (tvOS side)

    /// Write an UnlockRequest CKRecord to the private DB. CloudKit
    /// propagates it to all subscribers via APNs silent push within
    /// seconds. Called from the tvOS prompt's onAppear in addition to
    /// the existing KVS request write (KVS is kept as a fast path for
    /// already-foregrounded iPhone/Mac apps where the KVS
    /// didChangeExternallyNotification beats CloudKit by a couple of
    /// seconds).
    public func publishRequest(deviceId: String, claimedName: String, expiresAt: Date) {
        let recordID = Self.recordID(for: deviceId)
        let record = CKRecord(recordType: Self.recordType, recordID: recordID)
        record["deviceId"] = deviceId as CKRecordValue
        record["claimedName"] = claimedName as CKRecordValue
        record["expiresAt"] = expiresAt as CKRecordValue

        // savePolicy = .changedKeys — overwrite even if a prior request
        // record for the same device hasn't been cleaned up. A new
        // request always supersedes an older one.
        let op = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        op.savePolicy = .allKeys
        op.qualityOfService = .userInitiated
        op.modifyRecordsResultBlock = { result in
            switch result {
            case .success:
                print("[TVUnlockCloudKit] published unlock request for deviceId=\(deviceId)")
            case .failure(let error):
                print("[TVUnlockCloudKit] publish failed: \(error)")
            }
        }
        guard let privateDB else {
            print("[TVUnlockCloudKit] CloudKit unavailable — cannot publish request")
            return
        }
        privateDB.add(op)
    }

    /// Delete the UnlockRequest CKRecord after the iPhone/Mac side has
    /// handled it (approve or deny). Called from the action handlers
    /// in TVUnlockRequestObserver. Idempotent — missing-record errors
    /// are swallowed.
    public func clearRequest(deviceId: String) {
        let recordID = Self.recordID(for: deviceId)
        guard let privateDB else { return }
        privateDB.delete(withRecordID: recordID) { _, error in
            if let error, (error as? CKError)?.code != .unknownItem {
                print("[TVUnlockCloudKit] clearRequest failed: \(error)")
            }
        }
    }

    // MARK: - Receive (iPhone/Mac silent-push handler)

    /// Called from the app delegate's `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
    /// when a CloudKit push arrives. Recognizes our subscription's
    /// subscriptionID, fetches matching UnlockRequest records, and
    /// posts a local notification for each.
    ///
    /// Caller is responsible for calling the completion handler — this
    /// method calls it via the `completion` parameter so the caller
    /// can chain the existing app-delegate logic if it has other
    /// silent-push handlers.
    @discardableResult
    public func handleRemoteNotification(
        userInfo: [AnyHashable: Any],
        completion: @escaping (Bool) -> Void
    ) -> Bool {
        #if os(tvOS)
        completion(false)
        return false
        #else
        let ckNotification = CKNotification(fromRemoteNotificationDictionary: userInfo)
        guard let queryNotif = ckNotification as? CKQueryNotification,
              queryNotif.subscriptionID == Self.subscriptionID else {
            completion(false)
            return false
        }

        // CloudKit pre-populated the record fields via desiredKeys, so
        // we already have everything we need without a follow-up
        // CKDatabase fetch. (Falls back to fetch if recordFields are
        // missing — e.g. older subscription, or pushed truncated.)
        if let fields = queryNotif.recordFields,
           let deviceId = fields["deviceId"] as? String,
           let claimedName = fields["claimedName"] as? String,
           let expiresAt = fields["expiresAt"] as? Date {
            postLocalNotification(
                deviceId: deviceId,
                claimedName: claimedName,
                expiresAt: expiresAt
            )
            completion(true)
            return true
        }

        // Fallback: pull the record by id. Only happens if the push
        // payload was stripped of fields (rare).
        if let recordID = queryNotif.recordID {
            guard let privateDB else { completion(false); return false }
            privateDB.fetch(withRecordID: recordID) { record, error in
                defer { completion(record != nil) }
                guard let record,
                      let deviceId = record["deviceId"] as? String,
                      let claimedName = record["claimedName"] as? String,
                      let expiresAt = record["expiresAt"] as? Date else {
                    if let error { print("[TVUnlockCloudKit] fetch failed: \(error)") }
                    return
                }
                self.postLocalNotification(deviceId: deviceId, claimedName: claimedName, expiresAt: expiresAt)
            }
            return true
        }

        completion(false)
        return false
        #endif
    }

    #if !os(tvOS)
    /// Surface a local notification for an unlock request. Mirrors the
    /// foreground KVS-observer path in TVUnlockRequestObserver so the
    /// user sees the same Approve / Deny prompt regardless of which
    /// transport (CloudKit push vs KVS notification) detected the
    /// request first.
    private func postLocalNotification(deviceId: String, claimedName: String, expiresAt: Date) {
        let now = Date()
        guard expiresAt > now else {
            // Expired by the time the push arrived (rare — push delivery
            // delay > 90s TTL). Skip silently so we don't show a
            // notification the user can't act on.
            return
        }

        let device = TVHiddenRemotesUnlock.registeredDevices()
            .first(where: { $0.id == deviceId })
        let isConfirmed = device?.isConfirmed ?? false

        let content = UNMutableNotificationContent()
        content.title = "Apple TV wants to show hidden remotes"
        if isConfirmed {
            content.body = "Approve to unlock \(claimedName) for 1 hour."
        } else {
            content.subtitle = claimedName + " (Unconfirmed)"
            content.body = "This Apple TV's name has not been confirmed yet. Approve only if you recognize it. Approving will let you confirm the name afterwards."
        }
        content.categoryIdentifier = TVUnlockRequestObserver.categoryID
        content.sound = .default
        content.userInfo = [
            "deviceId": deviceId,
            "claimedName": claimedName,
            // Match the KVS observer's userInfo shape so the same action
            // handler in TVUnlockRequestObserver works for both paths.
            "timestamp": expiresAt.timeIntervalSince1970 - TVHiddenRemotesUnlock.unlockRequestTTL
        ]
        if #available(iOS 15.0, macOS 12.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let id = "tv-unlock-request-\(deviceId)"
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let error {
                print("[TVUnlockCloudKit] local notification add failed: \(error)")
            } else {
                print("[TVUnlockCloudKit] posted local notification for \(claimedName)")
            }
        }
    }
    #endif

    // MARK: - Lock subscription (tvOS side)

    /// Register a CKQuerySubscription on tvOS that fires the moment an
    /// iPhone/Mac writes a `TVUnlockLock` record. Replaces the
    /// iCloud-KVS-propagation-then-poll path with an instant push:
    /// when the user taps Lock on a Mac, the TV gets the signal
    /// within seconds instead of waiting for KVS to drift over.
    ///
    /// Idempotent — flagged in UserDefaults after first successful
    /// install so subsequent launches skip the round-trip. Calls
    /// `UIApplication.registerForRemoteNotifications()` so the OS
    /// actually delivers the resulting silent push.
    public func registerLockSubscriptionIfNeeded() {
        let defaults = SharedData.defaultsGroup ?? UserDefaults.standard
        guard !defaults.bool(forKey: Self.lockSubscriptionInstalledDefaultsKey) else { return }

        // Subscribe to "new TVUnlockLock record matching ANY of MY
        // device id" — predicate uses kCKRecordName so we don't need
        // an extra Queryable index. CloudKit treats __recordID as
        // implicitly queryable.
        let deviceId = DeviceIdentifier.shared.id
        let predicate = NSPredicate(
            format: "%K = %@",
            "deviceId",
            deviceId as CVarArg
        )
        let subscription = CKQuerySubscription(
            recordType: Self.lockRecordType,
            predicate: predicate,
            subscriptionID: Self.lockSubscriptionID,
            options: [.firesOnRecordCreation, .firesOnRecordUpdate]
        )
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true  // silent push
        info.desiredKeys = ["deviceId", "lockedAt"]
        subscription.notificationInfo = info

        let op = CKModifySubscriptionsOperation(subscriptionsToSave: [subscription], subscriptionIDsToDelete: nil)
        op.modifySubscriptionsResultBlock = { result in
            switch result {
            case .success:
                defaults.set(true, forKey: Self.lockSubscriptionInstalledDefaultsKey)
                print("[TVUnlockCloudKit] lock subscription installed for deviceId=\(deviceId)")
            case .failure(let error):
                if let cke = error as? CKError, cke.code == .serverRejectedRequest {
                    defaults.set(true, forKey: Self.lockSubscriptionInstalledDefaultsKey)
                    print("[TVUnlockCloudKit] lock subscription already installed (server rejected dup)")
                } else {
                    print("[TVUnlockCloudKit] lock subscription install failed: \(error)")
                }
            }
        }
        op.qualityOfService = .userInitiated
        guard let privateDB else {
            print("[TVUnlockCloudKit] CloudKit unavailable — skipping lock subscription")
            return
        }
        privateDB.add(op)
    }

    // MARK: - Publish lock (iPhone/Mac side)

    /// Called from `TVHiddenRemotesUnlock.lock(deviceId:)` after the
    /// KVS write. Pushes a `TVUnlockLock` CKRecord that the target
    /// TV's subscription picks up via APNs silent push. Replaces /
    /// supplements the iCloud KVS propagation, which is too slow
    /// (30s-2min) to feel like an immediate lock.
    public func publishLock(deviceId: String) {
        let recordID = Self.lockRecordID(for: deviceId)
        let record = CKRecord(recordType: Self.lockRecordType, recordID: recordID)
        record["deviceId"] = deviceId as CKRecordValue
        record["lockedAt"] = Date() as CKRecordValue

        let op = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        op.savePolicy = .allKeys
        op.qualityOfService = .userInitiated
        op.modifyRecordsResultBlock = { result in
            switch result {
            case .success:
                print("[TVUnlockCloudKit] published lock for deviceId=\(deviceId)")
            case .failure(let error):
                print("[TVUnlockCloudKit] publish lock failed: \(error)")
            }
        }
        guard let privateDB else {
            print("[TVUnlockCloudKit] CloudKit unavailable — cannot publish lock")
            return
        }
        privateDB.add(op)
    }

    // MARK: - Receive lock push (tvOS side)

    /// Handle a `TVUnlockLock`-shaped push delivered to this device.
    /// tvOS app delegates call this from
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
    /// Posts the same notification HomeView's KVS observer would
    /// post so the file browser / media player teardown path is
    /// shared between transports.
    @discardableResult
    public func handleLockRemoteNotification(
        userInfo: [AnyHashable: Any]
    ) -> Bool {
        let ckNotification = CKNotification(fromRemoteNotificationDictionary: userInfo)
        guard let queryNotif = ckNotification as? CKQueryNotification,
              queryNotif.subscriptionID == Self.lockSubscriptionID else {
            return false
        }
        print("[TVUnlockCloudKit] lock push received — broadcasting tvHiddenRemotesLocked")
        // KVS synchronize + post the same notification HomeView's
        // KVS observer posts. All the existing teardown listeners
        // (HomeView nav pop, TVRemoteFilesView viewerItem dismiss)
        // respond identically.
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        NotificationCenter.default.post(name: .tvHiddenRemotesLocked, object: nil)
        return true
    }

    // MARK: - Helpers

    private static func recordID(for deviceId: String) -> CKRecord.ID {
        // Use deviceId as the record name so a new request from the
        // same TV overwrites the previous one cleanly (savePolicy:
        // .allKeys takes care of the update path).
        CKRecord.ID(recordName: "unlock-request-\(deviceId)")
    }

    private static func lockRecordID(for deviceId: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "unlock-lock-\(deviceId)")
    }
}
