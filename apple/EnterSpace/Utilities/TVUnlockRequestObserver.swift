//
//  TVUnlockRequestObserver.swift
//  EnterSpace
//
//  iPhone / Mac side of the Apple TV unlock-request notification flow.
//
//  Architecture:
//
//    Apple TV: user opens TVHiddenRemotesUnlockPromptView
//      → TVHiddenRemotesUnlock.requestUnlock(...) writes an
//        UnlockRequest{deviceId, claimedName, expiresAt} to iCloud KVS
//    iCloud KVS replicates the new key cross-device (~2-30s latency)
//    iPhone/Mac: NSUbiquitousKeyValueStoreDidChangeExternallyNotification
//      fires → this observer scans for new requests and posts a local
//      UNNotificationRequest with Approve / Deny actions
//    User: taps Approve in notification banner / lock screen → action
//      handler runs LocalAuthentication policy → on success, writes
//      the unlock token to KVS, the TV's poll picks it up
//
//  Why local notifications (not APNs/CloudKit subscriptions): no server
//  to operate, no APNs entitlement complexity, works offline-ish (KVS
//  is the only network dependency, which the app already depends on).
//  Trade-off: needs the app to be running (or backgrounded with KVS
//  observer alive) for the notification to fire. On macOS the menu-bar
//  app is essentially always running; on iOS the user needs to have
//  opened the app at least once since boot.
//
//  Notification permission: requested lazily on first observed request
//  rather than at app launch — minimizes prompt fatigue for users who
//  never set up a TV.
//

#if !os(tvOS)
import Foundation
import LocalAuthentication
// `@preconcurrency` here strips the Sendable warnings that bleed
// out of UserNotifications under Swift 6 strict concurrency. The
// classes we touch (UNUserNotificationCenter, UNNotificationCategory,
// UNNotification, UNNotificationResponse) are documented as
// thread-safe but aren't yet marked Sendable, which would otherwise
// flood the build with "non-Sendable type captured in @Sendable
// closure" noise on every UNUserNotificationCenter callback. The
// preconcurrency attribute keeps the import while telling the
// compiler "treat this module as pre-Sendable era — don't warn."
@preconcurrency import UserNotifications
#if os(macOS)
import AppKit
#endif

@MainActor
public final class TVUnlockRequestObserver: NSObject {

    public static let shared = TVUnlockRequestObserver()

    // The notification category + action identifiers are deliberately
    // `nonisolated` so the delegate callbacks (which arrive on an
    // arbitrary queue and can't be marked @MainActor) can read them
    // without an actor hop. They're immutable `String` constants —
    // there's nothing to protect with isolation.
    public nonisolated static let categoryID = "TV_UNLOCK_REQUEST"
    nonisolated static let approveActionID = "APPROVE_UNLOCK"
    nonisolated static let denyActionID = "DENY_UNLOCK"

    /// Track which (deviceId, timestamp) pairs we've already notified
    /// for, so KVS observer fires don't re-post for the same request.
    /// Cleared when the request is approved/denied/expires.
    private var notifiedRequestKey: [String: TimeInterval] = [:]

    /// Set true once start() has wired up the KVS observer + notification
    /// delegate. Subsequent start() calls are no-ops.
    private var started = false

