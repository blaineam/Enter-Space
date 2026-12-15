//
//  KeychainManager.swift
//  EnterSpaceShared
//
//  Secure storage using iCloud Keychain for sensitive data like passwords and configs.
//  Data syncs securely across devices via iCloud Keychain.
//

import Foundation
import Security

/// Manages secure storage in iCloud Keychain
/// Used for sensitive data that needs to sync across devices securely
/// nonisolated: stateless Security-framework wrapper, callable from any
/// executor. Required for targets that compile with default MainActor
/// isolation (EnterSpaceTV) so off-main stores (EncryptedSQLiteStore,
/// MediaIndexStore) can read keys without a main-actor hop.
public nonisolated final class KeychainManager {

    public static let shared = KeychainManager()

    /// Service identifier for keychain items
    private let service = "com.blainemiller.ReSpace"

    /// Access group for sharing between app and extensions
    private let accessGroup = ESAppGroup.id

    private init() {}

    #if DEBUG
    /// Unit tests only: an in-memory keychain every accessor below answers
    /// from while it is set. The test host runs under the production identity,
    /// so without it a test of the config sync chain would read and rewrite
    /// the user's real rclone config master and shared password.
    nonisolated(unsafe) public static var testStore: TestKeychainStore?

    public final class TestKeychainStore: @unchecked Sendable {
        public enum Flavor: Hashable { case shared, synchronizable, deviceLocal }
        private let lock = NSLock()
        private var items: [Flavor: [String: Data]] = [:]
        /// Simulate a locked keychain: every read is REFUSED (not absent).
        public var refuseReads = false
        /// Simulate a keychain that cannot store: every write reports failure.
        public var refuseWrites = false
        public init() {}

        func write(_ data: Data, _ key: String, _ flavor: Flavor) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if refuseWrites { return false }
            items[flavor, default: [:]][key] = data
            return true
        }
        func peek(_ key: String, _ flavor: Flavor) -> Data? {
            lock.lock(); defer { lock.unlock() }
            return items[flavor]?[key]
        }
        func read(_ key: String, _ flavor: Flavor, manager: KeychainManager) -> Data? {
            manager.lastReadWasBlocked = refuseReads
            return refuseReads ? nil : peek(key, flavor)
        }
        func remove(_ key: String, _ flavor: Flavor) {
            lock.lock(); defer { lock.unlock() }
            items[flavor]?[key] = nil
        }
        public func string(_ key: String, _ flavor: Flavor = .shared) -> String? {
            peek(key, flavor).flatMap { String(data: $0, encoding: .utf8) }
        }
    }
    #endif

    // MARK: - Public API

    /// Store a string value in iCloud Keychain
    /// - Parameters:
    ///   - value: The string to store
    ///   - key: The key to store it under
    /// - Returns: True if successful
    @discardableResult
    public func setString(_ value: String, forKey key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        return setData(data, forKey: key)
    }

    /// Retrieve a string value from iCloud Keychain
    /// - Parameter key: The key to look up
    /// - Returns: The stored string, or nil if not found
    public func getString(forKey key: String) -> String? {
        guard let data = getData(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Store data in iCloud Keychain
    /// - Parameters:
    ///   - data: The data to store
    ///   - key: The key to store it under
    /// - Returns: True if successful
    @discardableResult
    public func setData(_ data: Data, forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { return store.write(data, key, .shared) }
        #endif
        if EnterSpaceScreenshotMode.isActive { return true }   // screenshot mode never writes the keychain
        // Try to update an existing item first (avoids delete-then-add race with
        // iCloud Keychain sync that could lose the item between the two calls).
        var searchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        searchQuery[kSecAttrAccessGroup as String] = accessGroup
        searchQuery[kSecUseDataProtectionKeychain as String] = true   // see useDataProtectionRationale

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]

        var status = ESKeychain.update(searchQuery as CFDictionary, updateAttrs as CFDictionary)

        if status == errSecItemNotFound {
            // Item doesn't exist yet — add it
            var addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
                // Honors the user's iCloud opt-out (SharedData.iCloudSyncEnabled,
                // default ON). Reads use kSecAttrSynchronizableAny so existing
                // synced items remain visible after opt-out.
                kSecAttrSynchronizable as String: SharedData.iCloudSyncEnabled
            ]
            addQuery[kSecAttrAccessGroup as String] = accessGroup
            addQuery[kSecUseDataProtectionKeychain as String] = true   // see useDataProtectionRationale
            status = ESKeychain.add(addQuery as CFDictionary, nil)
        }

        if status != errSecSuccess {
            fputs("⚠️ [KeychainManager] Failed to store \(key): \(status)\n", stderr)
            return false
        }

        return true
    }

    /// Retrieve data from iCloud Keychain
    /// - Parameter key: The key to look up
    /// - Returns: The stored data, or nil if not found
    public func getData(forKey key: String) -> Data? {
        #if DEBUG
        if let store = Self.testStore { return store.read(key, .shared, manager: self) }
        #endif
        // Screenshot automation (main app only — the FPE process has no flag):
        // never touch the keychain. A dev-signed screenshot build reading items
        // created by the App Store build triggers a "use confidential
        // information" SecurityAgent prompt over the capture. Demo data flows
        // through the RC interception instead.
        if EnterSpaceScreenshotMode.isActive { return nil }

        // Canonical location: data-protection keychain, app access group.
        if let data = rawCopyData(forKey: key, dataProtection: true, includeAccessGroup: true) {
            return data
        }

        #if os(macOS)
        // Self-healing migration. The item may still live in an older location:
        //   • data-protection keychain without the access group (items written
        //     before the group was pinned), or
        //   • the legacy file-based login keychain, with or without the group
        //     (everything written before kSecUseDataProtectionKeychain).
        // Reading a legacy login-keychain item can trigger the one-time
        // "wants to use confidential information" ACL prompt; on a hit we
        // immediately re-store into the canonical data-protection location so
        // this is the LAST time we ever pay that prompt for this key.
        for (dataProtection, includeGroup) in [(true, false), (false, true), (false, false)] {
            if let data = rawCopyData(forKey: key,
                                      dataProtection: dataProtection,
                                      includeAccessGroup: includeGroup) {
                _ = setData(data, forKey: key)
                return data
            }
        }
        #endif

        return nil
    }

    /// useDataProtectionRationale
    ///
    /// Every SecItem query in this type sets `kSecUseDataProtectionKeychain` so
    /// access is routed through the iOS-style data-protection keychain. On
    /// macOS the alternative — the legacy file-based login keychain — enforces
    /// per-application ACLs and pops the "Enter Space wants to use confidential
    /// information…" SecurityAgent prompt whenever the calling binary isn't in
    /// an item's trusted-app list. Every new build has a new code signature, so
    /// that fires on nearly every item, on every build (App Store / TestFlight /
    /// dev). The data-protection keychain instead governs access by the app's
    /// `keychain-access-groups` entitlement, so ANY same-team build reads every
    /// item with no prompt. On iOS/tvOS the data-protection keychain is already
    /// the only keychain, so the flag is a harmless no-op.
    ///
    /// Single SecItemCopyMatching helper used by `getData` and its macOS
    /// migration fallbacks. Returns the item's data, or nil if not present in
    /// the addressed store.
    private func rawCopyData(forKey key: String,
                             dataProtection: Bool,
                             includeAccessGroup: Bool) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        if includeAccessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        noteReadStatus(status)
        if status == errSecSuccess { return result as? Data }
        if status != errSecItemNotFound {
            logKeychainFailure(operation: "retrieve", key: key, status: status)
        }
        return nil
    }

    /// Delete every copy of `key` that `getData` / `getStringDeviceLocal`
    /// could find: synced or device-only, in the data-protection keychain
    /// and the legacy login keychain, with the app's access group and
    /// without it. `delete(forKey:)` covers only the access-group copies,
    /// while `getData`'s self-healing read (macOS) also looks — and
    /// restores from — the copies without it.
    @discardableResult
    public func deleteEverywhere(forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore {
            store.remove(key, .shared)
            store.remove(key, .deviceLocal)
            return true
        }
        #endif
        if EnterSpaceScreenshotMode.isActive { return true }
        var ok = true
        for dataProtection in [true, false] {
            for includeGroup in [true, false] {
                var query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: key,
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                if includeGroup { query[kSecAttrAccessGroup as String] = accessGroup }
                if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
                let status = ESKeychain.delete(query as CFDictionary)
                ok = ok && (status == errSecSuccess || status == errSecItemNotFound)
            }
        }
        return ok
    }

    /// Delete an item from iCloud Keychain
    /// - Parameter key: The key to delete
    /// - Returns: True if successful or item didn't exist
    @discardableResult
    public func delete(forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { store.remove(key, .shared); return true }
        #endif
        if EnterSpaceScreenshotMode.isActive { return true }   // screenshot mode never touches the keychain
        // Delete from BOTH the data-protection keychain (canonical) and the
        // legacy login keychain. If a stale legacy copy survived the migration,
        // leaving it behind would let `getData`'s self-healing fallback
        // resurrect the key after the user deleted it.
        var ok = true
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                // Delete from iCloud Keychain too
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            // Add access group for sharing with extensions (iOS + macOS, not tvOS)
            query[kSecAttrAccessGroup as String] = accessGroup
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

            let status = ESKeychain.delete(query as CFDictionary)
            ok = ok && (status == errSecSuccess || status == errSecItemNotFound)
        }
        return ok
    }

    /// Tri-state presence check that, unlike `exists(forKey:)`, distinguishes
    /// "the item is definitively not there" from "the keychain couldn't be
    /// consulted right now" (locked device → errSecInteractionNotAllowed
    /// -25308, entitlement problems, etc.). Callers deciding whether encrypted
    /// data is *permanently* unreadable must treat `.inaccessible` as
    /// transient — the key material may still exist.
    public enum ItemAvailability {
        case available
        case absent
        case inaccessible(OSStatus)
    }

    /// Availability of a keychain item. Presence check only — no data is
    /// returned, so this never triggers an ACL prompt against the legacy store.
    public func availability(forKey key: String) -> ItemAvailability {
        #if DEBUG
        if let store = Self.testStore {
            if store.refuseReads { return .inaccessible(errSecInteractionNotAllowed) }
            return store.peek(key, .shared) == nil ? .absent : .available
        }
        #endif
        // Screenshot mode never touches the keychain, so nothing can be
        // *known* to be present or absent.
        if EnterSpaceScreenshotMode.isActive { return .inaccessible(errSecInteractionNotAllowed) }

        var transientError: OSStatus?
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecReturnData as String: false,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            query[kSecAttrAccessGroup as String] = accessGroup
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

            let status = ESKeychain.copyMatching(query as CFDictionary, nil)
            if status == errSecSuccess { return .available }
            if status != errSecItemNotFound { transientError = status }
            #if !os(macOS)
            break   // no legacy keychain off macOS — one pass is enough
            #endif
        }
        if let status = transientError { return .inaccessible(status) }
        return .absent
    }

    /// Check if a key exists in the Keychain
    /// - Parameter key: The key to check
    /// - Returns: True if the key exists
    public func exists(forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { return store.peek(key, .shared) != nil }
        #endif
        if EnterSpaceScreenshotMode.isActive { return false }   // see getData(forKey:)
        // Presence check only — no data is returned, so this never triggers an
        // ACL prompt even against the legacy store. Check data-protection
        // first, then legacy for items not yet migrated.
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecReturnData as String: false,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
            ]
            query[kSecAttrAccessGroup as String] = accessGroup
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

            if ESKeychain.copyMatching(query as CFDictionary, nil) == errSecSuccess { return true }
            #if !os(macOS)
            break   // no legacy keychain off macOS — one pass is enough
            #endif
        }
        return false
    }

    // MARK: - iCloud-Synchronizable Storage (team-prefixed access group)

    /// Store a string as a SYNCHRONIZABLE iCloud Keychain item.
    ///
    /// Unlike the generic `setString`, no `kSecAttrAccessGroup` is set, so
    /// the item lands in the TEAM-PREFIXED default group
    /// (`$(AppIdentifierPrefix)com.blainemiller.ReSpace` — deliberately
    /// listed FIRST in every target's keychain-access-groups; see the
    /// comment in EnterSpace.entitlements). Only team-prefixed groups
    /// participate in iCloud Keychain replication — items pinned to the App
    /// Group ("group.…") never leave the device, which is why the generic
    /// `setString`'s synchronizable flag has no cross-device effect.
    /// Honors the user's iCloud opt-out the same way `setData` does.
    @discardableResult
    public func setStringSynchronizable(_ value: String, forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { return store.write(Data(value.utf8), key, .synchronizable) }
        #endif
        guard let data = value.data(using: .utf8) else { return false }
        if EnterSpaceScreenshotMode.isActive { return true }   // never write the keychain during capture

        // Update-first (avoids the delete-then-add race with iCloud Keychain
        // sync), matching any existing sync flavor of the item.
        let searchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true   // see useDataProtectionRationale
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            // Synchronizable items must NOT use a ThisDeviceOnly class.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        var status = ESKeychain.update(searchQuery as CFDictionary, updateAttrs as CFDictionary)

        if status == errSecItemNotFound {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked,
                kSecAttrSynchronizable as String: SharedData.iCloudSyncEnabled,
                kSecUseDataProtectionKeychain as String: true
            ]
            status = ESKeychain.add(addQuery as CFDictionary, nil)
        }

        if status != errSecSuccess {
            fputs("⚠️ [KeychainManager] Failed to store synchronizable \(key): \(status)\n", stderr)
            return false
        }
        return true
    }

    /// Retrieve a string stored via `setStringSynchronizable`. Searched
    // MARK: - Telling "locked" apart from "not there"
    //
    // `getString` answers nil for BOTH, and callers cannot act correctly on
    // that. The shared RC password is the case that bit: a locked keychain
    // read nil, `sharedPassword` fell through every fallback and returned "",
    // `getOrGenerateSharedPassword` concluded there was no password and
    // GENERATED A NEW ONE — rewriting htpasswd, restarting the RC server, and
    // invalidating every request already in flight. Observed as 67 store
    // failures with -25308 followed by an `Unauthorized request from
    // enter-space` storm, with a repair mid-step.
    //
    // A locked keychain must never cause a credential to be rotated. These
    // statuses mean "ask again later", and nothing may treat them as absence.
    public static let blockedStatuses: Set<OSStatus> = [
        errSecInteractionNotAllowed,   // -25308: would need a prompt, cannot show one
        errSecAuthFailed,              // -25293
        errSecUserCanceled,            // -128
        errSecNotAvailable,            // -25291: keychain not available at all
    ]

    /// True when the most recent read was refused rather than answered.
    ///
    /// Deliberately a fact about the KEYCHAIN, not about one key: when it is
    /// locked, every read is refused, and callers want to know "can I trust a
    /// nil right now" rather than "did this specific key fail".
    public private(set) var lastReadWasBlocked = false

    /// Coalesces repeated identical keychain failures into one line per
    /// key+status per minute, with a count of what it swallowed.
    ///
    /// A locked keychain refuses EVERY read, and the hot paths that read it
    /// (the sync poller's auth header, the FPE password cache) run several
    /// times a second. Unthrottled, that produced 176,011 lines in a week —
    /// noise that buried every real diagnostic in the log and made the file
    /// itself the largest thing in the container. A locked keychain is one
    /// fact; it deserves one line, not ten a second.
    private let failureLogLock = NSLock()
    private var failureLogState: [String: (lastEmitted: Date, suppressed: Int)] = [:]
    private static let failureLogInterval: TimeInterval = 60

    func logKeychainFailure(operation: String, key: String, status: OSStatus) {
        let signature = "\(operation)|\(key)|\(status)"
        let now = Date()
        var message: String?

        failureLogLock.lock()
        if let state = failureLogState[signature] {
            if now.timeIntervalSince(state.lastEmitted) >= Self.failureLogInterval {
                let swallowed = state.suppressed
                failureLogState[signature] = (now, 0)
                message = swallowed > 0
                    ? "⚠️ [KeychainManager] Failed to \(operation) \(key): \(status) (\(swallowed) more since the last line)"
                    : "⚠️ [KeychainManager] Failed to \(operation) \(key): \(status)"
            } else {
                failureLogState[signature] = (state.lastEmitted, state.suppressed + 1)
            }
        } else {
            failureLogState[signature] = (now, 0)
            message = "⚠️ [KeychainManager] Failed to \(operation) \(key): \(status)"
        }
        failureLogLock.unlock()

        if let message { print(message) }
    }

    private func noteReadStatus(_ status: OSStatus) {
        if Self.blockedStatuses.contains(status) {
            lastReadWasBlocked = true
        } else if status == errSecSuccess || status == errSecItemNotFound {
            lastReadWasBlocked = false
        }
    }

    /// without an access group (covers every group the app is entitled to,
    /// including the team-prefixed default the write lands in).
    public func getStringSynchronizable(forKey key: String) -> String? {
        #if DEBUG
        if let store = Self.testStore {
            return store.read(key, .synchronizable, manager: self).flatMap { String(data: $0, encoding: .utf8) }
        }
        #endif
        if EnterSpaceScreenshotMode.isActive { return nil }   // see getData(forKey:)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true
        ]
        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        noteReadStatus(status)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecSuccess && status != errSecItemNotFound {
                logKeychainFailure(operation: "retrieve synchronizable", key: key, status: status)
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Delete a synchronizable item (both sync flavors, no access group so
    /// the team-prefixed default copy is covered).
    @discardableResult
    public func deleteSynchronizable(forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { store.remove(key, .synchronizable); return true }
        #endif
        if EnterSpaceScreenshotMode.isActive { return true }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = ESKeychain.delete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Device-Local Storage (not synced via iCloud)

    /// Store raw data in the device-local Keychain (not synchronized across devices).
    /// `accessible` must be a `…ThisDeviceOnly` class; pass
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` for items an
    /// extension has to read while the device is locked.
    @discardableResult
    public func setDataDeviceLocal(_ data: Data, forKey key: String,
                                   accessible: CFString = kSecAttrAccessibleWhenUnlockedThisDeviceOnly) -> Bool {
        #if DEBUG
        if let store = Self.testStore { return store.write(data, key, .deviceLocal) }
        #endif
        if EnterSpaceScreenshotMode.isActive { return true }   // screenshot mode never writes the keychain
        deleteDeviceLocal(forKey: key)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible,
            kSecAttrSynchronizable as String: false
        ]
        query[kSecAttrAccessGroup as String] = accessGroup
        query[kSecUseDataProtectionKeychain as String] = true   // see useDataProtectionRationale

        let status = ESKeychain.add(query as CFDictionary, nil)
        if status != errSecSuccess {
            logKeychainFailure(operation: "store device-local data", key: key, status: status)
            return false
        }
        return true
    }

    /// Retrieve raw data from the device-local Keychain.
    public func getDataDeviceLocal(forKey key: String) -> Data? {
        if EnterSpaceScreenshotMode.isActive { return nil }   // see getData(forKey:)
        return copyDeviceLocalData(forKey: key)
    }

    /// Reads a device-local (non-synced) item, preferring the data-protection
    /// keychain and falling back to the legacy login keychain on macOS, self-
    /// healing the item into the data-protection store on a legacy hit.
    private func copyDeviceLocalData(forKey key: String) -> Data? {
        #if DEBUG
        if let store = Self.testStore { return store.read(key, .deviceLocal, manager: self) }
        #endif
        func read(dataProtection: Bool) -> Data? {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrSynchronizable as String: false
            ]
            query[kSecAttrAccessGroup as String] = accessGroup
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            var result: AnyObject?
            let status = ESKeychain.copyMatching(query as CFDictionary, &result)
            // Record the REASON, not just the failure. Callers that would
            // otherwise mint a replacement for a missing item must be able to
            // tell "there is no such item" from "I am not allowed to look
            // right now" — see `lastReadWasBlocked`. Without this, a
            // device-local read refused by a locked keychain looked exactly
            // like a first run.
            noteReadStatus(status)
            guard status == errSecSuccess else {
                if status != errSecItemNotFound {
                    logKeychainFailure(operation: "retrieve device-local data", key: key, status: status)
                }
                return nil
            }
            return result as? Data
        }

        if let data = read(dataProtection: true) { return data }
        #if os(macOS)
        if let data = read(dataProtection: false) {
            _ = setDataDeviceLocal(data, forKey: key)   // promote into data-protection store
            return data
        }
        #endif
        return nil
    }

    /// Store a string in the device-local Keychain (not synchronized across devices).
    /// Use this for settings that are machine-specific, such as proxy configuration.
    @discardableResult
    public func setStringDeviceLocal(_ value: String, forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { return store.write(Data(value.utf8), key, .deviceLocal) }
        #endif
        guard let data = value.data(using: .utf8) else { return false }

        // Delete any existing item first (both sync and local to avoid duplicates)
        deleteDeviceLocal(forKey: key)

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            // Explicitly NOT synchronizable — device-local only
            kSecAttrSynchronizable as String: false
        ]
        query[kSecAttrAccessGroup as String] = accessGroup
        query[kSecUseDataProtectionKeychain as String] = true   // see useDataProtectionRationale

        let status = ESKeychain.add(query as CFDictionary, nil)
        if status != errSecSuccess {
            print("⚠️ [KeychainManager] Failed to store device-local \(key): \(status)")
            return false
        }
        return true
    }

    /// Retrieve only the iCloud-synced copy of `key` (not a device-local
    /// one with the same name, which `getString` may return instead).
    public func getStringSynced(forKey key: String) -> String? {
        #if DEBUG
        if let store = Self.testStore {
            return store.read(key, .shared, manager: self).flatMap { String(data: $0, encoding: .utf8) }
        }
        #endif
        if EnterSpaceScreenshotMode.isActive { return nil }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: true
        ]
        query[kSecAttrAccessGroup as String] = accessGroup
        query[kSecUseDataProtectionKeychain as String] = true
        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        noteReadStatus(status)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Retrieve a device-local string from the Keychain.
    public func getStringDeviceLocal(forKey key: String) -> String? {
        if EnterSpaceScreenshotMode.isActive { return nil }   // see getData(forKey:)
        guard let data = copyDeviceLocalData(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func deleteDeviceLocal(forKey key: String) -> Bool {
        #if DEBUG
        if let store = Self.testStore { store.remove(key, .deviceLocal); return true }
        #endif
        // Remove from both the data-protection and legacy stores so a stale
        // legacy copy can't be promoted back by a later device-local read.
        var ok = true
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: key,
                kSecAttrSynchronizable as String: false
            ]
            query[kSecAttrAccessGroup as String] = accessGroup
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }

            let status = ESKeychain.delete(query as CFDictionary)
            ok = ok && (status == errSecSuccess || status == errSecItemNotFound)
        }
        return ok
    }

    // MARK: - One-time data-protection keychain migration

    /// One-time, idempotent migration of every keychain item this app owns from
    /// the macOS legacy login keychain into the data-protection keychain.
    ///
    /// Until an item lives in the data-protection keychain its access is
    /// governed by a per-application ACL, which prompts ("Enter Space wants to
    /// use confidential information…") on every build whose code signature
    /// isn't already trusted for that item. Migrating once moves governance to
    /// the app's `keychain-access-groups` entitlement, after which every
    /// same-team build (App Store / TestFlight / dev) reads everything with no
    /// prompt. Reading each legacy item's data during the copy may itself
    /// trigger that ACL prompt — but only this once, on the first launch of the
    /// build that ships this change.
    ///
    /// Covers all three services this app stores under — KeychainManager's
    /// generic items, `SSHKeyManager`'s keys, and `GitCredentialStore`'s PATs —
    /// by enumerating every item per service (so dynamic UUID/host accounts are
    /// caught) and faithfully recreating each in the data-protection keychain,
    /// preserving its account, access group, accessibility, and synchronizable
    /// flag. No-op on non-macOS platforms (there is no legacy keychain) and on
    /// repeat launches once `SharedData.didMigrateDataProtectionKeychain` is set.
    /// Safe to call from app launch on the main thread.
    public func migrateLegacyKeychainToDataProtection() {
        if EnterSpaceScreenshotMode.isActive { return }   // never touch the keychain during capture
        #if os(macOS)
        guard !SharedData.didMigrateDataProtectionKeychain else { return }

        let services = [
            service,                                 // KeychainManager generic items
            "com.blainemiller.ReSpace.sshkeys",      // SSHKeyManager (private/public/metadata)
            "com.blainemiller.ReSpace.git-pat"       // GitCredentialStore PATs
        ]
        for svc in services {
            migrateLegacyService(svc)
        }

        SharedData.didMigrateDataProtectionKeychain = true
        #endif
    }

    #if os(macOS)
    /// Enumerate every legacy-keychain item for `svc` (across both sync flavors
    /// and all access groups the app is entitled to) and recreate it in the
    /// data-protection keychain.
    private func migrateLegacyService(_ svc: String) {
        // No access group in the query → matches items in ANY of the app's
        // keychain-access-groups, including SSHKeyManager's items (written
        // without an explicit group, so they land in the team-prefixed default).
        // No kSecUseDataProtectionKeychain → reads the legacy login keychain.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            if status != errSecItemNotFound {
                fputs("⚠️ [KeychainManager] migrate \(svc): enumerate failed \(status)\n", stderr)
            }
            return
        }

        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data else { continue }

            var addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecUseDataProtectionKeychain as String: true,
                // Preserve the original sync flag and accessibility so synced
                // items keep syncing and device-only items stay device-only.
                kSecAttrSynchronizable as String: (item[kSecAttrSynchronizable as String] as? Bool) ?? false,
                kSecAttrAccessible as String: item[kSecAttrAccessible as String] ?? kSecAttrAccessibleWhenUnlocked
            ]
            // Preserve the item's original access group so reads that pin a
            // group (KeychainManager / GitCredentialStore) still resolve to it,
            // and group-less reads (SSHKeyManager) still hit the default.
            if let group = item[kSecAttrAccessGroup as String] as? String {
                addQuery[kSecAttrAccessGroup as String] = group
            }

            let addStatus = ESKeychain.add(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess && addStatus != errSecDuplicateItem {
                fputs("⚠️ [KeychainManager] migrate \(svc)/\(account): add failed \(addStatus)\n", stderr)
            }
        }
    }
    #endif
}

// MARK: - Keychain Keys

extension KeychainManager {
    /// Key for the rclone configuration
    public static let rcloneConfigKey = "enter-space-rclone-config"

    /// Key for the shared rotating password
    public static let sharedPasswordKey = "enter-space-shared-password"

    /// Key for the password last rolled timestamp
    public static let passwordLastRolledKey = "enter-space-password-last-rolled"

    /// Key for the htpasswd username (web UI authentication)
    public static let webUsernameKey = "enter-space-web-username"

    /// Key for the htpasswd password (web UI authentication)
    public static let webPasswordKey = "enter-space-web-password"

    /// Device-local key for user-defined rclone environment variables (JSON dict, not synced)
    public static let rcloneEnvVarsKey = "enter-space-rclone-env-vars"

    /// User-supplied password for an encrypted `rclone.conf` (RCLONE_ENCRYPT_V0
    /// prefix). Synced via iCloud Keychain so a user with multiple devices
    /// doesn't have to re-enter on each one. Falls back to the device
    /// keychain if iCloud is unavailable. The FPE never reads this directly
    /// — see `RcloneConfPasswordManager` for the cached-derived-key flow
    /// that keeps scrypt out of the 5 MB FPE jetsam window.
    public static let rcloneConfPasswordKey = "enter-space-rclone-conf-password"
}

// MARK: - Password History

// nonisolated: read by EncryptedSQLiteStore's DEK-unwrap fallback off-main.
nonisolated extension KeychainManager {
    private static let passwordHistoryKey = "enter-space-password-history"
    private static let maxPasswordHistory = 20

    public func pushPasswordHistory(_ oldPassword: String) {
        guard !oldPassword.isEmpty else { return }
        var history = passwordHistory()
        history.removeAll { $0 == oldPassword }
        history.insert(oldPassword, at: 0)
        if history.count > Self.maxPasswordHistory {
            history = Array(history.prefix(Self.maxPasswordHistory))
        }
        guard let data = try? JSONEncoder().encode(history),
              let json = String(data: data, encoding: .utf8)
        else { return }
        setStringDeviceLocal(json, forKey: Self.passwordHistoryKey)
    }

    public func passwordHistory() -> [String] {
        guard let json = getStringDeviceLocal(forKey: Self.passwordHistoryKey),
              let data = json.data(using: .utf8),
              let array = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return array
    }
}

// MARK: - Rclone Environment Variable Helpers

extension KeychainManager {
    /// Returns the user-defined rclone environment variables stored on this device.
    /// Returns an ordered list of (key, value) pairs so the UI can display them stably.
    public func getRcloneEnvironmentVariables() -> [(key: String, value: String)] {
        guard let json = getStringDeviceLocal(forKey: Self.rcloneEnvVarsKey),
              let data = json.data(using: .utf8),
              let array = try? JSONDecoder().decode([[String: String]].self, from: data)
        else { return [] }

        return array.compactMap { dict in
            guard let k = dict["key"], let v = dict["value"] else { return nil }
            return (key: k, value: v)
        }
    }

    /// Persists the user-defined rclone environment variables to the device-local Keychain.
    @discardableResult
    public func setRcloneEnvironmentVariables(_ vars: [(key: String, value: String)]) -> Bool {
        let array = vars.map { ["key": $0.key, "value": $0.value] }
        guard let data = try? JSONEncoder().encode(array),
              let json = String(data: data, encoding: .utf8)
        else { return false }

        return setStringDeviceLocal(json, forKey: Self.rcloneEnvVarsKey)
    }

    /// Returns env vars as a JSON dict string suitable for passing to rclone Go code.
    /// Format: `{"KEY":"VALUE",...}` — keys set later in the array win on duplicates.
    public func getRcloneEnvironmentVariablesJSON() -> String {
        let vars = getRcloneEnvironmentVariables()
        guard !vars.isEmpty else { return "" }

        var dict: [String: String] = [:]
        for pair in vars { dict[pair.key] = pair.value }

        guard let data = try? JSONEncoder().encode(dict),
              let json = String(data: data, encoding: .utf8)
        else { return "" }

        return json
    }
}
