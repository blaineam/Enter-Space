//
//  StableLocalDBKEK.swift
//  EnterSpaceShared
//
//  A STABLE, never-rolling Key Encryption Key for the app's long-running
//  encrypted local caches (bandwidth history, media index, offline pins,
//  watch-sync, doppel hash cache, execution history, MediaStream cache,
//  theater artwork).
//
//  WHY: `Rclone.sharedPassword` is the rolling RC-server *auth* password.
//  It rotates every 24h (`rollPassword()`) and returns "" whenever the
//  app is locked / not yet unlocked. Caches whose envelope KEK derived
//  from it became unreadable the moment that password changed or was
//  empty — which is exactly the "bandwidth history resets / Keep Offline
//  does nothing / couldn't open the offline files database" class of bugs.
//
//  The KEK is a random 256-bit value generated once and replicated to
//  three tiers (Keychain device-local + App Group UserDefaults + iCloud
//  KVS), read back in priority order, and mirrored forward whenever it's
//  found in a lower tier. Minting a *new* KEK is only allowed when every
//  tier is provably empty (Keychain `.absent` + no app-group + no KVS) —
//  never when the Keychain is merely locked/inaccessible. Minting while
//  the real key still exists permanently orphans every encrypted DB that
//  was wrapped under it.
//

import Foundation
import CryptoKit

public enum StableLocalDBKEK {

    /// Namespaced stable KEKs. Each subsystem gets its own random value so
    /// they can be rotated/migrated independently and a compromise of one
    /// cache's key never exposes another.
    public enum Purpose: String, CaseIterable {
        case offlineFiles = "offline-files"
        case watchSync = "watch-sync"
        case theaterArtwork = "theater-artwork"
        case bandwidth = "bandwidth"
        case doppelHash = "doppel-hash"
        case mediaIndex = "media-index"
        case executionHistory = "execution-history"
        case mediaStreamCache = "mediastream-cache"
        /// `BackupCatalog` — the local index of every backup run. Gets its own
        /// purpose rather than borrowing another's: it is the only one of these
        /// stores whose contents describe the SHAPE of the user's entire
        /// filesystem (every path, size and modification time that has ever
        /// been backed up), so isolating its key from the media and offline
        /// caches is the whole reason this enum exists.
        case backupCatalog = "backup-catalog"
        /// `MusicIndexStore` — the Music library's song index and album covers.
        case musicIndex = "music-index"

        nonisolated var keychainKey: String { "enter-space-stable-db-kek-\(rawValue)" }
        nonisolated var kvsKey: String { "enter-space-stable-db-kek-\(rawValue)-v1" }
    }

    /// Outcome of resolving a purpose's stable KEK.
    public enum ResolveResult: Equatable {
        /// A KEK string is available (from any tier, or freshly minted on
        /// first-ever use when every tier is provably empty).
        case ready(String)
        /// The real key may still exist (Keychain locked/denied, or a tier
        /// could not be consulted). Callers MUST NOT open/recreate durable
        /// DBs under a replacement key — retry later.
        case unavailable
    }