    public func start() {
        guard !started else { return }
        started = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // Register the category + actions. setNotificationCategories()
        // accepts a Set; merge with any other categories the app already
        // registered (CategoryManager-style isn't in this codebase so
        // we just add ours directly).
        let approve = UNNotificationAction(
            identifier: Self.approveActionID,
            title: "Approve",
            options: [.foreground, .authenticationRequired]
        )
        let deny = UNNotificationAction(
            identifier: Self.denyActionID,
            title: "Deny",
            options: [.destructive]
        )
        let category = UNNotificationCategory(
            identifier: Self.categoryID,
            actions: [approve, deny],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        // getNotificationCategories first so we don't blow away other
        // categories the app already set up (file-provider restart etc.)
        // The completion closure runs on a UNUserNotificationCenter
        // internal queue — read categoryID via the nonisolated static
        // and operate purely with locals captured by value. No actor
        // hop needed because we don't touch any @MainActor state.
        let categoryID = Self.categoryID
        center.getNotificationCategories { existing in
            var merged = existing
            merged = merged.filter { $0.identifier != categoryID }
            merged.insert(category)
            UNUserNotificationCenter.current().setNotificationCategories(merged)
        }

        // Accessing `NSUbiquitousKeyValueStore.default` AT ALL raises the
        // simulator's "Sign in to Apple Account" modal when no account is
        // signed in, which blocks automated UI screenshots. Skip the whole
        // KVS wiring under `-uiTestNoICloud` (production launches never pass
        // it). Apple-TV unlock relay simply isn't observed in that mode.
        guard !ICloudKVSGate.isSuppressed, !ICloudKVSGate.isXCTestProcess else {
            processPendingRequests()
            return
        }

        // KVS change observer. Fires when iCloud propagates a write
        // from another device (the Apple TV in our case). Filters down
        // to keys that look like unlock requests and posts a
        // notification for any that we haven't already notified for.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(kvsChanged(_:)),
            name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default
        )

        // Synchronize once on start so we pick up any request written
        // while the app was closed. KVS notification only fires for
        // *changes* observed after registration; an already-present
        // request from a few seconds ago won't trigger one.
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        processPendingRequests()
    }

    // MARK: - KVS handling

    @objc private func kvsChanged(_ note: Notification) {
        // The didChangeExternallyNotification userInfo includes the
        // changed-keys array but it's not always populated reliably
        // across iCloud edge cases. Cheap to just re-scan the whole
        // request namespace.
        processPendingRequests()
    }

    private func processPendingRequests() {
        let requests = TVHiddenRemotesUnlock.pendingUnlockRequests()
        let now = Date().timeIntervalSince1970

        // Drop notifications for requests that have since expired or
        // been satisfied (TV may have polled and gotten the token from
        // a manual unlock in the Settings UI before the notification
        // was actioned).
        for (deviceId, ts) in notifiedRequestKey {
            let stillPending = requests.contains { $0.deviceId == deviceId && $0.timestamp == ts }
            if !stillPending {
                let id = Self.notificationIdentifier(forDeviceId: deviceId)
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
                notifiedRequestKey.removeValue(forKey: deviceId)
            }
        }

        // Post a notification for any newly-arrived request we haven't
        // already notified for.
        for request in requests {
            if notifiedRequestKey[request.deviceId] == request.timestamp { continue }
            if request.expiresAt < now { continue }
            postNotification(for: request)
            notifiedRequestKey[request.deviceId] = request.timestamp
        }
    }

