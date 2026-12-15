//
//  WatchHiddenPasscodeStore.swift
//  EnterSpaceWatch
//
//  Secure storage + verification for the custom "hidden content" passcode
//  that gates the watch's reveal-hidden-items flow.
//
//  WHY A CUSTOM PASSCODE: watchOS does not let an app trigger the device
//  passcode / biometric prompt the way iOS does — there is no usable
//  `LAContext` `deviceOwnerAuthentication` evaluation surface on watchOS,
//  so the app has to own the passcode itself. This is the analog of the
//  Apple-TV unlock: a time-limited reveal, here gated by a 4–6 digit code
//  the user sets in the watch app's settings.
//
//  AT REST: we never store the passcode. The salted-hash derivation lives
//  in the shared, unit-tested WatchHiddenPasscodeHash (WatchSyncKit); this
//  type only owns the WATCH Keychain envelope. The item is device-local
//  (NOT synchronizable) and accessible only when the watch is unlocked, so
//  a Keychain dump yields only (salt, hash) — useless without brute-forcing
//  the code, which never touches disk in the clear.
//

import Foundation
import Security

/// Outcome of a set/change/verify operation, surfaced to the UI.
enum WatchPasscodeResult: Equatable {
    case ok
    case incorrect
    case notConfigured
    case invalidFormat
    case storageError
}

/// Keychain-backed passcode store. All crypto delegates to the shared
/// WatchHiddenPasscodeHash so the logic is testable without a watch host.
enum WatchHiddenPasscodeStore {

    private static let service = "com.blainemiller.ReSpace.watchhiddenpasscode"
    private static let account = "hidden-passcode"

    static var minDigits: Int { WatchHiddenPasscodeHash.minDigits }
    static var maxDigits: Int { WatchHiddenPasscodeHash.maxDigits }

    /// True when `code` is 4–6 ASCII digits.
    static func isValidFormat(_ code: String) -> Bool {
        WatchHiddenPasscodeHash.isValidFormat(code)
    }

    /// True when a passcode has been set on this watch.
    static func isConfigured() -> Bool {
        loadRecord() != nil
    }

    /// Set the hidden-content passcode when NONE is configured yet (first-time
    /// set). If a passcode already exists this REFUSES — changing an existing
    /// code must go through `changePasscode(current:new:)`, which proves
    /// knowledge of the current code first (C2). Returns `.incorrect` when a
    /// code already exists so the caller routes through the change flow.
    @discardableResult
    static func setPasscode(_ code: String) -> WatchPasscodeResult {
        guard !isConfigured() else { return .incorrect }
        return write(code)
    }

    /// CHANGE an existing passcode (C2): the caller MUST supply the CURRENT
    /// code, which is verified before the new code replaces it. A wrong
    /// current code never changes anything. `.notConfigured` when there is no
    /// existing code to change (use `setPasscode` for the first-time set).
    @discardableResult
    static func changePasscode(current: String, new: String) -> WatchPasscodeResult {
        switch verify(current) {
        case .ok:
            return write(new)
        case .notConfigured:
            return .notConfigured
        default:
            return .incorrect
        }
    }

    /// Low-level write used by both first-time set and change-after-verify.
    private static func write(_ code: String) -> WatchPasscodeResult {
        guard let record = WatchHiddenPasscodeHash.makeRecord(for: code) else {
            return .invalidFormat
        }
        guard let data = try? JSONEncoder().encode(record), store(data) else {
            return .storageError
        }
        return .ok
    }

    /// Verify an entered code against the stored salted hash. Never reveals
    /// on mismatch; `.notConfigured` when no code has been set.
    static func verify(_ code: String) -> WatchPasscodeResult {
        guard let record = loadRecord() else { return .notConfigured }
        return WatchHiddenPasscodeHash.verify(code, against: record) ? .ok : .incorrect
    }

    /// REMOVE the passcode after proving knowledge of the CURRENT code (C2).
    /// A wrong code leaves the passcode in place. `.notConfigured` when there
    /// is nothing to remove. On a correct code the Keychain item is deleted.
    @discardableResult
    static func removePasscode(verifying current: String) -> WatchPasscodeResult {
        switch verify(current) {
        case .ok:
            return clear() ? .ok : .storageError
        case .notConfigured:
            return .notConfigured
        default:
            return .incorrect
        }
    }

    /// Remove the stored passcode (UNCONDITIONAL). Internal: callers that face
    /// the user must go through `removePasscode(verifying:)` so a removal can
    /// never bypass the current-code check (C2).
    @discardableResult
    private static func clear() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: - Keychain

    private static func loadRecord() -> WatchHiddenPasscodeHash.Record? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let record = try? JSONDecoder().decode(WatchHiddenPasscodeHash.Record.self, from: data) else {
            return nil
        }
        return record
    }

    private static func store(_ data: Data) -> Bool {
        // Update-then-add. Device-local (synchronizable = false) so the
        // hidden-content passcode never replicates off this watch.
        let search: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(search as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            let add: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                kSecAttrSynchronizable as String: false,
                kSecUseDataProtectionKeychain as String: true
            ]
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess
    }
}