    /// Resolve the stable KEK without ever minting a replacement while the
    /// real key might still exist. Prefer this for durable encrypted stores.
    public static func resolve(for purpose: Purpose) -> ResolveResult {
        if EnterSpaceScreenshotMode.isActive {
            return .ready("screenshot-stable-db-kek-\(purpose.rawValue)")
        }

        // Tier 1: Keychain (primary secure store).
        if let kc = KeychainManager.shared.getStringDeviceLocal(forKey: purpose.keychainKey),
           !kc.isEmpty {
            mirror(kc, for: purpose, toKeychain: false, kvsInBackground: true)
            return .ready(kc)
        }

        // Tier 2: App Group UserDefaults — survives Keychain ACL churn.
        if let ud = UserDefaults.appGroup.string(forKey: purpose.keychainKey),
           !ud.isEmpty {
            mirror(ud, for: purpose, toKeychain: true, kvsInBackground: true)
            return .ready(ud)
        }

        // Tier 3: iCloud KVS (recover from a paired device). A daemon that is not
        // answering says nothing about whether a key exists, and minting below
        // would orphan one a paired device could still hand over.
        if ICloudKVSGate.shouldAvoidOnThisThread { return .unavailable }
        if let kvs = ICloudKVSGate.store {
            kvs.synchronize()
            if let cloud = kvs.string(forKey: purpose.kvsKey),
               !cloud.isEmpty {
                mirror(cloud, for: purpose, toKeychain: true)
                return .ready(cloud)
            }
        }

        // Nothing resolved. Only mint when Keychain proves the item is
        // absent — never when it is merely inaccessible.
        switch KeychainManager.shared.availability(forKey: purpose.keychainKey) {
        case .absent:
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            let kek = Data(bytes).base64EncodedString()
            mirror(kek, for: purpose, toKeychain: true)
            return .ready(kek)
        case .available, .inaccessible:
            return .unavailable
        }
    }

    /// Convenience for call sites that already treat missing KEK as a soft
    /// failure. Returns `nil` when `resolve` is `.unavailable`.
    public static func valueIfAvailable(for purpose: Purpose) -> String? {
        if case .ready(let s) = resolve(for: purpose) { return s }
        return nil
    }

    /// Backward-compatible non-optional accessor.
    ///
    /// **Prefer `resolve(for:)` / `valueIfAvailable(for:)` for durable stores.**
    /// This returns the ready KEK when available; when unavailable it returns
    /// an empty string so existing call sites that build a
    /// `stableWithLegacyFallback` do not crash — but those call sites must
    /// still treat empty stable as "do not open / do not recreate".
    public static func value(for purpose: Purpose) -> String {
        valueIfAvailable(for: purpose) ?? ""
    }

    /// Rolling RC passwords that may still unwrap a DEK written by older
    /// builds (current shared password + keychain history, de-duplicated,
    /// non-empty only). Use as the `legacy` array for
    /// `.stableWithLegacyFallback`.
    ///
    /// `nonisolated` so EncryptedSQLite / cache open paths can call this from
    /// background work under SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor (tvOS).
    /// Reads the Keychain directly with a string key (not the MainActor-isolated
    /// `Rclone.sharedPassword` accessor).
    nonisolated public static func legacyRollingPasswords() -> [String] {
        // Keep in lockstep with KeychainManager.sharedPasswordKey.
        let passwordKey = "enter-space-shared-password"
        var keys: [String] = []
        if let current = KeychainManager.shared.getString(forKey: passwordKey),
           !current.isEmpty {
            keys.append(current)
        }
        for old in KeychainManager.shared.passwordHistory() where !old.isEmpty {
            if !keys.contains(old) { keys.append(old) }
        }
        return keys
    }

    /// Build the standard durable KEK source for a purpose, or `nil` when
    /// the stable KEK cannot be resolved (caller must not open/recreate).
    public static func durableKEKSource(for purpose: Purpose) -> EncryptedSQLiteKEKSource? {
        guard let stable = valueIfAvailable(for: purpose), !stable.isEmpty else { return nil }
        return .stableWithLegacyFallback(
            stable: stable,
            legacy: { legacyRollingPasswords() }
        )
    }

    /// The KEK source for a process that only READS a durable store another
    /// process owns (the Files extension reading the app's Keep Offline
    /// mirrors). Looks in the Keychain, then the App Group copy, and stops:
    /// it never mints, never mirrors, and never asks iCloud (a synchronous
    /// daemon call the extension must not block on). nil when neither tier has
    /// the key: nothing has been kept offline yet, or the device has not been
    /// unlocked since it started (both tiers are unreadable until then).
    ///
    /// With the device locked AFTER first unlock the Keychain copy is refused
    /// (it is a when-unlocked item) and the App Group copy answers.
    public static func existingKEKSource(for purpose: Purpose) -> EncryptedSQLiteKEKSource? {
        var stable: String?
        if EnterSpaceScreenshotMode.isActive {
            stable = "screenshot-stable-db-kek-\(purpose.rawValue)"
        } else if let kc = KeychainManager.shared.getStringDeviceLocal(forKey: purpose.keychainKey), !kc.isEmpty {
            stable = kc
        } else if let ud = UserDefaults.appGroup.string(forKey: purpose.keychainKey), !ud.isEmpty {
            stable = ud
        }
        guard let stable else { return nil }
        return .stableWithLegacyFallback(stable: stable, legacy: { legacyRollingPasswords() })
    }

