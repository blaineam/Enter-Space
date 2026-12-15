//
//  TVHiddenRemotesUnlock.swift
//  Enter Space
//
//  Per-device lock/unlock plumbing for the "show hidden remotes" feature
//  on Apple TV. Each Apple TV registers itself with a device ID and name
//  in iCloud KVS. The iPhone/Mac app can then unlock individual TVs
//  after Face ID / Touch ID / passcode authentication. Each TV only
//  checks its own token.
//

import Foundation

extension Notification.Name {
    /// Posted by the tvOS app the moment it detects a lock transition
    /// — either remote (iPhone/Mac tapped Lock, KVS changed) or
    /// natural-TTL expiry. Any view currently showing hidden-remote
    /// content (file browser, media player) observes this and tears
    /// down its own modal/state so the user gets immediately bounced
    /// back to the locked home grid. Without this signal, a
    /// `fullScreenCover`-hosted AVPlayerViewController would keep
    /// playing on tvOS because it lives at the window-scene level,
    /// not in the navigation stack — popping the stack doesn't
    /// dismiss it.
    public static let tvHiddenRemotesLocked = Notification.Name("tvHiddenRemotesLocked")
}

public nonisolated enum TVHiddenRemotesUnlock {

    // MARK: - Legacy global key (kept for migration / backwards compat)

    public static let unlockExpiryKey = "enter-space-tv-hidden-unlock-expiry"
    /// 3 hours — long enough that an unlock doesn't expire mid-movie
    /// (long-form film, episode binge, etc.) and force the TV back to
    /// the locked home tab while the user is still watching. Locked
    /// again immediately by either the iPhone/Mac "Lock" action or
    /// the TV's own "Hide Hidden Remotes & Lock" context menu item;
    /// the duration only governs the natural-expiry fallback.
    public static let defaultUnlockDuration: TimeInterval = 60 * 60 * 3

    // MARK: - Per-device KVS keys

    private static let registryKey = "enter-space-tv-device-registry"
    private static func deviceUnlockKey(for deviceId: String) -> String {
        "enter-space-tv-unlock-\(deviceId)"
    }
    private static func unlockRequestKey(for deviceId: String) -> String {
        "enter-space-tv-unlock-request-\(deviceId)"
    }

    /// Auto-expiry for a pending unlock request. Beyond this the request
    /// is considered stale and is ignored on the observing iPhone/Mac
    /// side — keeps notifications from piling up if the user walked
    /// away from the TV mid-flow.
    public static let unlockRequestTTL: TimeInterval = 90

    // MARK: - Unlock Request

    /// An open request from an Apple TV asking an iPhone/Mac to
    /// authenticate and grant temporary access to hidden remotes.
    /// Written to KVS by the TV when the user opens the unlock prompt,
    /// observed by the iPhone/Mac which fires a local notification
    /// with Approve/Deny actions so the user can act without opening
    /// the app.
    ///
    /// `Sendable` because the iPhone/Mac side reads these from KVS or
    /// CloudKit on a background queue and hops them across to the
    /// MainActor to fire the notification — pure value type, all
    /// fields are Sendable themselves, no mutable state to worry about.
    public nonisolated struct UnlockRequest: Codable, Equatable, Sendable {
        public let deviceId: String
        public let claimedName: String
        public let timestamp: TimeInterval
        public let expiresAt: TimeInterval

        public var isExpired: Bool {
            Date().timeIntervalSince1970 >= expiresAt
        }
    }

    /// Called by the tvOS app when the user opens the "Show Hidden
    /// Remotes" unlock prompt. Writes a pending request to KVS that the
    /// iPhone/Mac app's KVS observer picks up and surfaces as a local
    /// notification with Approve/Deny actions.
    public static func requestUnlock(deviceId: String, claimedName: String) {
        let now = Date().timeIntervalSince1970
        let request = UnlockRequest(
            deviceId: deviceId,
            claimedName: claimedName,
            timestamp: now,
            expiresAt: now + unlockRequestTTL
        )
        guard let data = try? JSONEncoder().encode(request) else { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(data, forKey: unlockRequestKey(for: deviceId))
        kvs.synchronize()
    }

    /// Read the current pending unlock request for a device (if any
    /// and not expired). Returns nil for no-request and for stale
    /// requests beyond their TTL.
    public static func pendingUnlockRequest(for deviceId: String) -> UnlockRequest? {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        guard let data = kvs.data(forKey: unlockRequestKey(for: deviceId)),
              let request = try? JSONDecoder().decode(UnlockRequest.self, from: data),
              !request.isExpired
        else { return nil }
        return request
    }

    /// All currently-pending non-expired unlock requests across every
    /// registered device. Iterated by the iPhone/Mac KVS observer on
    /// each change notification — typically returns 0 or 1.
    public static func pendingUnlockRequests() -> [UnlockRequest] {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        var out: [UnlockRequest] = []
        for (key, value) in kvs.dictionaryRepresentation
            where key.hasPrefix("enter-space-tv-unlock-request-") {
            guard let data = value as? Data,
                  let request = try? JSONDecoder().decode(UnlockRequest.self, from: data),
                  !request.isExpired
            else { continue }
            out.append(request)
        }
        return out
    }

    /// Clear the pending request — called by the iPhone/Mac side after
    /// approve/deny, or by the TV when the user cancels the prompt.
    public static func clearUnlockRequest(deviceId: String) {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.removeObject(forKey: unlockRequestKey(for: deviceId))
        kvs.synchronize()
    }

    // MARK: - TV Device Info

    /// A registered Apple TV. The tvOS app writes `name` when it registers
    /// itself (claim). The iPhone / Mac app writes `confirmedName` after a
    /// biometric-gated unlock, which ratifies the claim. Display logic uses
    /// `confirmedName` if present, otherwise shows `name` with an
    /// "(Unconfirmed)" suffix so the user can spot impersonation attempts.
    public nonisolated struct TVDevice: Codable, Identifiable, Equatable {
        public let id: String
        public var name: String
        /// What the iPhone / Mac side ratified after a biometric unlock.
        /// Nil = the claimed `name` has never been confirmed (or the TV
        /// renamed itself while unlocked and needs re-confirmation).
        public var confirmedName: String?
        public var lastSeen: Date

        public init(id: String, name: String, confirmedName: String? = nil, lastSeen: Date = Date()) {
            self.id = id
            self.name = name
            self.confirmedName = confirmedName
            self.lastSeen = lastSeen
        }

        /// True when the current `name` matches the previously-ratified
        /// `confirmedName`. False during the brief window between a TV
        /// renaming itself and the iOS / Mac side re-confirming.
        public var isConfirmed: Bool {
            guard let confirmedName else { return false }
            return confirmedName == name
        }

        /// The user-facing label. Confirmed names render as-is;
        /// unconfirmed ones get an "(Unconfirmed)" suffix so an attacker
        /// who registers a TV with the same name as a real device is
        /// visually distinguishable in the unlock picker.
        public var displayName: String {
            isConfirmed ? name : "\(name) (Unconfirmed)"
        }
    }

    // MARK: - Device Registry (read by iPhone/Mac to list TVs)

    public static func registeredDevices() -> [TVDevice] {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        guard let data = kvs.data(forKey: registryKey),
              let devices = try? JSONDecoder().decode([TVDevice].self, from: data)
        else { return [] }
        return devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Called by the tvOS app on launch / on user rename to register
    /// itself with a claimed name.
    ///
    /// If the device already exists in the registry and `name` differs
    /// from what's stored, the existing `confirmedName` is preserved so
    /// the display can show the new claim as unconfirmed until the
    /// iPhone / Mac side re-confirms. If the new claim matches the
    /// existing confirmed name (e.g. the user typed it again exactly),
    /// the confirmed status is retained.
    public static func registerDevice(id: String, name: String) {
        // Rewrites the whole registry: an empty read would forget every other TV.
        ICloudKVSGate.runWhenResponsive { registerDeviceNow(id: id, name: name) }
    }

    private static func registerDeviceNow(id: String, name: String) {
        var devices = registeredDevices()
        if let idx = devices.firstIndex(where: { $0.id == id }) {
            // Renaming voids confirmation unless the new name happens to
            // match the existing confirmed value. The unlock-required-to-
            // rename gate on the tvOS side means a rename here is always
            // intentional + authenticated, but we still treat the new
            // name as a fresh claim that the iPhone / Mac must ratify.
            devices[idx].name = name
            if devices[idx].confirmedName != name {
                devices[idx].confirmedName = nil
            }
            devices[idx].lastSeen = Date()
        } else {
            // Brand-new device, no confirmation yet.
            devices.append(TVDevice(id: id, name: name, confirmedName: nil, lastSeen: Date()))
        }
        saveRegistry(devices)
    }

    /// Called by the iPhone / Mac app from inside the post-biometric
    /// success handler. Marks the TV's claimed name as ratified so it
    /// stops rendering with "(Unconfirmed)" and the tvOS side locks the
    /// name field until the user explicitly unlocks hidden remotes
    /// again.
    public static func confirmDeviceName(deviceId: String, claimedName: String) {
        ICloudKVSGate.runWhenResponsive { confirmDeviceNameNow(deviceId: deviceId, claimedName: claimedName) }
    }

    private static func confirmDeviceNameNow(deviceId: String, claimedName: String) {
        var devices = registeredDevices()
        guard let idx = devices.firstIndex(where: { $0.id == deviceId }) else { return }
        // Only confirm the name the TV actually claimed at the time of
        // the call — guards against a race where a malicious TV swaps
        // its claim between the unlock prompt and the confirm tap.
        guard devices[idx].name == claimedName else { return }
        devices[idx].confirmedName = claimedName
        devices[idx].lastSeen = Date()
        saveRegistry(devices)
    }

    /// Convenience: returns true when the TV's `tvDeviceName` (from
    /// SharedData on the TV side) has ever been confirmed by an
    /// iPhone / Mac. Used by the tvOS Settings screen to gate the
    /// rename field.
    public static func isNameConfirmed(deviceId: String) -> Bool {
        registeredDevices().first(where: { $0.id == deviceId })?.isConfirmed ?? false
    }

    public static func removeDevice(id: String) {
        ICloudKVSGate.runWhenResponsive { removeDeviceNow(id: id) }
    }

    private static func removeDeviceNow(id: String) {
        var devices = registeredDevices()
        devices.removeAll { $0.id == id }
        saveRegistry(devices)
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.removeObject(forKey: deviceUnlockKey(for: id))
        kvs.synchronize()
    }

    private static func saveRegistry(_ devices: [TVDevice]) {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(data, forKey: registryKey)
        kvs.synchronize()
    }

    // MARK: - Per-device unlock state

    public static func unlock(deviceId: String, duration: TimeInterval = defaultUnlockDuration) {
        let expiry = Date().addingTimeInterval(duration)
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(expiry.timeIntervalSince1970, forKey: deviceUnlockKey(for: deviceId))
        kvs.synchronize()
    }

    public static func lock(deviceId: String) {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(0.0, forKey: deviceUnlockKey(for: deviceId))
        // Also clear the legacy global unlock-expiry key. Before the
        // per-device migration, every unlock wrote a single
        // `unlockExpiryKey` that any device read. `currentExpiry(for:)`
        // still falls back to that key for migration purposes — which
        // means if a Mac-side `lock(deviceId:)` ONLY clears the
        // per-device key, the legacy value (if it's still in the
        // future from a pre-migration unlock) wins on the next read
        // and the TV stays unlocked. Wiping both at lock time
        // guarantees the TV's `isUnlocked(deviceId:)` flips to false
        // the moment iCloud propagates this change.
        kvs.set(0.0, forKey: unlockExpiryKey)
        kvs.synchronize()

        // Push a CloudKit `TVUnlockLock` record so the target TV
        // gets the lock signal via APNs silent push — typically
        // sub-5 seconds end-to-end vs. the 30s-2min iCloud KVS
        // propagation. KVS write above is kept as the
        // authoritative state source; CloudKit is the fast wake-up
        // signal that triggers the TV to re-read KVS immediately.
        #if !os(tvOS)
        Task { @MainActor in TVUnlockCloudKit.shared.publishLock(deviceId: deviceId) }
        #endif
    }

    public static func lockAll() {
        // The per-device locks come from the registry, which an empty read would
        // skip, leaving those TVs unlocked once the writes finally land.
        ICloudKVSGate.runWhenResponsive { lockAllNow() }
    }

    private static func lockAllNow() {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        for device in registeredDevices() {
            kvs.set(0.0, forKey: deviceUnlockKey(for: device.id))
        }
        kvs.set(0.0, forKey: unlockExpiryKey)
        kvs.synchronize()
    }

    public static func currentExpiry(for deviceId: String) -> Date? {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        // Use `object(forKey:)` to distinguish "never set" from
        // "explicitly set to 0" — `double(forKey:)` returns 0 for
        // both cases. The lock action writes an explicit 0, and we
        // want that to mean "definitely locked" without falling back
        // to the legacy global key whose timestamp may still be in
        // the future from a pre-migration unlock.
        if let rawObj = kvs.object(forKey: deviceUnlockKey(for: deviceId)) {
            let raw = (rawObj as? Double) ?? 0
            if raw > 0 { return Date(timeIntervalSince1970: raw) }
            return nil   // explicit 0 = locked, no legacy fallback
        }
        // Per-device key was never written on this account — fall
        // back to the legacy global key purely for migration.
        let legacy = kvs.double(forKey: unlockExpiryKey)
        guard legacy > 0 else { return nil }
        return Date(timeIntervalSince1970: legacy)
    }

    public static func isUnlocked(deviceId: String) -> Bool {
        guard let expiry = currentExpiry(for: deviceId) else { return false }
        return expiry > Date()
    }

    // MARK: - Legacy global API (kept for backward compat during transition)

    public static var currentExpiry: Date? {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        let raw = kvs.double(forKey: unlockExpiryKey)
        guard raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    public static var isUnlocked: Bool {
        guard let expiry = currentExpiry else { return false }
        return expiry > Date()
    }

    public static func unlock(duration: TimeInterval = defaultUnlockDuration) {
        let expiry = Date().addingTimeInterval(duration)
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(expiry.timeIntervalSince1970, forKey: unlockExpiryKey)
        kvs.synchronize()
    }

    public static func lock() {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(0.0, forKey: unlockExpiryKey)
        kvs.synchronize()
    }
}