    private func postNotification(for request: TVHiddenRemotesUnlock.UnlockRequest) {
        let center = UNUserNotificationCenter.current()

        // Lazy permission request — only happens once a real TV has
        // asked for an unlock, so users who never set up a TV don't
        // see a system permission prompt for no reason.
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
                    // Re-enter on main with the up-to-date authz state.
                    Task { @MainActor in self.deliver(for: request) }
                }
            } else if settings.authorizationStatus == .authorized
                   || settings.authorizationStatus == .provisional {
                // `.ephemeral` is iOS-only (App Clips); we don't ship
                // an App Clip so it doesn't matter for our user base.
                Task { @MainActor in self.deliver(for: request) }
            }
            // .denied → silently skip; user will have to open the app
            // and grant unlock through the Settings UI manually. No
            // way to surface a banner if they revoked permission.
        }
    }

    private func deliver(for request: TVHiddenRemotesUnlock.UnlockRequest) {
        // Confirmation status drives the body wording. Unconfirmed names
        // get a heads-up about the impersonation risk so the user
        // hesitates before approving.
        let device = TVHiddenRemotesUnlock.registeredDevices()
            .first(where: { $0.id == request.deviceId })
        let isConfirmed = device?.isConfirmed ?? false

        let content = UNMutableNotificationContent()
        content.title = "Apple TV wants to show hidden remotes"
        if isConfirmed {
            content.body = "Approve to unlock \(request.claimedName) for 3 hours."
        } else {
            content.subtitle = request.claimedName + " (Unconfirmed)"
            content.body = "This Apple TV's name has not been confirmed yet. Approve only if you recognize it. Approving will let you confirm the name afterwards."
        }
        content.categoryIdentifier = Self.categoryID
        content.sound = .default
        content.userInfo = [
            "deviceId": request.deviceId,
            "claimedName": request.claimedName,
            "timestamp": request.timestamp
        ]
        // Interruption level — break through Focus when the request is
        // actually current. Notifications fired for already-expired
        // requests don't get this elevated treatment.
        if #available(iOS 15.0, macOS 12.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        let id = Self.notificationIdentifier(forDeviceId: request.deviceId)
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let error {
                print("[TVUnlockRequestObserver] notification add failed: \(error)")
            }
        }
    }

    private static func notificationIdentifier(forDeviceId deviceId: String) -> String {
        "tv-unlock-request-\(deviceId)"
    }

    // MARK: - Action handlers

    /// Run from the notification delegate on Approve. Triggers a
    /// biometric prompt; on success, writes the unlock token + clears
    /// the request. Failure leaves the request entry intact so the TV
    /// shows "still waiting" and the user can retry from the Settings UI.
    fileprivate func handleApprove(deviceId: String, claimedName: String) async {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"
        var policyError: NSError?
        let canBio = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &policyError)
        let policy: LAPolicy = canBio ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        let reason = "Allow hidden remotes on \(claimedName) for the next 3 hours."
        let ok = (try? await context.evaluatePolicy(policy, localizedReason: reason)) ?? false
        guard ok else {
            // Don't clear the request — user can retry from Settings.
            return
        }
        TVHiddenRemotesUnlock.unlock(deviceId: deviceId)
        // Tear down BOTH transport's request entries so we don't get
        // a duplicate notification from the other path (KVS observer
        // races CloudKit silent push, either could fire first).
        TVHiddenRemotesUnlock.clearUnlockRequest(deviceId: deviceId)
        TVUnlockCloudKit.shared.clearRequest(deviceId: deviceId)
        notifiedRequestKey.removeValue(forKey: deviceId)
    }

    fileprivate func handleDeny(deviceId: String) {
        TVHiddenRemotesUnlock.clearUnlockRequest(deviceId: deviceId)
        TVUnlockCloudKit.shared.clearRequest(deviceId: deviceId)
        notifiedRequestKey.removeValue(forKey: deviceId)
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension TVUnlockRequestObserver: UNUserNotificationCenterDelegate {

    /// Foreground-presentation hook. When the app is open and a TV
    /// unlock notification fires, still show the banner so the user
    /// notices it (otherwise iOS swallows banners for foreground apps).
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if notification.request.content.categoryIdentifier == Self.categoryID {
            completionHandler([.banner, .sound, .list])
        } else {
            // Defer to whatever default-presentation policy other
            // categories already use.
            completionHandler([])
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        guard response.notification.request.content.categoryIdentifier == Self.categoryID else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let deviceId = userInfo["deviceId"] as? String,
              let claimedName = userInfo["claimedName"] as? String else { return }

        switch response.actionIdentifier {
        case Self.approveActionID:
            Task { @MainActor in
                await Self.shared.handleApprove(deviceId: deviceId, claimedName: claimedName)
            }
        case Self.denyActionID:
            Task { @MainActor in
                Self.shared.handleDeny(deviceId: deviceId)
            }
        case UNNotificationDefaultActionIdentifier:
            // User tapped the notification body (not an action). Don't
            // auto-approve — too dangerous. Just open the app so they
            // can use the Settings UI to decide explicitly.
            //
            // NSApp.activate is main-actor isolated; hop there from
            // this nonisolated delegate callback.
            #if os(macOS)
            Task { @MainActor in NSApp.activate(ignoringOtherApps: true) }
            #endif
        case UNNotificationDismissActionIdentifier:
            // User swiped the notification away. Treat as "decide
            // later" — don't clear the request, the TV will keep
            // polling and the Settings UI still shows the device.
            break
        default:
            break
        }
    }
}
#endif