    /// Replicate a KEK to the lower tiers.
    ///
    /// `kvsInBackground`: the KEK was just found in the Keychain or App Group, so
    /// it is already safe on this device and the iCloud copy is a refresh.
    /// `set` + `synchronize` are synchronous XPC calls to syncdefaultsd, and this
    /// runs on whatever thread opens an encrypted store — at launch, the main
    /// thread. A wedged daemon froze the app there (7.2.3 (1178)). So the refresh
    /// goes to a background queue, and only when the value differs from what this
    /// process last sent. A newly minted or cloud-recovered KEK is still written
    /// before returning: that copy is the one a new device recovers from.
    private static func mirror(_ kek: String, for purpose: Purpose, toKeychain: Bool,
                               kvsInBackground: Bool = false) {
        if EnterSpaceScreenshotMode.isActive { return }
        if toKeychain {
            _ = KeychainManager.shared.setStringDeviceLocal(kek, forKey: purpose.keychainKey)
        }
        UserDefaults.appGroup.set(kek, forKey: purpose.keychainKey)

        guard kvsInBackground else {
            writeKVS(kek, forKey: purpose.kvsKey)
            noteMirrored(kek, forKey: purpose.kvsKey)
            return
        }
        guard noteMirrored(kek, forKey: purpose.kvsKey) else { return }
        mirrorQueue.async { writeKVS(kek, forKey: purpose.kvsKey) }
    }

    private nonisolated static let mirrorQueue = DispatchQueue(label: "es.stable-kek.kvs-mirror", qos: .utility)
    private nonisolated static let mirrorLock = NSLock()
    /// nonisolated(unsafe): every access goes through `mirrorLock`.
    private nonisolated(unsafe) static var mirroredToKVS: [String: String] = [:]

    /// Records `value` as the last one sent for `key`. True when it differs from
    /// the previous one (the caller should send it).
    @discardableResult
    private nonisolated static func noteMirrored(_ value: String, forKey key: String) -> Bool {
        mirrorLock.lock()
        defer { mirrorLock.unlock() }
        if mirroredToKVS[key] == value { return false }
        mirroredToKVS[key] = value
        return true
    }

    /// Test hook standing in for the iCloud KVS write (a wedged daemon is
    /// simulated by a writer that never returns). nil means the real store.
    nonisolated(unsafe) static var kvsWriter: ((_ key: String, _ value: String) -> Void)?

    nonisolated static func _resetMirrorStateForTests() {
        mirrorLock.lock()
        mirroredToKVS.removeAll()
        mirrorLock.unlock()
    }
    /// Blocks until every queued background KVS write has run.
    nonisolated static func _drainMirrorQueueForTests() { mirrorQueue.sync {} }

    private static func writeKVS(_ value: String, forKey key: String) {
        #if os(tvOS)
        // An Apple TV only fills an empty iCloud slot: it writes when iCloud
        // has answered and holds no key, and never replaces one.
        guard !ICloudKVSGate.daemonIsSilent, let cloud = ICloudKVSGate.store else { return }
        cloud.synchronize()
        if cloud.string(forKey: key)?.isEmpty == false { return }
        #endif
        if let writer = kvsWriter { writer(key, value); return }
        guard let kvs = ICloudKVSGate.store else { return }
        kvs.set(value, forKey: key)
        kvs.synchronize()
    }
}
