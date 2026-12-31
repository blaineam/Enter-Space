//
//  Rclone.swift
//  iRclone
//
//  Created by Levente Varga on 2/17/20.
//  Copyright © 2020 Levente V. All rights reserved.
//

import UniformTypeIdentifiers
import Foundation
import Rclone
import os

// MARK: - Debug Mode
// Reads from SharedData.debugModeEnabled (toggled in Developer Mode settings).
// When enabled, heavy diagnostic logging is written for sync stall investigation.
// All debug output is written to the app's .log file (Documents/EnterSpace.log).
var DEBUG_MODE: Bool { SharedData.debugModeEnabled }

// MARK: - Log Sanitization
// Redacts values for keys that look like secrets (tokens, passwords, keys, etc.)
// so debug logs never leak credentials even when DEBUG_MODE is on.
private let sensitiveKeyPatterns: [String] = [
    "token", "password", "pass", "secret", "key", "credential",
    "auth", "client_id", "client_secret", "access_token", "refresh_token",
    "service_account", "app_key", "app_secret", "account", "sas_url",
    "access_key_id", "secret_access_key", "session_token"
]

/// Returns true if a key name looks like it holds a secret value.
private func isSensitiveKey(_ key: String) -> Bool {
    let lower = key.lowercased()
    return sensitiveKeyPatterns.contains { lower.contains($0) }
}

/// Recursively sanitizes a dictionary, replacing secret values with "[REDACTED]".
func sanitizeForLogging(_ dict: [String: Any]) -> [String: Any] {
    var result = [String: Any]()
    for (key, value) in dict {
        if isSensitiveKey(key) {
            result[key] = "[REDACTED]"
        } else if let nested = value as? [String: Any] {
            result[key] = sanitizeForLogging(nested)
        } else if let array = value as? [[String: Any]] {
            result[key] = array.map { sanitizeForLogging($0) }
        } else {
            result[key] = value
        }
    }
    return result
}

/// Sanitizes a JSON string by parsing, redacting secrets, and re-serializing.
func sanitizeJsonStringForLogging(_ jsonString: String) -> String {
    guard let data = jsonString.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return "[could not parse for sanitization]"
    }
    let sanitized = sanitizeForLogging(obj)
    guard let outData = try? JSONSerialization.data(withJSONObject: sanitized, options: [.prettyPrinted, .sortedKeys]),
          let outString = String(data: outData, encoding: .utf8) else {
        return "[could not re-serialize after sanitization]"
    }
    return outString
}

#if canImport(FileProvider)
import FileProvider
#endif
#if os(macOS)
import AppKit
#endif
import os.log
import Alamofire
import CryptoKit

// MARK: - Encrypted UserDefaults Password Cache (for FPE fallback)

/// Encrypts a password before storing in UserDefaults, using a device-local Keychain key.
/// This prevents the plaintext password from sitting on disk in UserDefaults plists.
private func setEncryptedFPEPassword(_ password: String) {
    guard let passData = password.data(using: .utf8) else { return }
    // No key means the keychain is unavailable. Writing a blob sealed under a
    // key we could not store would replace a recoverable cache with an
    // unopenable one.
    guard let key = fpeEncryptionKey() else { return }
    guard let sealed = try? AES.GCM.seal(passData, using: key),
          let combined = sealed.combined else { return }
    SharedData.defaultsGroup?.set(combined, forKey: "enter-space-user-password-enc")
    // Remove any legacy plaintext entry
    SharedData.defaultsGroup?.removeObject(forKey: "enter-space-user-password")
    SharedData.defaultsGroup?.synchronize()
}

/// Decrypts the FPE password from UserDefaults.
private func getEncryptedFPEPassword() -> String? {
    // Try encrypted entry first
    if let encData = SharedData.defaultsGroup?.data(forKey: "enter-space-user-password-enc") {
        guard let key = fpeEncryptionKey() else { return nil }
        if let box = try? AES.GCM.SealedBox(combined: encData),
           let plain = try? AES.GCM.open(box, using: key) {
            return String(data: plain, encoding: .utf8)
        }
    }
    // Migrate legacy plaintext entry if present
    if let legacy = SharedData.defaultsGroup?.string(forKey: "enter-space-user-password"),
       !legacy.isEmpty {
        setEncryptedFPEPassword(legacy)
        return legacy
    }
    return nil
}

/// Process-lifetime memo for the FPE key.
///
/// Without it, every `sharedPassword` read did a synchronous keychain round
/// trip just to fetch this key — and `sharedPassword` is read on every poll
/// cycle of every running sync, several times a second. Uncached passphrase
/// reads are a known source of beachballs in this codebase; this is one of
/// them.
private let fpeKeyMemoLock = NSLock()
nonisolated(unsafe) private var fpeKeyMemo: SymmetricKey?

/// Returns the device-local AES key for FPE password encryption, or nil when
/// the keychain refuses to answer.
///
/// Nil is NOT "there is no key". It means "we are not allowed to look right
/// now", and the distinction is load-bearing: the old code read a nil as a
/// first run and minted a REPLACEMENT key, which on the next successful write
/// would have permanently orphaned the encrypted password this key exists to
/// open. A locked Mac — the screen saver, a reboot, the first minutes after an
/// OS upgrade — is enough to reach that path, and it was reached several times
/// a second while the owner's keychain was locked.
private func fpeEncryptionKey() -> SymmetricKey? {
    fpeKeyMemoLock.lock()
    if let memo = fpeKeyMemo {
        fpeKeyMemoLock.unlock()
        return memo
    }
    fpeKeyMemoLock.unlock()

    let keychainKey = "enter-space-fpe-cache-key"
    if let existing = KeychainManager.shared.getDataDeviceLocal(forKey: keychainKey),
       existing.count == 32 {
        let key = SymmetricKey(data: existing)
        fpeKeyMemoLock.lock()
        fpeKeyMemo = key
        fpeKeyMemoLock.unlock()
        return key
    }

    // Refused, not absent. Create nothing, store nothing, memoize nothing.
    if KeychainManager.shared.lastReadWasBlocked { return nil }

    var bytes = [UInt8](repeating: 0, count: 32)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    let secret = Data(bytes)
    guard KeychainManager.shared.setDataDeviceLocal(secret, forKey: keychainKey) else {
        // The write was refused too. Returning an unstored key would encrypt
        // the password under something nothing can ever read back.
        return nil
    }
    let key = SymmetricKey(data: secret)
    fpeKeyMemoLock.lock()
    fpeKeyMemo = key
    fpeKeyMemoLock.unlock()
    return key
}

// MARK: - Scrypt key cache (app → FPE handoff)

/// The one directory both the app and the File Provider extension keep the
/// encrypted scrypt key cache in (`<dir>/scrypt_cache/*.key`).
///
/// The Go cache dir is a process-wide global, and there used to be two
/// callers disagreeing about it: the startup paths used `<group>/Library`
/// while `DirectRcloneInterface` used the group ROOT. Whichever ran last won,
/// so a key the app derived under one was a cache miss for an FPE looking in
/// the other — and on iOS a miss means the FPE cannot open the crypt remote.
/// The sealed Filen sessions the app saves for the File Provider extension,
/// kept beside the crypt keys (rclone-fork `backend/filen/session.go`).
nonisolated enum SavedFilenSessions {
    static var directory: URL {
        URL(fileURLWithPath: scryptCacheDirectoryPath).appendingPathComponent("filen_sessions")
    }

    /// Each is saved again the next time the app opens its storage.
    static func removeAll(at directory: URL = SavedFilenSessions.directory) {
        try? FileManager.default.removeItem(at: directory)
    }
}

nonisolated var scryptCacheDirectoryPath: String {
    // Same location as `appGroupLibraryUrl`, resolved here because that
    // global is main-actor isolated under tvOS's default isolation.
    #if os(tvOS)
    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    #else
    let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
        .appendingPathComponent("Library/")
    #endif
    return dir?.path ?? FileManager.default.temporaryDirectory.path
}

nonisolated private let scryptCacheSecretKeychainKey = "enter-space-scrypt-cache-key"
nonisolated private let scryptCacheSecretMemoLock = NSLock()
nonisolated(unsafe) private var scryptCacheSecretMemo: String?

/// The secret the scrypt key cache is sealed with: 32 random bytes, stored
/// device-local (never iCloud-synced), never rotated, in the app group's
/// keychain access group so the extension reads the same value the app wrote.
///
/// It used to be the RC server password, which is wrong twice over. That
/// password rolls every 24 hours AND syncs through iCloud Keychain, so a roll
/// on the Mac silently changed it on the iPhone too; the iPhone's cache files
/// stayed sealed under the old value (only the rolling device re-encrypts),
/// its FPE failed to open them, and the Go loader DELETES a file it cannot
/// open. The extension therefore almost never had a usable key.
///
/// Only the main app mints the secret (`createIfMissing`); the extension
/// only reads, so two processes can never race to store different values.
/// Returns "" when there is no secret or the keychain declines to answer —
/// the Go cache then neither loads nor writes, it just derives.
nonisolated func scryptCacheSecret(createIfMissing: Bool) -> String {
    scryptCacheSecretMemoLock.lock()
    if let memo = scryptCacheSecretMemo {
        scryptCacheSecretMemoLock.unlock()
        return memo
    }
    scryptCacheSecretMemoLock.unlock()

    func remember(_ data: Data) -> String {
        let secret = data.base64EncodedString()
        scryptCacheSecretMemoLock.lock()
        scryptCacheSecretMemo = secret
        scryptCacheSecretMemoLock.unlock()
        return secret
    }

    if let existing = KeychainManager.shared.getDataDeviceLocal(forKey: scryptCacheSecretKeychainKey),
       existing.count == 32 {
        return remember(existing)
    }
    // Refused, not absent — never mint over an item we just could not read.
    guard createIfMissing, !KeychainManager.shared.lastReadWasBlocked else { return "" }

    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
    // AfterFirstUnlock: the extension enumerates while the phone is locked.
    guard KeychainManager.shared.setDataDeviceLocal(
        Data(bytes), forKey: scryptCacheSecretKeychainKey,
        accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly) else { return "" }
    return remember(Data(bytes))
}

let documentsUrl = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
#if os(tvOS)
// tvOS: app group and Documents are not writable; use Library/Caches
let appGroupUrl: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
let appGroupLibraryUrl: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
#else
let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?.appendingPathComponent("Documents/")
let appGroupLibraryUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?.appendingPathComponent("Library/")
#endif
/// Resolves where the plaintext WORKING COPY of rclone.conf (and its `.gen`
/// generation sidecar) lives on disk — the file the native Go loader is
/// pointed at, the "disk" tier of cross-device config reconciliation, and
/// the file `DirectRcloneInterface` re-materializes before every native load.
///
/// iOS/macOS: the app-group container ROOT (`<group>/rclone.conf`) —
/// unchanged historical location, shared with the File Provider Extension.
///
/// tvOS: the app cannot create folders in the App Group container on real
/// hardware (Library/Caches included; the simulator is permissive, which hid
/// this), so the working copy lives in its own folder of the app's Caches,
/// `Caches/rclone-working/rclone.conf` (`TVStorage`), apart from the server's
/// `Caches/rclone.conf`. The legacy group-root file is still READ as a
/// migration/reconcile candidate (`legacyRootConfURL`), never written.
///
/// CRITICAL invariant: every writer of the working copy AND the path handed
/// to librclone/Go must resolve through this ONE helper. A half-move that
/// writes to Caches but loads from the root reproduces the TV bug.
enum RcloneWorkingConfig {
    /// Directory containing the working rclone.conf. tvOS: re-created on
    /// every resolve because the system may purge Library/Caches.
    nonisolated static var directoryURL: URL? {
        #if DEBUG
        if let testDirectory { return testDirectory }
        #endif
        #if os(tvOS)
        let dir = TVStorage.url(.workingCopy)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        return dir
        #else
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id)
        #endif
    }

    #if DEBUG
    /// Unit tests only: a temp directory to keep the working copy, its
    /// generation/tombstone sidecars and backups in, instead of the App Group.
    nonisolated(unsafe) static var testDirectory: URL?
    #endif

    /// The plaintext working copy of rclone.conf.
    static var confURL: URL? { directoryURL?.appendingPathComponent("rclone.conf") }
    /// The working copy's generation sidecar (`rclone.conf.gen`).
    static var genURL: URL? { confURL?.appendingPathExtension("gen") }
    /// LWW presence records (see `ConfigReconcile.Presence`) for the disk tier.
    static var tombstonesURL: URL? { confURL?.appendingPathExtension("tombstones") }

    /// Rotated local backups of the working copy, written just before any
    /// reconcile/materialize REPLACES its content. Cheap insurance against a
    /// bad tier winning a reconcile (the 2026-07-09 zombie-Keychain clobber
    /// stripped per-remote client credentials from every synced tier — a
    /// dated local backup would have made that a 30-second restore).
    static var backupsDirectoryURL: URL? {
        directoryURL?.appendingPathComponent("backups", isDirectory: true)
    }

    /// Keep the newest N backups; the conf is ~25KB so this is trivial.
    private static let maxBackups = 10

    /// Snapshot `oldContent` before it is replaced by different content.
    /// No-ops when the old content is empty/unchanged. Never throws — a
    /// failed backup must not block the conf write itself.
    static func backupBeforeReplace(oldContent: String, newContent: String) {
        guard !oldContent.isEmpty, oldContent != newContent,
              let dir = backupsDirectoryURL else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let dest = dir.appendingPathComponent("rclone.conf.\(stamp)")
        guard (try? oldContent.write(to: dest, atomically: true, encoding: .utf8)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        // Prune to the newest `maxBackups` (names sort chronologically).
        if let entries = try? fm.contentsOfDirectory(atPath: dir.path) {
            let sorted = entries.filter { $0.hasPrefix("rclone.conf.") }.sorted()
            if sorted.count > maxBackups {
                for stale in sorted.prefix(sorted.count - maxBackups) {
                    try? fm.removeItem(at: dir.appendingPathComponent(stale))
                }
            }
        }
    }

    #if os(tvOS)
    /// Pre-relocation working copy (`<group>/rclone.conf`) — read-only on
    /// real tvOS hardware. Consulted as a reconcile candidate only while the
    /// relocated file doesn't exist yet (one-time migration for installs
    /// that managed to seed it, e.g. via the permissive simulator); never
    /// written again on tvOS.
    static var legacyRootConfURL: URL? {
        #if DEBUG
        if let testDirectory { return testDirectory.appendingPathComponent("legacy-rclone.conf") }
        #endif
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("rclone.conf")
    }
    /// Generation sidecar of the legacy root copy.
    static var legacyRootGenURL: URL? { legacyRootConfURL?.appendingPathExtension("gen") }
    #endif
}

// `FileManager.url(forUbiquityContainerIdentifier:)` triggers an iCloud
// account evaluation the first time it runs, which — on an account-less
// simulator — raises the system-modal "Sign in to Apple Account" alert that
// blocks the whole UI (the exact thing -uiTestNoICloud exists to suppress for
// live verification). This global was eagerly evaluated at launch and is the
// last ungated iCloud touch. Make it a flag-guarded computed value: nil under
// -uiTestNoICloud, identical behaviour otherwise. (It is currently unused, but
// kept gated so re-introducing a reference can never resurrect the modal.)
var icloudDocumentsUrl: URL? {
    if ProcessInfo.processInfo.arguments.contains("-uiTestNoICloud") { return nil }
    return FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents/")
}

let defaultUser: String = "enter-space"

// Async-compatible semaphore to avoid priority inversion warnings
actor AsyncSemaphore {
    private var count: Int
    private let maxCount: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        self.count = value
        self.maxCount = value
    }

    func wait() async {
        if count > 0 {
            count -= 1
        } else {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    func signal() {
        if let waiter = waiters.first {
            waiters.removeFirst()
            waiter.resume()
        } else if count < maxCount {
            count += 1
        }
    }
}

class Rclone: @unchecked Sendable {
    let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "extension")

    private static var instance: Rclone?
    private static var hasLoggedRcloneVersion = false
    /// Set once the [ConfSync] adoption log has included the resolved
    /// working-config directory for this launch (see logConfigAdoption).
    private static var hasLoggedWorkingConfDir = false

    // MARK: - Session & Request Logging

    /// Prints a visible separator at app launch so different runs are easy to distinguish in logs.
    static func logSessionStart() {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let ts = ISO8601DateFormatter().string(from: Date())
        print("╔══════════════════════════════════════════════════════════╗")
        print("║  Enter Space v\(version) (\(build))  —  \(ts)")
        print("╚══════════════════════════════════════════════════════════╝")
    }

    /// Logs an RC request endpoint and (redacted) JSON body.
    static func logRequest(endpoint: String, jsonData: Data?) {
        if let data = jsonData,
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let sanitized = sanitizeForLogging(obj)
            let pretty = (try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            print("📡 RC \(endpoint)  body: \(pretty)")
        } else {
            print("📡 RC \(endpoint)")
        }
    }

    // Request semaphore to limit parallel requests (max 4 concurrent)
    private let requestSemaphore = AsyncSemaphore(value: 4)
    // SEPARATE low-priority lane for non-interactive "background" RC calls
    // (storage capacity `about`, widget snapshots). These can be SLOW —
    // `about` on quota-less bucket backends (S3/B2) makes rclone walk the whole
    // bucket, hanging for minutes — so routing them through their own 2-slot
    // lane keeps them from starving the 4 interactive slots that file LISTING
    // uses. Without this, a few bucket `about` scans fill all 4 slots and every
    // folder open waits behind them (the "45s to list 5 folders" report).
    private let backgroundRequestSemaphore = AsyncSemaphore(value: 2)

    // Memory monitoring
    private var memoryMonitorTimer: Timer?
    private let memoryThresholdMB: Double = 5000 // Restart server if memory exceeds 5000MB
    private var lastMemoryCheck: Date = Date()
    /// Serializes memory-pressure restarts. Before this guard existed the
    /// 30-second monitor dispatched a NEW concurrent `start()` every tick
    /// while memory stayed above the threshold — and `start()` itself
    /// re-arms the monitor — so a single sustained spike snowballed into
    /// dozens of blocked utility-QoS threads all sleeping inside
    /// `start()`'s retry loop until the process aborted (the build-852
    /// macOS crash log shows ~30 such threads).
    private let memoryRestartLock = NSLock()
    private var memoryRestartInFlight = false
    private var lastMemoryRestart: Date = .distantPast
    /// Minimum spacing between memory-pressure restarts. Restarting the
    /// in-process server cannot reclaim memory faster than this anyway.
    static let memoryRestartMinInterval: TimeInterval = 5 * 60

    /// Pure decision core for the memory monitor (unit tested):
    /// restart only when usage exceeds the threshold, no restart is
    /// already in flight, and the last restart is at least
    /// `minInterval` old.
    static func shouldRestartForMemory(
        usageMB: Double,
        thresholdMB: Double,
        restartInFlight: Bool,
        lastRestart: Date,
        now: Date = Date(),
        minInterval: TimeInterval = Rclone.memoryRestartMinInterval
    ) -> Bool {
        guard usageMB > thresholdMB else { return false }
        guard !restartInFlight else { return false }
        return now.timeIntervalSince(lastRestart) >= minInterval
    }

    #if DEBUG
    /// Unit tests only: where the RC server's copy of the config lives
    /// (normally `<group>/Documents/rclone.conf`).
    nonisolated(unsafe) static var testConfigPath: URL?

    /// Unit tests only: drop the shared instance so the next `getInstance()`
    /// starts from fresh in-memory state (the ConfSync gates live on it).
    static func resetSharedInstanceForTesting() {
        instance = nil
        sharedPasswordCacheLock.lock()
        lastKnownSharedPassword = nil
        sharedPasswordCachedAt = nil
        sharedPasswordCacheLock.unlock()
        // The device-local key memos too: a key minted in a test keychain must
        // never seal anything once the real keychain is back (and vice versa).
        fpeKeyMemoLock.lock()
        fpeKeyMemo = nil
        fpeKeyMemoLock.unlock()
        scryptCacheSecretMemoLock.lock()
        scryptCacheSecretMemo = nil
        scryptCacheSecretMemoLock.unlock()
    }
    #endif

    public static func getInstance() -> Rclone {
        if instance == nil {
            instance = Rclone()
        }
        return instance!
    }
    
    #if ES_FSKIT_TEST
    static let isQAVariant = true
    #else
    static let isQAVariant = false
    #endif

    #if ES_FSKIT_TEST
    // The isolated QA variant gets its OWN default ports. On the shared ones
    // it collided with the production app running beside it: production holds
    // 127.0.0.1:9985, so the variant's HTTPS RC never came up there, its
    // requests went to PRODUCTION's RC server (401 — different password), and
    // the variant's File Provider fought the production extension for 9984.
    // The fpe suite failed "rclone up" and never saw its remote enumerate.
    public var httpPort: UInt16 = 19983
    public var fileproviderPort: UInt16 = 19984
    public var httpsPort: UInt16 = 19985
    #else
    public var httpPort: UInt16 = 9983
    public var fileproviderPort: UInt16 = 9984
    public var httpsPort: UInt16 = 9985
    #endif

    /// Minimum `--checkers` this app will ever let rclone run with.
    ///
    /// rclone's directory walker feeds jobs through `make(chan listJob, Checkers)`
    /// drained by `Checkers` workers, and every directory with children spawns a
    /// goroutine that blocks writing into it. At Checkers=1 that is a capacity-1
    /// channel with a single consumer, so on a large tree the blocked senders
    /// accumulate without bound — each pinning a directory listing. Measured on
    /// 6.1.3: 31,454 goroutines parked on fs/walk/walk.go:434 and a 54 GB Go heap.
    /// Enforced in two places: the env var (authoritative) and options/set.
    nonisolated static let checkersFloor = 4
    /// The metered minimum; below it a transfer is waiting on a round trip
    /// for nothing. Only the extension's LoadConfig env ever set 1.
    nonisolated static let transfersFloor = 2
    /// Equal to `ScheduledSyncManager.listCutoff`, which explains the number.
    nonisolated static let listCutoffFloor = 100_000
    // Note: user/pass authentication is handled via htpasswd file, not instance variables
    // The sharedPassword property always reads from persistent storage
    private var cert: String = ""
    private var key: String = ""
    private let rcHost = "0.0.0.0" //"127.0.0.1"
    public let rcHostLocal: String = "127.0.0.1"
    public let useFP: Bool = Bundle.main.bundlePath.hasSuffix(".appex")

    // Crash detection constants
    private let crashCountKey = "consecutiveCrashCount"
    private let lastCrashTimeKey = "lastCrashTime"
    private let crashTimeout: TimeInterval = 30 // 30 seconds - reset crash count if more than 5 minutes since last crash

    // Health check tracking - store the Task so we can cancel/replace it rather than relying
    // on a boolean flag that stays stuck if the task is killed by the system
    private var healthCheckTask: Task<Void, Never>?

    // Restart cooldown: track when we last restarted to prevent cascading restarts.
    // When rclone is under heavy sync load, connectivity checks can time out even though
    // the server is healthy — without a cooldown each false-negative triggers a restart
    // that kills a working server and compounds the memory/port-thrash problem.
    private var lastRestartTime: Date = .distantPast
    private let restartCooldown: TimeInterval = 120 // Don't restart more often than every 2 minutes
    private var healthCheckCount: Int = 0
    #if os(macOS)
    /// Retained observer token for the macOS system-wake notification
    private var systemWakeObserver: NSObjectProtocol?
    #endif

    // Store htpasswd in app group Documents folder for both iOS and macOS
    private let htpasswd: String = appGroupUrl?.appendingPathComponent(".htpasswd").path().removingPercentEncoding ?? ""

    #if DEBUG
    /// Unit tests only: where the htpasswd file lives instead of the App Group
    /// (the production server's own file).
    nonisolated(unsafe) static var testHtpasswdURL: URL?
    #endif

    public func htpasswdPath() -> URL {
        #if DEBUG
        if let testHtpasswdURL = Self.testHtpasswdURL { return testHtpasswdURL }
        #endif
        if let appGroup = appGroupUrl?.appendingPathComponent(".htpasswd") {
            return appGroup
        }
        // Fallback to temp directory if app group not available
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(".htpasswd")
    }
    
    #if DEBUG
    /// Sync-engine QA ONLY (`Scripts/sync-engine-qa.sh`). Routes every RC call this
    /// process makes to an EXTERNAL loopback `rclone rcd` that serves a throwaway
    /// temp config, so the real sync code runs against disposable `rclone serve`
    /// backends. Only DEBUG test code can set it, only a loopback URL is honoured,
    /// and while it is set no keychain read happens (`sharedPassword` is empty,
    /// the QA daemon runs `--rc-no-auth`). The symbol does not exist in Release.
    ///
    /// Lock-guarded: tests set it on the main actor while an RC request left over
    /// from an earlier test is still reading it on a background task, and an
    /// unsynchronised `URL?` read torn by that write crashed the test host
    /// (SIGSEGV in `URL.host`).
    nonisolated static var qaRcUrlOverride: URL? {
        get { qaOverrideLock.lock(); defer { qaOverrideLock.unlock() }; return qaOverrideStorage }
        set { qaOverrideLock.lock(); defer { qaOverrideLock.unlock() }; qaOverrideStorage = newValue }
    }
    nonisolated(unsafe) private static var qaOverrideStorage: URL?
    nonisolated private static let qaOverrideLock = NSLock()
    nonisolated static var qaOverrideURL: URL? {
        guard let url = qaRcUrlOverride, url.host == "127.0.0.1" else { return nil }
        return url
    }
    #endif

    public var appRcUrl: URL {
        get {
            #if DEBUG
            if let qa = Self.qaOverrideURL { return qa }
            #endif
            // Prefer HTTPS for everything URLSession / WKWebView based.
            // Self-signed cert is pinned by the trust delegate.
            var certPath = cert, keyPath = key, tlsPort = httpsPort
            // The extension never runs `attemptRcloneStartup`, so its own
            // `cert`/`key` stay empty. When the app has published the port it
            // bound (macOS), adopt that and its cert from the App Group. Read on
            // every call, never cached: the app clears it on stop/quit and the
            // port moves when the defaults are taken. Nothing published (iOS,
            // whose extension uses the direct xcframework calls) = unchanged.
            if useFP, certPath.isEmpty || keyPath.isEmpty, let published = SharedData.rcHttpsPort {
                certPath = SharedData.sslCertificatePath ?? ""
                keyPath = SharedData.sslKeyPath ?? ""
                tlsPort = Self.rcTLSPort(published: published, fallback: httpsPort)
            }
            return Self.rcBaseURL(host: rcHostLocal, httpPort: httpPort, httpsPort: tlsPort,
                                  cert: certPath, key: keyPath)
        }
    }

    /// The port the app published, else the compiled default (last resort).
    nonisolated static func rcTLSPort(published: UInt16?, fallback: UInt16) -> UInt16 {
        published ?? fallback
    }

    /// HTTPS when a cert and key are both present, otherwise the degraded HTTP URL.
    nonisolated static func rcBaseURL(host: String, httpPort: UInt16, httpsPort: UInt16,
                                      cert: String, key: String) -> URL {
        if !cert.isEmpty && !key.isEmpty {
            return URL(string: "https://\(host):\(httpsPort)/")!
        }
        print("⚠️ appRcUrl falling back to HTTP — no RC certificate available")
        return URL(string: "http://\(host):\(httpPort)/")!
    }

    /// Plaintext HTTP base URL for the loopback RC. Use this **only** for
    /// clients that don't have a way to opt into a self-signed-cert trust
    /// delegate — the canonical case is `AVURLAsset` / `AVPlayer`, which
    /// streams bytes via Apple's internal loader and has no public hook
    /// for server trust evaluation. Loopback-only, so the bytes never
    /// leave the device. When AVPlayer is migrated to an
    /// `AVAssetResourceLoaderDelegate` that proxies through our trusting
    /// `URLSession`, this URL can be retired and the HTTP listener dropped.
    public var loopbackHttpRcUrl: URL {
        URL(string: "http://\(rcHostLocal):\(httpPort)/")!
    }

    // Password property that ALWAYS reads from persistent storage
    // iCloud Keychain is the source of truth (syncs securely across devices)
    // UserDefaults is only a local cache for FPE access
    /// The last shared password successfully read from storage, kept for the
    /// life of the process.
    ///
    /// A locked keychain must not look like a missing password. Without this,
    /// a mid-run lock made `sharedPassword` return "" and the caller minted a
    /// NEW password — rotating the credential the RC server and every in-flight
    /// request were already using.
    private static let sharedPasswordCacheLock = NSLock()
    private static var lastKnownSharedPassword: String?

    /// How long a successfully-read password may be served without going back
    /// to the keychain.
    ///
    /// `sharedPassword` is read on every RC call and every poll cycle of every
    /// running sync — several times a second during a backup — and each read
    /// was two synchronous XPC round trips (the password itself, then the FPE
    /// cache key). Thirty seconds is short enough that a rotation, which
    /// refreshes this memo directly, is never served stale, and long enough
    /// that a busy sync stops paying for the keychain at all.
    private static let sharedPasswordCacheTTL: TimeInterval = 30
    private static var sharedPasswordCachedAt: Date?

    private static func rememberSharedPassword(_ password: String) {
        guard !password.isEmpty else { return }
        sharedPasswordCacheLock.lock()
        lastKnownSharedPassword = password
        sharedPasswordCachedAt = Date()
        sharedPasswordCacheLock.unlock()
    }

    /// The cached password if it was read recently enough to serve directly.
    private static var freshCachedSharedPassword: String? {
        sharedPasswordCacheLock.lock()
        defer { sharedPasswordCacheLock.unlock() }
        guard let password = lastKnownSharedPassword,
              let at = sharedPasswordCachedAt,
              Date().timeIntervalSince(at) < sharedPasswordCacheTTL else { return nil }
        return password
    }

    private static var cachedSharedPassword: String? {
        sharedPasswordCacheLock.lock()
        defer { sharedPasswordCacheLock.unlock() }
        return lastKnownSharedPassword
    }

    /// True when the keychain refused the last read rather than answering it.
    /// Callers that would otherwise CREATE something must check this first.
    public var keychainIsUnavailable: Bool {
        KeychainManager.shared.lastReadWasBlocked
    }

    public var sharedPassword: String {
        // Screenshot automation: never read iCloud KVS (its keychain-miss
        // migration path prompts for an Apple Account on a signed-out device).
        if EnterSpaceScreenshotMode.isActive { return "screenshot" }
        #if DEBUG
        if Self.qaOverrideURL != nil { return "" }
        #endif
        // Serve a recently-read password without another synchronous keychain
        // round trip. See `sharedPasswordCacheTTL`.
        if let fresh = Self.freshCachedSharedPassword { return fresh }
        // Check iCloud Keychain first (secure, syncs across devices)
        if let keychainPass = KeychainManager.shared.getString(forKey: KeychainManager.sharedPasswordKey),
           !keychainPass.isEmpty {
            // Sync encrypted cache for FPE access (FPE can't reliably access Keychain)
            let localPass = getEncryptedFPEPassword()
            if localPass != keychainPass {
                setEncryptedFPEPassword(keychainPass)
            }
            Self.rememberSharedPassword(keychainPass)
            return keychainPass
        }

        // Migration: Check old iCloud KVS location and migrate to Keychain
        let keyValueStore = NSUbiquitousKeyValueStore.gatedDefault
        keyValueStore.synchronize()
        if let legacyPass = keyValueStore.string(forKey: "enter-space-user-password"),
           !legacyPass.isEmpty {
            print("🔄 Migrating password from iCloud KVS to Keychain...")
            KeychainManager.shared.setString(legacyPass, forKey: KeychainManager.sharedPasswordKey)
            // Remove from insecure storage after migration
            keyValueStore.removeObject(forKey: "enter-space-user-password")
            keyValueStore.synchronize()
            // Also update encrypted FPE cache
            setEncryptedFPEPassword(legacyPass)
            return legacyPass
        }

        // A REFUSED keychain read outranks the FPE cache.
        //
        // The two are different kinds of answer. The keychain saying "no" is
        // the keychain being locked; the FPE cache saying something is a copy
        // written the last time a read succeeded, which may predate a
        // rotation. Preferring the cache in that moment hands out a password
        // the running RC server no longer accepts, and every RC call made
        // with it comes back `401 Unauthorized` — including, in the log this
        // was found in, whole file-change batches failing against the app's
        // own loopback server while the keychain refused reads with -25308.
        //
        // The password already loaded this session is the one the RC server
        // has been accepting all along, so it is the better answer. This only
        // reorders the two fallbacks; nothing new is read, and a keychain
        // that is merely EMPTY still falls through to the cache below.
        if KeychainManager.shared.lastReadWasBlocked, let cached = Self.cachedSharedPassword {
            fputs("⚠️ [Rclone] sharedPassword: the keychain refused the read; using the password already loaded this session rather than the FPE cache, which may predate a rotation.\n", stderr)
            return cached
        }

        // Fall back to encrypted UserDefaults cache only if Keychain has nothing
        if let localPass = getEncryptedFPEPassword(),
           !localPass.isEmpty {
            // Sync to Keychain so it becomes the source of truth
            KeychainManager.shared.setString(localPass, forKey: KeychainManager.sharedPasswordKey)
            return localPass
        }

        // NOTHING FOUND — but "not found" and "not allowed to look" are
        // different answers, and only one of them means there is no password.
        if let cached = Self.cachedSharedPassword {
            fputs("⚠️ [Rclone] sharedPassword: storage unavailable; using the password already loaded this session.\n", stderr)
            return cached
        }
        if KeychainManager.shared.lastReadWasBlocked {
            fputs("⚠️ [Rclone] sharedPassword: the keychain refused the read (locked or awaiting permission). Returning empty WITHOUT treating it as absent — nothing may rotate the password on this answer.\n", stderr)
            return ""
        }
        print("❌ sharedPassword: no password found in storage!")
        return ""
    }

    /// Get or generate the shared password for RC server authentication
    /// Automatically generates a new password if one doesn't exist or has expired
    /// Always ensures the htpasswd file is up to date before returning
    public func getOrGenerateSharedPassword() -> String {
        // Check for existing password in Keychain (uses sharedPassword which handles migration)
        let existingPassword = sharedPassword

        if !existingPassword.isEmpty {
            // Check if password has expired (older than 24 hours)
            // Try Keychain first, then fallback to legacy storage
            var lastRolled: TimeInterval = 0
            let timestampStr = KeychainManager.shared.getString(forKey: KeychainManager.passwordLastRolledKey)
            // "Could not read the timestamp" is not "the password expired".
            //
            // A locked keychain (screen locked: -25308) refused this read, the
            // timestamp fell through to 0, and every 5-minute memory restart
            // rolled the password — into a keychain that refused to store it,
            // so only htpasswd and this session's memo held the new value.
            // After unlock the keychain answered with the OLD password, which
            // htpasswd no longer accepted, and every loopback request (media
            // loads above all) failed `Unauthorized request from enter-space`.
            let timestampReadRefused = timestampStr == nil && keychainIsUnavailable
            if let timestampStr, let timestamp = Double(timestampStr) {
                lastRolled = timestamp
            } else if timestampReadRefused {
                fputs("⚠️ [Rclone] Password age unreadable (keychain refused the read); keeping the current password rather than treating it as expired.\n", stderr)
                ensureHtpasswdFile(password: existingPassword)
                return existingPassword
            } else {
                // Fallback: check legacy iCloud KVS for migration
                let keyValueStore = NSUbiquitousKeyValueStore.gatedDefault
                keyValueStore.synchronize()
                lastRolled = keyValueStore.double(forKey: "enter-space-password-last-rolled")
                // rollPassword also records the time in the app-group
                // defaults; use it when neither keychain nor KVS has one.
                if lastRolled <= 0 {
                    lastRolled = SharedData.defaultsGroup?.double(forKey: "enter-space-password-last-rolled") ?? 0
                }
                if lastRolled > 0 {
                    // Migrate timestamp to Keychain
                    KeychainManager.shared.setString(String(lastRolled), forKey: KeychainManager.passwordLastRolledKey)
                    keyValueStore.removeObject(forKey: "enter-space-password-last-rolled")
                    keyValueStore.synchronize()
                }
            }

            let now = Date().timeIntervalSince1970
            let dayInSeconds: TimeInterval = 24 * 60 * 60

            if lastRolled > 0 && (now - lastRolled) < dayInSeconds {
                // Password is still valid
                print("✅ Using existing password (rolled \(Int((now - lastRolled) / 3600)) hours ago)")

                // Always ensure htpasswd file is up to date (may have been deleted or corrupted)
                ensureHtpasswdFile(password: existingPassword)

                return existingPassword
            } else {
                // Password has expired, generate new one
                print("🔄 Password expired, generating new one")
                return rollPassword()
            }
        }

        // NO PASSWORD — OR NO ANSWER?
        //
        // Rotating here is the destructive step, and it must never happen on
        // the strength of a read the keychain REFUSED. A locked keychain used
        // to land exactly here: `sharedPassword` returned "", this concluded
        // there was no password, minted a new one, rewrote htpasswd and
        // restarted the RC server — while the server and every in-flight
        // request were still using the old one. The result was 67 store
        // failures with -25308 and an `Unauthorized request from enter-space`
        // storm that stopped a repair mid-step.
        //
        // If the keychain is merely unavailable, the honest move is to do
        // nothing and let the caller fail cleanly and retry later. An absent
        // password is a real state; an unanswered question is not.
        if keychainIsUnavailable {
            fputs("⚠️ [Rclone] Not generating a shared password: the keychain refused the read (locked, or waiting on a permission prompt). The existing password is left alone.\n", stderr)
            return Self.cachedSharedPassword ?? ""
        }

        print("🆕 No password found, generating new one")
        return rollPassword()
    }

    /// Ensures the htpasswd file exists and contains the correct password
    private func ensureHtpasswdFile(password: String) {
        let htpasswdFilePath = htpasswdPath().path

        // Check if htpasswd file exists
        if !FileManager.default.fileExists(atPath: htpasswdFilePath) {
            print("📝 htpasswd file missing, creating it...")
            do {
                try updateHtpasswdFile(defaultUser, password, htpasswdFilePath)
                print("✅ Created htpasswd file")
            } catch {
                print("❌ Failed to create htpasswd file: \(error)")
            }
            return
        }

        // File exists - verify it contains the correct user WITH THIS PASSWORD
        do {
            let contents = try String(contentsOfFile: htpasswdFilePath, encoding: .utf8)
            if !contents.contains("\(defaultUser):") {
                print("📝 htpasswd file doesn't contain user '\(defaultUser)', updating...")
                try updateHtpasswdFile(defaultUser, password, htpasswdFilePath)
                print("✅ Updated htpasswd file with user")
            } else if !htpasswdAccepts(contents, password: password) {
                // The user is there but under a different password — the
                // state a roll that the keychain refused to persist leaves
                // behind. The server would reject every request the app makes.
                print("📝 htpasswd holds a different password than the stored one, rewriting…")
                try updateHtpasswdFile(defaultUser, password, htpasswdFilePath)
                print("✅ Rewrote htpasswd to match the stored password")
            } else if !contents.contains("$04$") {
                // Migrate legacy cost-10 entries: the old hash burned ~1024
                // blowfish rounds on EVERY loopback request, dominating CPU
                // during photo backups (see updateHtpasswdFile for rationale).
                print("📝 htpasswd uses a legacy bcrypt cost, rehashing at cost 4…")
                try updateHtpasswdFile(defaultUser, password, htpasswdFilePath)
                print("✅ Rehashed htpasswd at minimum cost")
            } else {
                print("✅ htpasswd file exists and contains user '\(defaultUser)'")
            }
        } catch {
            print("⚠️ Could not read htpasswd file, recreating: \(error)")
            do {
                try updateHtpasswdFile(defaultUser, password, htpasswdFilePath)
                print("✅ Recreated htpasswd file")
            } catch {
                print("❌ Failed to recreate htpasswd file: \(error)")
            }
        }
    }

    #if !os(tvOS)
    /// Give the server its web accounts, or take them away while any remote is
    /// locked. A web account can do everything the app can, and the server has
    /// no way to keep one account out of one remote. It rereads the file when
    /// it changes, so this takes effect at once and interrupts no transfer.
    public func applyWebAccessPolicy() {
        let path = htpasswdPath().path
        if ESLockdown.anyLocked || FreeAccess.isFree {
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            let own = RemoteLockdownState.htpasswd(contents, keepingOnly: defaultUser)
            guard own != contents else { return }
            do {
                try own.write(toFile: path, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            } catch {
                // An account that cannot be removed must not keep working: the
                // app writes its own entry again before it next needs it.
                try? FileManager.default.removeItem(atPath: path)
            }
        } else if let user = KeychainManager.shared.getString(forKey: KeychainManager.webUsernameKey),
                  let password = KeychainManager.shared.getString(forKey: KeychainManager.webPasswordKey),
                  !user.isEmpty, !password.isEmpty, user != defaultUser,
                  !((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
                      .split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix(user + ":") }) {
            try? updateHtpasswdFile(user, password, path)
        }
    }
    #endif

    /// Whether an htpasswd file's entry for `defaultUser` accepts `password`.
    private func htpasswdAccepts(_ contents: String, password: String) -> Bool {
        let prefix = "\(defaultUser):"
        guard let line = contents.components(separatedBy: .newlines).first(where: { $0.hasPrefix(prefix) }) else {
            return false
        }
        let hash = String(line.dropFirst(prefix.count))
        return (try? Bcrypt.verify(password: password, hash: hash)) ?? false
    }

    /// Roll the password to a new random value
    /// Returns the new password
    @discardableResult
    private func rollPassword() -> String {
        // Capture old password BEFORE rolling for re-encryption
        let oldPassword = sharedPassword

        let newPassword = String.generateRandomPassword(length: 16, includeSymbols: false)
        let now = Date().timeIntervalSince1970

        print("🔐 Rolling password")

        // Store in iCloud Keychain (secure, syncs across devices) — FIRST, and
        // only continue if it stuck. A roll the keychain refused (locked:
        // -25308) used to carry on anyway: htpasswd got the new password, the
        // keychain kept the old one, and after unlock every client read the
        // old one and was rejected. A rotation that cannot be persisted must
        // not be applied at all.
        guard KeychainManager.shared.setString(newPassword, forKey: KeychainManager.sharedPasswordKey) else {
            fputs("⚠️ [Rclone] Password roll aborted: the keychain refused to store the new password. Keeping the current one.\n", stderr)
            if !oldPassword.isEmpty {
                ensureHtpasswdFile(password: oldPassword)
            }
            return oldPassword
        }

        // Save old password to history now that the new one is stored
        KeychainManager.shared.pushPasswordHistory(oldPassword)
        KeychainManager.shared.setString(String(now), forKey: KeychainManager.passwordLastRolledKey)
        // Refresh the read memo immediately; a rotation must never be served
        // the value it just replaced.
        Self.rememberSharedPassword(newPassword)

        // Also store encrypted cache for FPE access (FPE can't reliably access Keychain)
        setEncryptedFPEPassword(newPassword)
        SharedData.defaultsGroup?.set(now, forKey: "enter-space-password-last-rolled")
        SharedData.defaultsGroup?.synchronize()

        // Verify Keychain storage worked
        let verifyKeychain = KeychainManager.shared.getString(forKey: KeychainManager.sharedPasswordKey) != nil
        print("🔐 Verified Keychain storage: \(verifyKeychain ? "✅" : "❌")")

        print("✅ Password rolled successfully, expires in 24 hours")

        // Update htpasswd file
        let htpasswdFilePath = htpasswdPath().path
        print("🔐 Updating htpasswd at: \(htpasswdFilePath)")
        do {
            try updateHtpasswdFile(defaultUser, newPassword, htpasswdFilePath)
            print("✅ Updated htpasswd file with new password")

            // Verify htpasswd file was created
            if FileManager.default.fileExists(atPath: htpasswdFilePath) {
                if let contents = try? String(contentsOfFile: htpasswdFilePath, encoding: .utf8) {
                    print("🔐 htpasswd contents: \(contents.prefix(50))...")
                }
            } else {
                print("❌ htpasswd file doesn't exist after creation!")
            }
        } catch {
            print("❌ Failed to update htpasswd file: \(error)")
        }

        // Re-encrypt cached data with new password (only if old password existed)
        if !oldPassword.isEmpty {
            reencryptAllCaches(oldPassword: oldPassword, newPassword: newPassword)
        } else {
            // First password creation — still notify observers so auth caches refresh
            NotificationCenter.default.post(
                name: Notification.Name("EnterSpacePasswordRolled"),
                object: nil,
                userInfo: ["oldPassword": "", "newPassword": newPassword]
            )
        }

        return newPassword
    }

    /// Re-encrypt cached data (MediaStream etc.) when the password rotates.
    ///
    /// The scrypt key cache is deliberately NOT touched: it is sealed with
    /// `scryptCacheSecret`, which never rotates. Re-encrypting it here used to
    /// reset the Go cache's secret to the RC password and delete every file
    /// it could not open with the old one.
    private func reencryptAllCaches(oldPassword: String, newPassword: String) {
        print("🔄 Re-encrypting all caches with new password...")

        // Re-encrypt MediaStream cache (Swift) - handled by EncryptedCacheManager
        // Note: EncryptedCacheManager.swift must be added to the Xcode project and
        // EnterSpaceEncryptionProvider.configureMediaStream() called at app startup
        // The re-encryption is handled by the encryption provider when configured
        NotificationCenter.default.post(
            name: Notification.Name("EnterSpacePasswordRolled"),
            object: nil,
            userInfo: ["oldPassword": oldPassword, "newPassword": newPassword]
        )

        print("✅ Cache re-encryption initiated")
    }

    public func getRcUrl() async -> URL {
        // Always use localhost - no remote Mac support
        return appRcUrl
    }

    private func testRcloneServerConnectivity(url: URL) async -> Bool {
        // Test basic rclone server connectivity with a simple version check
        return await withCheckedContinuation { continuation in
            let testUrl = url.appendingPathComponent("core/version")
            var request = URLRequest(url: testUrl)
            request.httpMethod = "POST"
            request.timeoutInterval = 5.0 // Short timeout for connectivity test

            // Always add authentication using the current shared password
            let password = self.sharedPassword
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                if let loginData = loginString.data(using: .utf8) {
                    let base64LoginString = loginData.base64EncodedString()
                    request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                }
            }

            let task = CertificateTrustHelper.sharedTrustingSession.dataTask(with: request) { (data, response, error) in
                if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                    continuation.resume(returning: true)
                } else {
                    continuation.resume(returning: false)
                }
            }
            task.resume()
        }
    }

    /// Ensures the rclone server is running and listening before performing operations
    /// Returns true if server is ready, false otherwise
    /// NOTE: Should not be called from File Provider Extension - FPE uses native Go methods directly
    // Single-flight guard for ensureServerRunning(). Concurrent callers (e.g.
    // the per-location storage-space feature fans out one fetchInfo Task per
    // remote, each calling ensureServerRunning) must NOT each run start(): that
    // does stop()+setup(), and setup() blocks the calling Swift cooperative-pool
    // thread on a DispatchSemaphore in BookmarkManager.resolveURL(timeout:). N
    // remotes → N redundant restarts tearing down each other's server + N
    // blocked cooperative threads → concurrency-pool starvation → the app hangs
    // and the OS aborts it (the build-938 SIGABRT corpses with three threads
    // frozen in Rclone.start()/setup()). Coalescing collapses that to one start
    // that everyone awaits.
    // The in-flight check/start, if any. OSAllocatedUnfairLock gives an
    // async-safe scoped critical section (no lock is ever held across an await).
    private let inFlightEnsure = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)

    public func ensureServerRunning() async -> Bool {
        // Screenshot automation: every query the captured views make is served
        // from the in-process demo interception (see request<T>), so there's no
        // real RC server to start. Report "running" so capacity/about callers
        // (RemoteSpaceStore) proceed to the demo response instead of caching an
        // errored/blank result that leaves the Storage usage bars empty.
        if EnterSpaceScreenshotMode.isActive { return true }
        #if DEBUG
        // Sync-engine QA: the external loopback daemon is the server.
        if Self.qaOverrideURL != nil { return true }
        #endif
        // FPE should not use RC server - it uses native Go methods
        if useFP {
            print("⚠️ ensureServerRunning called from FPE - this should not happen")
            return false
        }

        // Get-or-create the single-flight task atomically: join an in-flight
        // check/start if one exists, otherwise become its owner. Only the owner
        // clears the slot afterward, so callers arriving after completion start
        // a fresh check (the server can die later and need restarting again).
        let (task, isOwner): (Task<Bool, Never>, Bool) = inFlightEnsure.withLock { slot in
            if let existing = slot { return (existing, false) }
            let created = Task { await self.runEnsureServerRunning() }
            slot = created
            return (created, true)
        }

        let result = await task.value
        if isOwner {
            inFlightEnsure.withLock { $0 = nil }
        }
        return result
    }

    private func runEnsureServerRunning() async -> Bool {
        // Get the appropriate URL for the current context
        let rcUrl = await getRcUrl()

        // Test if server is responding with actual rclone API call (more reliable than isReachable)
        let serverResponding = await testRcloneServerConnectivity(url: rcUrl)

        if serverResponding {
            print("✅ Rclone server is running and responding at \(rcUrl)")
            return true
        }

        print("⚠️ Rclone server not responding at \(rcUrl)")
        // An XCTest host must never bring up the production RC server: every
        // StartRC stops whichever server came before it, so a launch-time
        // ensureServerRunning (RemoteSpaceStore.fetchInfo) racing the hermetic
        // test harness's own in-process server killed the harness mid-suite
        // (connection refused on its ephemeral port). Tests that need a server
        // start one themselves (HermeticRclone) and point qaRcUrlOverride at it.
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            print("🧪 XCTest host — not starting the production rclone server")
            return false
        }
        print("🔄 Attempting to start rclone server...")
        start()

        // Wait a moment for server to start
        try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second

        // Test again with actual rclone API call
        let serverNowResponding = await testRcloneServerConnectivity(url: rcUrl)
        if serverNowResponding {
            print("✅ Rclone server started successfully")
            return true
        } else {
            print("❌ Failed to start rclone server")
            return false
        }
    }

    public var authState: String {
        get {
            return RcloneGetAuthState()
        }
    }

    /// Start capturing auth URLs from rclone stdout
    /// Call this before initiating OAuth flow on iOS
    public func startAuthURLCapture() {
        #if !FILE_PROVIDER_EXTENSION
        RcloneStartAuthURLCapture()
        #endif
    }

    /// Stop capturing auth URLs
    /// Call this after OAuth flow completes
    public func stopAuthURLCapture() {
        #if !FILE_PROVIDER_EXTENSION
        RcloneStopAuthURLCapture()
        #endif
    }

    /// Clear any captured auth URL
    public func clearAuthState() {
        #if !FILE_PROVIDER_EXTENSION
        RcloneClearAuthState()
        #endif
    }

    /// Cancel any in-progress OAuth flow
    /// Call this when the user dismisses the OAuth browser/webview without completing auth
    /// Returns true if an auth flow was cancelled, false if none was in progress
    @discardableResult
    public func cancelPendingAuth() -> Bool {
        #if !FILE_PROVIDER_EXTENSION
        return RcloneCancelPendingAuth()
        #else
        return false
        #endif
    }

    public var configPath: URL {
        #if DEBUG
        if let testConfigPath = Self.testConfigPath { return testConfigPath }
        #endif
        #if os(iOS) || os(tvOS)
        // On iOS/tvOS, use app group directory
        return appGroupUrl?.appendingPathComponent("rclone.conf") ?? documentsUrl.appendingPathComponent("rclone.conf")
        #elseif os(macOS)
        // On macOS, use app group directory for consistency
        return appGroupUrl?.appendingPathComponent("rclone.conf") ?? documentsUrl.appendingPathComponent("rclone.conf")
        #endif
    }

    /// Same file on disk, regardless of how the path was spelled.
    ///
    /// Both sides are symlink-resolved and standardized: the app group
    /// container is reached through a symlinked path on macOS
    /// (`/Users/x/Library/Group Containers/...` vs its resolved form), so a
    /// plain `==` on two URLs naming the SAME file compares unequal.
    public static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        a.resolvingSymlinksInPath().standardizedFileURL
            == b.resolvingSymlinksInPath().standardizedFileURL
    }

    /// True when `url` IS this app's rclone config — not merely a file that
    /// happens to be called `rclone.conf`.
    ///
    /// Callers that write back into the canonical config store MUST use this
    /// rather than checking `lastPathComponent`. A normal install has at least
    /// three files by that name: this one, a stale copy in the app-group
    /// Documents folder (which is what the in-app file browser shows), and the
    /// rclone CLI's own `~/.config/rclone/rclone.conf`. Treating any of them as
    /// authoritative writes stale contents over the real config with a fresh
    /// generation — and, at `.authored` intent, clears the deletion record of
    /// every remote in the file, so deleted remotes come back.
    public func isCanonicalConfigFile(_ url: URL) -> Bool {
        Self.isSameFile(url, configPath)
    }

    // MARK: - Native Go Methods (for FPE memory optimization)

    /// Load rclone configuration without starting RC server
    /// This is used by the File Provider Extension to minimize memory usage
    /// Rebuild the plaintext working copy of rclone.conf (`<group>/rclone.conf`)
    /// from the cross-device MASTER — the Keychain item `rcloneConfigKey`
    /// (plaintext, mirrored to iCloud KVS).
    ///
    /// The File Provider Extension's native loader reads ONLY the on-disk
    /// plaintext file; it has no path of its own to the master. On a fresh
    /// install or a new device, that file is created empty by
    /// `DirectRcloneInterface.initialize()` and is only ever populated as a
    /// side effect of the MAIN APP running `updateConfig`. If the FPE is asked
    /// to enumerate before the main app has done that (common on new setups, or
    /// when the main app hasn't been foregrounded since the config synced via
    /// iCloud), the FPE sees an empty config → zero remotes → nothing shows and
    /// toggling enabled remotes appears to do nothing because no remote can
    /// resolve. This makes the FPE self-sufficient: it pulls the master itself.
    ///
    /// The master is always PLAINTEXT even when the user has enabled
    /// conf-encryption (conf-encryption only affects the RC server's separate
    /// encrypted copy under `Documents/`), so writing it to the plaintext
    /// working copy is always correct for the native loader.
    @discardableResult
    public func materializeConfigFromMasterIfAvailable() -> Bool {
        // Screenshot mode must never touch the real working copy.
        if EnterSpaceScreenshotMode.isActive { return false }
        guard let workingCopyURL = appGroupRootConfURL else { return false }
        // With the daemon silent the KVS tier would read as empty, which is not the
        // same as absent (on tvOS it would promote the demoted Keychain copy). Keep
        // the working copy; the recovery event reconciles.
        if ICloudKVSGate.daemonIsSilent { return false }

        // GENERATION-AWARE reconcile across the two masters (KVS, Keychain) and
        // the on-disk root copy. The newest generation wins, so a deletion that
        // synced in from another device (higher generation, fewer remotes) is
        // allowed to SHRINK the working copy — the old "never replace with fewer
        // remotes" guard used to block exactly that, resurrecting deletes.
        // Candidates are validated (parseable plaintext INI) and the Keychain
        // tier is demoted on tvOS — see reconcileCandidates.
        let kvs = ICloudKVSGate.authoritative
        let tiers = readConfigTiers(kvs)
        let candidates = reconcileCandidates(from: tiers)
        // Compare against the ACTUAL working-copy file (not the disk tier,
        // which may be satisfied by the tvOS legacy-root fallback) so the
        // relocated file is materialized even when a legacy copy already
        // matches the winner.
        let rootConf = (try? String(contentsOf: workingCopyURL, encoding: .utf8)) ?? ""

        guard let resolved = ConfigReconcile.resolve(candidates) else {
            logConfigAdoption(source: "materialize", tiers: tiers, candidates: candidates, result: nil)
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("📥 [FPE] No master config available to materialize (all sources empty)")
            return false
        }
        logConfigAdoption(source: "materialize", tiers: tiers, candidates: candidates, result: resolved)
        let (winner, gen, _) = resolved

        // ADOPTION-SIDE MASS-DELETION GUARD.
        //
        // The write path has refused implausible bulk drops for a long time.
        // Adoption never did, and adoption is where the damage actually lands:
        // a stale tier winning a reconcile REPLACES the working copy, and the
        // next `config/dump` round-trip then re-publishes the smaller config as
        // if the user had deleted those remotes.
        //
        // Observed 2026-08-05: the Keychain tier sat at generation 0 holding a
        // 63-remote copy while the live config had 72. When it won — in the
        // file-provider extension, where KVS is unusable and there is no
        // third opinion — it took out Stronghold, Fortified, FORTRESS,
        // OneDrive and fifteen more, and brought back ten the user had
        // deleted. Exactly the two symptoms reported, from one tier.
        //
        // Losses a tombstone explains are not losses. What is refused here is
        // a winner that silently drops a large share of remotes NOBODY deleted.
        let unexplained = ConfigReconcile.unexplainedLosses(
            old: rootConf, new: winner,
            tombstones: ConfigReconcile.mergeTombstones(candidates.map(\.tombstones)))
        if ConfigReconcile.isUnexplainedMassLoss(dropped: unexplained.count,
                                                 known: countIniSections(rootConf)) {
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").fault("""
                📥 [FPE] REFUSED to materialize gen \(LogRedaction.text(gen), privacy: .public): it drops \
                \(LogRedaction.text(unexplained.count), privacy: .public) of \(LogRedaction.text(self.countIniSections(rootConf)), privacy: .public) \
                remotes that no tombstone accounts for — \(LogRedaction.text(unexplained.sorted().joined(separator: ", ")), privacy: .public). \
                Keeping the working copy. A tier is stale or unstamped.
                """)
            return false
        }

        if rootConf == winner {
            // Content already correct — just keep the root's generation sidecar in step.
            if appGroupRootConfGen() != gen, let u = appGroupRootGenURL {
                try? String(gen).write(to: u, atomically: true, encoding: .utf8)
            }
            return false
        }

        do {
            RcloneWorkingConfig.backupBeforeReplace(oldContent: rootConf, newContent: winner)
            try winner.write(to: workingCopyURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: workingCopyURL.path)
            if let u = appGroupRootGenURL { try? String(gen).write(to: u, atomically: true, encoding: .utf8) }
            // Keep the disk tier's presence records in step with the conf it
            // just adopted. Without this the FPE — often the only process that
            // runs for long stretches — leaves a tombstone file lagging the
            // config beside it, and a later main-app write merges the stale
            // map back in.
            if let u = RcloneWorkingConfig.tombstonesURL,
               let json = encodeTombstones(ConfigReconcile.mergeTombstones(candidates.map(\.tombstones))) {
                try? json.write(to: u, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: u.path)
            }
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("📥 [FPE] Materialized working config from master (gen \(gen), \(self.countIniSections(winner)) remotes)")
            return true
        } catch {
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("❌ [FPE] Failed to materialize working config: \(error.localizedDescription)")
            return false
        }
    }

    public func loadConfigNative() -> Bool {
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("🚀 [FPE] loadConfigNative() called")
        print("🚀 [FPE] loadConfigNative() called - configPath: \(configPath.path)")

        // Pull the latest config from the cross-device master BEFORE reading the
        // on-disk file, so the FPE is never stuck with an empty/stale working
        // copy on new setups or new devices.
        autoreleasepool { _ = materializeConfigFromMasterIfAvailable() }

        // Check if config file exists and log its contents
        let configExists = FileManager.default.fileExists(atPath: configPath.path)
        print("📄 [FPE] Config file exists at path: \(configExists)")
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("📄 [FPE] Config file exists: \(configExists)")

        if configExists {
            if let configSize = try? FileManager.default.attributesOfItem(atPath: configPath.path)[.size] as? Int64 {
                print("📊 [FPE] Config file size: \(configSize) bytes")
                os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("📊 [FPE] Config file size: \(configSize) bytes")
            }
            // NOTE: Never log config contents - contains sensitive credentials
        } else {
            print("⚠️ [FPE] Config file does NOT exist at: \(configPath.path)")
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("⚠️ [FPE] Config file missing!")

            // Check if app group URL is valid
            if let appGroup = appGroupUrl {
                print("✅ [FPE] App group URL is valid: \(appGroup.path)")
                let appGroupExists = FileManager.default.fileExists(atPath: appGroup.path)
                print("📁 [FPE] App group directory exists: \(appGroupExists)")
            } else {
                print("❌ [FPE] App group URL is NIL!")
            }
        }

        guard let tempDir = getWritableTempDirectory() else {
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("❌ [FPE] Failed to get writable temp directory")
            print("❌ [FPE] Failed to get writable temp directory")
            return false
        }

        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("📁 [FPE] Using temp dir: \(tempDir.path)")
        print("📁 [FPE] Using temp dir: \(tempDir.path)")

        print("⏳ [FPE] About to call RcloneLoadConfig...")
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("⏳ [FPE] About to call RcloneLoadConfig...")

        // Initialize scrypt cache BEFORE loading config (for encrypted remotes).
        // On iOS the extension cannot afford to run scrypt itself, so it loads
        // the keys the app derived. Same directory and same device-local
        // secret as the app — see `scryptCacheDirectoryPath` /
        // `scryptCacheSecret`. Read-only here: the app mints the secret.
        //
        // No ValidateAndClean in the extension: it deletes every file it
        // cannot open, so an extension that momentarily cannot read the
        // secret must not be allowed to wipe the app's cache.
        let cacheDir = scryptCacheDirectoryPath
        let cacheSecret = scryptCacheSecret(createIfMissing: false)
        RcloneInitScryptCache(cacheDir, cacheSecret)

        let debugState = RcloneGetScryptCacheDebugState()
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("🔐 [FPE] scrypt cache secret present=\(LogRedaction.text(!cacheSecret.isEmpty), privacy: .public) \(LogRedaction.text(debugState), privacy: .public)")

        var err: NSError?
        var fpeCustomEnvVars = KeychainManager.shared.getRcloneEnvironmentVariablesJSON()

        // Inject RCLONE_CONFIG_PASS so RcloneLoadConfig can decrypt an
        // encrypted rclone.conf without prompting (FPE has no UI). The
        // conf-encryption password lives in the synced keychain — same
        // place the main app reads it from. Without this the FPE's
        // LoadConfig hits the interactive password prompt, which fails
        // silently in extension context, leaving rclone with an empty
        // config — every subsequent crypt:// operation then trips the
        // SCRYPT_CACHE_MISS workaround dialog because no remote can
        // resolve.
        if let confPassword = RcloneConfPasswordManager.password,
           !confPassword.isEmpty {
            var envDict: [String: String] = [:]
            if !fpeCustomEnvVars.isEmpty,
               let data = fpeCustomEnvVars.data(using: .utf8),
               let existing = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                envDict = existing
            }
            // User-supplied custom env vars take precedence — if they
            // already pinned RCLONE_CONFIG_PASS for some reason, keep it.
            if envDict["RCLONE_CONFIG_PASS"] == nil {
                envDict["RCLONE_CONFIG_PASS"] = confPassword
                if let data = try? JSONSerialization.data(withJSONObject: envDict),
                   let json = String(data: data, encoding: .utf8) {
                    fpeCustomEnvVars = json
                }
                print("🔐 [FPE] Injected RCLONE_CONFIG_PASS for encrypted conf decryption")
                os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("🔐 [FPE] Injected RCLONE_CONFIG_PASS")
            }
        }

        // NB: do NOT call RcloneTuneMemory with a budget near the extension's
        // 21 MB ceiling — a 12 MB limit sat below the Go runtime's own baseline,
        // the collector thrashed and every config load FAILED instantly.

        #if os(iOS)
        // The extension restores the Filen sessions the app saved instead of
        // signing in: for some accounts that derives a key with several times
        // the memory it may use. Only the extension: the app loads its config
        // here too, and is what saves them.
        if useFP {
            var envDict = (fpeCustomEnvVars.data(using: .utf8)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }) ?? [:]
            envDict["RCLONE_FILEN_SAVED_SESSIONS_ONLY"] = "true"
            if let data = try? JSONSerialization.data(withJSONObject: envDict),
               let json = String(data: data, encoding: .utf8) {
                fpeCustomEnvVars = json
            }
        }
        #endif

        Self.activateClientCertificateRoot()
        RcloneLoadConfig(configPath.path, tempDir.path, fpeCustomEnvVars, &err)

        #if os(iOS)
        if useFP {
            // The extension lives within about 20 MB. At Go's default the heap
            // may grow to twice its live size (and to 4 MB at least) before the
            // collector runs. A percentage only, no byte limit: see the note above.
            RcloneTuneMemory(0, 10)
            // Starting up leaves garbage on both heaps, and the extension has
            // too little to wait for either to give it back.
            RcloneReleaseMemory()
            malloc_zone_pressure_relief(nil, 0)
        }
        #endif
        print("✔️ [FPE] RcloneLoadConfig returned")
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("✔️ [FPE] RcloneLoadConfig returned")

        if let error = err {
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("❌ [FPE] Failed to load config natively: \(error.localizedDescription)")
            print("❌ [FPE] Failed to load config natively: \(error.localizedDescription)")
            print("❌ [FPE] Error domain: \(error.domain), code: \(error.code)")
            return false
        }

        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("✅ [FPE] Loaded config natively - NO ERROR")
        print("✅ [FPE] Loaded config natively for FPE - NO ERROR")
        return true
    }

    // MARK: - rclone option floors (self-healing)

    /// Only ever one enforcer loop, no matter how often rclone restarts.
    /// nonisolated(unsafe): flipped once, under `floorEnforcerLock`.
    private nonisolated(unsafe) static var floorEnforcerRunning = false
    private static let floorEnforcerLock = NSLock()

    /// Keeps `Checkers >= checkersFloor` and `UseListR = true` true for the
    /// lifetime of the process, re-asserting on a timer.
    ///
    /// A one-shot `options/set` at startup was not enough, for two measured
    /// reasons:
    ///
    /// * It races rclone's listener. On 3 of 7 observed restarts BOTH sets
    ///   failed with NSURLError -1004 (cannot connect) because they fired
    ///   before the RC was accepting connections — and nothing retried, so the
    ///   floor simply never applied for that run.
    /// * Something still resets `Checkers` (and `Transfers`) to 1 at runtime
    ///   after a successful apply. It is not the env var (the clamp never
    ///   fires — RCLONE_CHECKERS is unset), not the reduce-CPU path (never
    ///   runs), and no Swift call site writes 1; every one writes 2/4 or 8/16.
    ///   The writer is still unidentified, so rather than guess, this makes the
    ///   invariant self-healing: whatever writes 1 gets overwritten within a
    ///   minute.
    ///
    /// Cheap: two loopback RC calls a minute, and it logs only on transitions
    /// so a stable process stays quiet.
    private func startRcloneOptionFloorEnforcer() {
        Self.floorEnforcerLock.lock()
        let alreadyRunning = Self.floorEnforcerRunning
        Self.floorEnforcerRunning = true
        Self.floorEnforcerLock.unlock()
        guard !alreadyRunning else { return }

        // NOT Task.detached: tvOS builds with
        // SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor, so a detached (nonisolated)
        // task cannot call `request` or read `checkersFloor`. A plain Task
        // inherits this method's isolation and works on every platform.
        Task { [weak self] in
            struct MainOptions: Decodable {
                struct Main: Decodable {
                    let Checkers: Int?; let Transfers: Int?; let UseListR: Bool?
                    let ListCutoff: Int?; let NoCheckDest: Bool?; let NoTraverse: Bool?; let NoUpdateModTime: Bool?
                }
                let main: Main?
            }
            var lastReported: String?
            while !Task.isCancelled {
                guard let self else { return }
                let current: MainOptions? = await withCheckedContinuation { continuation in
                    self.request(queryString: "options/get", jsonData: nil, timeout: 10,
                                 decodeAs: MainOptions.self) { decoded, _ in
                        continuation.resume(returning: decoded)
                    }
                }
                let checkers = current?.main?.Checkers
                let useListR = current?.main?.UseListR

                var fix: [String: Any] = [:]
                if checkers == nil || checkers! < Self.checkersFloor {
                    fix["Checkers"] = Self.checkersFloor
                }
                if useListR != true { fix["UseListR"] = true }
                // Globals the extension's LoadConfig env leaves behind in this
                // process (`fpeOnlyEnv` in the bridge): CHECKERS=1, TRANSFERS=1,
                // NO_CHECK_DEST, NO_TRAVERSE, NO_UPDATE_MODTIME, read into the
                // RC server's globals by every restart after LoadConfig had
                // run — every sleep/wake. The bridge now clears them before it
                // starts; this is the second lock on the same door, for an RC
                // that came up under an env something else set.
                if let t = current?.main?.Transfers, t < Self.transfersFloor { fix["Transfers"] = Self.transfersFloor }
                if (current?.main?.ListCutoff ?? 0) < Self.listCutoffFloor { fix["ListCutoff"] = Self.listCutoffFloor }
                if current?.main?.NoCheckDest == true { fix["NoCheckDest"] = false }
                if current?.main?.NoTraverse == true { fix["NoTraverse"] = false }
                if current?.main?.NoUpdateModTime == true { fix["NoUpdateModTime"] = false }

                if !fix.isEmpty,
                   let data = try? JSONSerialization.data(withJSONObject: ["main": fix]) {
                    struct Empty: Decodable {}
                    let ok: Bool = await withCheckedContinuation { continuation in
                        self.request(queryString: "options/set", jsonData: data,
                                     timeout: 10, decodeAs: Empty.self) { _, error in
                            continuation.resume(returning: error == nil)
                        }
                    }
                    // Report only when the situation changes, so a healthy
                    // process logs once and then stays silent.
                    let state = "\(fix.keys.sorted().joined(separator: "+"))-\(ok)"
                    if state != lastReported {
                        lastReported = state
                        if ok {
                            print("🧵 rclone option floor applied: \(fix) (was Checkers=\(checkers.map(String.init) ?? "?"), UseListR=\(useListR.map(String.init) ?? "?"))")
                        } else {
                            print("⚠️ rclone option floor: could not apply \(fix) — will retry")
                        }
                    }
                } else if lastReported != nil {
                    lastReported = nil
                    print("🧵 rclone option floor: holding (Checkers=\(checkers ?? -1), UseListR=true)")
                }

                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    // MARK: - Backend capability probe (ListR)

    /// Cache of `remote -> Features.ListR`, so a capability probe costs one RC
    /// call per remote per launch rather than one per listing.
    /// nonisolated(unsafe): guarded by `listRCapabilityLock`.
    private nonisolated(unsafe) static var listRCapability: [String: Bool] = [:]
    private static let listRCapabilityLock = NSLock()

    /// True when `remote` implements rclone's native server-side recursive
    /// listing (`Features.ListR`).
    ///
    /// This is THE gate for "may I ask for one recursive `operations/list`?".
    /// When a backend has ListR (and `UseListR` is on, which this app now
    /// defaults) rclone satisfies a recursive list server-side. When it does
    /// NOT, rclone falls back to `fs/walk.listRwalk`, which spawns a goroutine
    /// per directory blocked on a `--checkers`-sized channel — measured at
    /// 31,454 parked goroutines and a 54 GB Go heap on a large crypt+sftp tree.
    /// Callers that would otherwise list a whole remote must walk breadth-first
    /// instead when this returns false.
    ///
    /// Unknown/unreachable backends return false: BFS is slower but bounded,
    /// and being wrong in that direction costs time rather than memory.
    public func backendSupportsListR(remote: String) async -> Bool {
        let key = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        if let cached = Self.cachedListR(key) { return cached }

        struct FsInfo: Decodable {
            struct Features: Decodable { let ListR: Bool? }
            let Features: Features?
        }
        guard let body = try? JSONSerialization.data(withJSONObject: ["fs": "\(key):"]) else { return false }
        let info: FsInfo? = await withCheckedContinuation { continuation in
            self.request(queryString: "operations/fsinfo", jsonData: body,
                         timeout: 20, decodeAs: FsInfo.self) { decoded, _ in
                continuation.resume(returning: decoded)
            }
        }
        let supported = info?.Features?.ListR ?? false
        Self.storeListR(key, supported)
        print("📃 ListR probe: \(key) -> \(supported ? "native (recursive list is cheap)" : "none (must walk breadth-first)")")
        return supported
    }

    // NSLock.lock()/unlock() are unavailable from async contexts under Swift 6,
    // so the critical sections live in these synchronous helpers.
    private static func cachedListR(_ key: String) -> Bool? {
        listRCapabilityLock.lock()
        defer { listRCapabilityLock.unlock() }
        return listRCapability[key]
    }

    private static func storeListR(_ key: String, _ value: Bool) {
        listRCapabilityLock.lock()
        defer { listRCapabilityLock.unlock() }
        listRCapability[key] = value
    }

    /// List files using native Go method (memory efficient pagination)
    /// Returns JSON string with file array (limited to maxItems)
    nonisolated public func listNative(remotePath: String, maxItems: Int = 50) -> String? {
        var err: NSError?
        let result = RcloneListPaginated(remotePath, maxItems, &err)

        if let error = err {
            print("❌ Failed to list files natively: \(error.localizedDescription)")
            return nil
        }

        return result
    }

    /// List ALL files using native Go method (retrieves complete directory listing)
    /// Returns JSON string with ALL files in the directory
    /// WARNING: This loads all results into memory. Use listNativeToFile for large directories.
    nonisolated public func listNativeAll(remotePath: String, batchSize: Int = 100) -> String? {
        var err: NSError?
        let result = RcloneListPaginatedAll(remotePath, batchSize, &err)

        if let error = err {
            print("❌ Failed to list all files natively: \(error.localizedDescription)")
            return nil
        }

        return result
    }

    /// List ALL files using native Go method, streaming results to a temp file
    /// This is memory-efficient and can handle directories with unlimited files
    /// Returns the file path to a JSONL file (one JSON object per line)
    nonisolated public func listNativeToFile(remotePath: String) -> String? {
        try? listNativeToFileResult(remotePath: remotePath).get()
    }

    /// `listNativeToFile`, keeping the reason a listing failed. The caller
    /// needs it to tell an unreachable remote from one that answered "no".
    nonisolated public func listNativeToFileResult(remotePath: String) -> Result<String, Error> {
        var err: NSError?
        let result = RcloneListPaginatedToFile(remotePath, &err)

        if let error = err {
            print("❌ Failed to list files to temp file: \(error.localizedDescription)")
            return .failure(error)
        }
        print("✅ [FPE] List results written to temp file: \(String(describing: result))")
        return .success(result)
    }

    /// Read file using native Go method (streaming, memory efficient)
    /// progressPath: full path where progress file should be written
    /// Returns error if any
    nonisolated public func readFileNative(remotePath: String, destPath: String, progressPath: String) -> Error? {
        var err: NSError?
        RcloneReadFileStream(remotePath, destPath, progressPath, &err)
        return err
    }

    /// Write file using native Go method (streaming, memory efficient)
    /// progressPath: full path where progress file should be written
    /// Returns error if any
    nonisolated public func writeFileNative(sourcePath: String, remotePath: String, progressPath: String) -> Error? {
        var err: NSError?
        RcloneWriteFileStream(sourcePath, remotePath, progressPath, &err)
        return err
    }

    /// Write file with versioning backup support
    /// If backupDir is non-empty and destination exists, it will be backed up first
    /// This enables Time Machine-like versioning for all file operations
    /// - Parameters:
    ///   - sourcePath: Local source file path
    ///   - remotePath: Full remote path like "remote:path/to/file"
    ///   - backupDir: Backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
    ///   - progressPath: Path where progress file should be written
    /// - Returns: Error if any
    nonisolated public func writeFileNativeWithBackup(sourcePath: String, remotePath: String, backupDir: String, progressPath: String) -> Error? {
        var err: NSError?
        RcloneWriteFileStreamWithBackup(sourcePath, remotePath, backupDir, progressPath, &err)
        return err
    }

    /// Rename/move file using native Go method
    nonisolated public func renameFileNative(srcRemotePath: String, dstRemotePath: String) -> Error? {
        var err: NSError?
        RcloneRenameFile(srcRemotePath, dstRemotePath, &err)
        return err
    }

    /// Rename/move file with versioning backup support
    /// If backupDir is non-empty and the destination file exists, it will be backed up first
    /// - Parameters:
    ///   - srcRemotePath: Source path like "remote:path/to/src"
    ///   - dstRemotePath: Destination path like "remote:path/to/dst"
    ///   - backupDir: Backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
    /// - Returns: Error if any
    nonisolated public func renameFileNativeWithBackup(srcRemotePath: String, dstRemotePath: String, backupDir: String) -> Error? {
        var err: NSError?
        RcloneRenameFileWithBackup(srcRemotePath, dstRemotePath, backupDir, &err)
        return err
    }

    /// Delete file/directory using native Go method
    nonisolated public func deleteFileNative(remotePath: String, isDir: Bool) -> Error? {
        var err: NSError?
        RcloneDeleteFile(remotePath, isDir, &err)
        return err
    }

    /// Delete file with versioning backup support
    /// If backupDir is non-empty and file exists, it will be backed up first before deletion
    /// - Parameters:
    ///   - remotePath: Full remote path like "remote:path/to/file"
    ///   - backupDir: Backup directory path like "remote:folder/.folder-versioning/2024-01-15" (empty to skip backup)
    ///   - isDir: True if deleting a directory (directories don't get backed up)
    /// - Returns: Error if any
    nonisolated public func deleteFileNativeWithBackup(remotePath: String, backupDir: String, isDir: Bool) -> Error? {
        var err: NSError?
        RcloneDeleteFileWithBackup(remotePath, backupDir, isDir, &err)
        return err
    }

    /// Create directory using native Go method
    nonisolated public func mkdirNative(remotePath: String) -> Error? {
        var err: NSError?
        RcloneMkDir(remotePath, &err)
        return err
    }
      
    public func request<T>(queryString: String, jsonData: Data?, timeout: TimeInterval, decodeAs: T.Type, priority: TaskPriority = .medium, background: Bool = false, completion: @escaping (T?, Error?) -> Void) where T : Decodable {
        // Screenshot automation: serve a fictional response (no network) for the
        // queries that drive the captured views. Unrecognized queries fall through.
        if EnterSpaceScreenshotMode.isActive,
           let demo = EnterSpaceScreenshotMode.demoJSONData(for: queryString, jsonData: jsonData) {
            DispatchQueue.main.async {
                do { completion(try JSONDecoder().decode(T.self, from: demo), nil) }
                catch { completion(nil, error) }
            }
            return
        }
        #if !os(tvOS)
        if let refusal = FreeAccess.refusal(endpoint: queryString, json: jsonData) {
            DispatchQueue.main.async { completion(nil, refusal) }
            return
        }
        #endif
        Task(priority: priority) { [weak self] in
            guard let self = self else {
                completion(nil, NSError(domain: "Rclone", code: -1, userInfo: [NSLocalizedDescriptionKey: "Rclone instance deallocated"]))
                return
            }

            // Background (capacity `about` / widget) calls use a SEPARATE lane so
            // a slow bucket scan can't starve the interactive listing slots.
            let sem = background ? self.backgroundRequestSemaphore : self.requestSemaphore
            await sem.wait()

            if let url = URL(string: queryString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!, relativeTo: appRcUrl) {
                    Rclone.logRequest(endpoint: queryString, jsonData: jsonData)
                    var request = URLRequest(url: url)
                 if jsonData != nil {
                     request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                     request.httpBody = jsonData
                 }
                 request.httpMethod = "POST"
                 request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
                request.timeoutInterval = timeout
                // Always add authentication using the current shared password
                let password = self.sharedPassword
                if !password.isEmpty {
                    let loginString = "\(defaultUser):\(password)"
                    print("🔑 Request auth: user='\(defaultUser)' pass=[REDACTED]")
                    guard let loginData = loginString.data(using: .utf8) else {
                        Task {
                            await sem.signal()
                        }
                        DispatchQueue.main.async {
                            print("Error: Could not encode login credentials")
                            completion(nil, NSFileProviderError(.serverUnreachable))
                        }
                        return
                    }
                    let base64LoginString = loginData.base64EncodedString()
                    request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                } else {
                    print("⚠️ Request auth: password is EMPTY!")
                }

                let task = CertificateTrustHelper.sharedTrustingSession.dataTask(with: request) { [weak self] (data, response, error) in
                    defer {
                        Task {
                            await sem.signal()
                        }
                    }

                    let statusCode = (response as? HTTPURLResponse)?.statusCode
                    let decoder = JSONDecoder()
                     if error != nil {
                         DispatchQueue.main.async {
                             print("❌ Rclone request error for \(url.absoluteString)")
                             print("❌ Error: \(error!)")
                             if let urlError = error as? URLError {
                                 print("❌ URLError code: \(urlError.code.rawValue)")
                                 switch urlError.code {
                                 case .cannotConnectToHost:
                                     print("❌ Cannot connect to host - server may not be running")
                                 case .timedOut:
                                     print("❌ Request timed out")
                                 case .networkConnectionLost:
                                     print("❌ Network connection lost")
                                 case .notConnectedToInternet:
                                     print("❌ Not connected to internet")
                                 default:
                                     print("❌ Other network error: \(urlError.localizedDescription)")
                                 }
                             }
                             // Network error - server unreachable
                             completion(nil, NSFileProviderError(.serverUnreachable))
                         }
                         return
                     }

                    // Handle 401 Unauthorized - refresh htpasswd with current password
                    if statusCode == 401, let strongSelf = self {
                         Task { @MainActor in
                             // Use sharedPassword which reads from iCloud (source of truth)
                             let password = strongSelf.sharedPassword
                             let htpasswdPath = strongSelf.htpasswdPath().path

                             // Log htpasswd presence (not contents — may contain credential hashes)
                             if let htpasswdContents = try? String(contentsOfFile: htpasswdPath, encoding: .utf8) {
                                 print("🔐 401 Debug - htpasswd file exists, \(htpasswdContents.count) chars")
                             }
                             print("🔐 401 Debug - sharedPassword: [REDACTED] (len=\(password.count))")

                             guard !password.isEmpty else {
                                 print("⚠️ No stored password found for htpasswd refresh")
                                 return
                             }

                             // Refresh htpasswd file with the current shared password
                             do {
                                 try updateHtpasswdFile(defaultUser, password, htpasswdPath)
                                 print("🔄 Refreshed htpasswd file due to 401 error")

                                 // Verify the new file was written
                                 if let newContents = try? String(contentsOfFile: htpasswdPath, encoding: .utf8) {
                                     print("🔐 401 Debug - new htpasswd file written, \(newContents.count) chars")
                                 }
                             } catch {
                                 print("❌ Failed to refresh htpasswd: \(error)")
                             }
                         }
                    }

                    var decodedData: T? = nil
                    var rcloneError: Error? = nil
                    if let data = data {
                        do {
                             if statusCode == 200 {
                                 decodedData = try decoder.decode(T.self, from: data)
                             } else {
                                 print("Received non-200 status code: \(statusCode ?? 0)")
                                 // Try to extract error message from rclone response
                                 if let errorResponse = try? decoder.decode(ErrorResponse.self, from: data) {
                                     print("Rclone error: \(errorResponse.error)")
                                     rcloneError = NSError(domain: "Rclone", code: statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: errorResponse.error])
                                 }
                             }
                        } catch {
                            print("Error decoding JSON: \(error)")
                        }
                    }
                     DispatchQueue.main.async {
                         if decodedData == nil {
                             // Return the rclone error if available, otherwise generic error
                             completion(nil, rcloneError ?? NSFileProviderError(.serverUnreachable))
                         } else {
                             completion(decodedData, nil)
                         }
                     }
                }
                task.resume()
            } else {
                await sem.signal()
                completion(nil, NSFileProviderError(.noSuchItem))
            }
        }
    }

    public func requestAsync<T>(queryString: String, jsonData: Data?, timeout: TimeInterval, decodeAs: T.Type, priority: TaskPriority = .medium, background: Bool = false) async throws -> T? where T : Decodable {
        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: timeout, decodeAs: decodeAs, priority: priority, background: background) { data, err in
                if let err = err {
                    continuation.resume(throwing: err)
                    return
                }
                guard let data = data else {
                    fatalError("No data returned")
                }
                continuation.resume(returning: data)
            }
        }
    }
    
    func getMimeType(from fileURL: URL) -> String? {
        let fileExtension = fileURL.pathExtension
        if let utType = UTType(filenameExtension: fileExtension) {
            return utType.preferredMIMEType
        }
        
        return nil
    }
    
    public func request(
        queryString: String,
        timeout: TimeInterval,
        completion: @escaping (String?, Error?) -> Void
    ) {
        #if !os(tvOS)
        if let refusal = FreeAccess.refusal(endpoint: queryString) {
            completion(nil, refusal)
            return
        }
        #endif
        Task { [weak self] in
            guard let self = self else {
                completion(nil, NSError(domain: "Rclone", code: -1, userInfo: [NSLocalizedDescriptionKey: "Rclone instance deallocated"]))
                return
            }

            // Wait for semaphore (limits to 4 concurrent requests)
            await self.requestSemaphore.wait()

            // Always add authentication using the current shared password
            var headers: HTTPHeaders = [:]
            let password = self.sharedPassword
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                guard let loginData = loginString.data(using: .utf8) else {
                    print("Error: Could not encode login credentials")
                    await self.requestSemaphore.signal()
                    completion(nil, NSFileProviderError(.notAuthenticated))
                    return
                }
                let base64LoginString = loginData.base64EncodedString()
                headers = [
                    "Authorization":"Basic \(base64LoginString)",
                ]
            }

            guard let url = URL(string: queryString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!, relativeTo: await getRcUrl()) else {
                await self.requestSemaphore.signal()
                completion(nil, NSFileProviderError(.noSuchItem))
                return
            }
            CertificateTrustHelper.pinnedAFSession.request(url, method: .post, headers: headers).responseString { [weak self] response in
                Task {
                    await self?.requestSemaphore.signal()
                }
                // Note: Don't use debugPrint(response) here - it exposes secrets from config/dump
                switch response.result {
                case .success:
                    completion(response.value, response.value == nil ? NSFileProviderError(.serverUnreachable) : nil)
                case let .failure(error):
                    print(error)
                    completion(nil, NSFileProviderError(.serverUnreachable))
                }
            }
        }
    }
    
    public func request<T>(
        queryString: String,
        sourceFile: URL,
        fileName: String,
        timeout: TimeInterval,
        decodeAs: T.Type,
        progress: Progress,
        completion: @escaping (T?, Error?) -> Void
    ) where T: Decodable & Sendable {
        #if !os(tvOS)
        if let refusal = FreeAccess.refusal(endpoint: queryString) {
            completion(nil, refusal)
            return
        }
        #endif
        // Capture type outside concurrent context to avoid Sendable warning
        let responseType = decodeAs

        Task { [weak self] in
            guard let self = self else {
                completion(nil, NSError(domain: "Rclone", code: -1, userInfo: [NSLocalizedDescriptionKey: "Rclone instance deallocated"]))
                return
            }

            // Wait for semaphore (limits to 4 concurrent requests)
            await self.requestSemaphore.wait()

            // Always add authentication using the current shared password
            var headers: HTTPHeaders = [:]
            let password = self.sharedPassword
            if !password.isEmpty {
                let loginString = "\(defaultUser):\(password)"
                guard let loginData = loginString.data(using: .utf8) else {
                    print("Error: Could not encode login credentials")
                    await self.requestSemaphore.signal()
                    completion(nil, NSFileProviderError(.notAuthenticated))
                    return
                }
                let base64LoginString = loginData.base64EncodedString()
                headers = [
                    "Authorization":"Basic \(base64LoginString)",
                ]
            }

            progress.kind = .file
            progress.fileOperationKind = .uploading

            // NFC-normalize for cloud services (iOS may decompose ñ→n+combining tilde)
            let normalizedQueryString = queryString.precomposedStringWithCanonicalMapping
            let normalizedFileName = fileName.precomposedStringWithCanonicalMapping

            guard let url = URL(string: normalizedQueryString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!, relativeTo: appRcUrl) else {
                await self.requestSemaphore.signal()
                completion(nil, NSFileProviderError(.noSuchItem))
                return
            }

            Rclone.logRequest(endpoint: normalizedQueryString, jsonData: nil)

            // Note: The following code triggers a Sendable warning for capturing T.Type
            // This is a false positive - metatypes are safe to send across concurrency boundaries
            // as they're just compile-time type information, not runtime data

            CertificateTrustHelper.pinnedAFSession.upload(multipartFormData: { multipartFormData in
                // Use the explicit overload so Alamofire never tries to infer the
                // MIME type from the file extension. Dot-files (e.g. ".dir") have
                // an empty pathExtension, causing mimeType() to return nil and
                // Alamofire to throw bodyPartFilenameInvalid.
                multipartFormData.append(
                    sourceFile,
                    withName: normalizedFileName,
                    fileName: normalizedFileName,
                    mimeType: "application/octet-stream"
                )
            }, to: url, method: .post, headers: headers)
            .uploadProgress { uprogress in
                print("Upload Progress: \(uprogress.fractionCompleted)")
                progress.totalUnitCount = 100
                progress.completedUnitCount = Int64(uprogress.fractionCompleted * 100)
            }
            .downloadProgress { dprogress in
                print("Download Progress: \(dprogress.fractionCompleted)")
                progress.totalUnitCount = 100
                progress.completedUnitCount = Int64(dprogress.fractionCompleted * 100)
            }
            .responseData { [weak self] dataResponse in
                // Signal semaphore to free up slot
                Task {
                    await self?.requestSemaphore.signal()
                }

                // Note: Don't use debugPrint(dataResponse) here - it exposes secrets from config/dump

                // Check for errors first
                if let error = dataResponse.error {
                    print("❌ Upload network error: \(error)")
                    print("   Error code: \((error as NSError).code)")
                    print("   Error domain: \((error as NSError).domain)")
                    if let underlyingError = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError {
                        print("   Underlying error: \(underlyingError)")
                    }
                    completion(nil, NSFileProviderError(.serverUnreachable))
                    return
                }

                // Manually decode the response to avoid Sendable warning
                guard let data = dataResponse.data else {
                    print("❌ Upload failed: No response data received")
                    if let response = dataResponse.response {
                        print("   HTTP status: \(response.statusCode)")
                    }
                    completion(nil, NSFileProviderError(.serverUnreachable))
                    return
                }

                let statusCode = dataResponse.response?.statusCode
                let decoder = JSONDecoder()

                if statusCode == 200 {
                    do {
                        let decoded = try decoder.decode(responseType, from: data)
                        completion(decoded, nil)
                    } catch {
                        print("Decoding error: \(error)")
                        completion(nil, NSFileProviderError(.serverUnreachable))
                    }
                } else {
                    print("❌ Upload failed with HTTP status: \(statusCode ?? 0)")
                    if let errorResponse = try? decoder.decode(ErrorResponse.self, from: data) {
                        print("   Rclone error: \(errorResponse.error)")
                        completion(nil, NSError(domain: "Rclone", code: statusCode ?? 500, userInfo: [NSLocalizedDescriptionKey: errorResponse.error]))
                    } else {
                        completion(nil, NSFileProviderError(.serverUnreachable))
                    }
                }
            }
        }
    }
    
    public func requestAsync<T>(queryString: String, sourceFile: URL, fileName: String, timeout: TimeInterval, decodeAs: T.Type, progress: Progress) async throws -> T? where T: Decodable & Sendable {
        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: queryString, sourceFile: sourceFile, fileName: fileName, timeout: timeout, decodeAs: decodeAs, progress: progress) { data, err in
                if let err = err {
                    continuation.resume(throwing: err)
                    return
                }
                guard let data = data else {
                    fatalError("No data returned")
                }
                continuation.resume(returning: data)
            }
        }
    }
    
    /// Client-certificate paths in a remote's config are RELATIVE
    /// (`client-certs/<uuid>.crt`) because the synced rclone.conf must read the
    /// same on every device, and an App Group container's absolute path differs
    /// per device. rclone resolves a relative path against the process working
    /// directory, so every process that runs rclone (app, File Provider
    /// extension) starts in the App Group container. Idempotent and cheap.
    nonisolated public static func activateClientCertificateRoot() {
        // The same directory as the working rclone.conf: the App Group root on
        // iOS/macOS, Caches/rclone-working on tvOS (the App Group is not writable there).
        // Same fallback as ClientCertificateManager.rootDirectory() so the two always agree.
        let root = RcloneWorkingConfig.directoryURL ?? FileManager.default.temporaryDirectory
        if FileManager.default.currentDirectoryPath != root.path {
            _ = FileManager.default.changeCurrentDirectoryPath(root.path)
        }
    }

    /// Reload config from the on-disk config file into rclone's in-memory state.
    /// This is the same Go binding used during initial setup.
    /// GATE 3 (see the ConfSync gates block): never re-point the Go library
    /// at bytes it already loaded — a same-path RcloneSetConfigPath still
    /// re-parses the whole config (90 remotes on the reporter's device).
    public func reloadConfigFromDisk() {
        #if os(tvOS)
        // Never point Go at a missing or emptied file while a copy exists.
        tvSeedConfigFileIfNeeded()
        #endif
        let content = (try? String(contentsOf: configPath, encoding: .utf8)) ?? ""
        let hash = Self.confSHA256(content)
        let skip = confSyncGate.withLock { s -> Bool in
            if !content.isEmpty, s.lastGoLoadedHash == hash { return true }
            s.lastGoLoadedHash = hash
            return false
        }
        if skip {
            recordConfSyncSkip()
            return
        }
        RcloneSetConfigPath(configPath.path, nil)
    }

    public func setup() {
        Rclone.logSessionStart()

        if !FileManager.default.fileExists(atPath: configPath.path) {
            if !FileManager.default.fileExists(atPath: configPath.deletingLastPathComponent().path) {
                try? FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
            }
            print("Config file doesn't exist, creating empty rclone.conf")
        }
        updateConfig()
        reloadConfigFromDisk()

        // Clean up old temporary files on startup
        Task.detached(priority: .background) {
            cleanupTempDirectory()
        }

        // Start accessing all local bookmarks for rclone operations
        // This ensures bookmarks are immediately accessible via their aliases
        // without requiring manual user intervention
        #if !FILE_PROVIDER_EXTENSION && !os(tvOS)
        BookmarkManager.shared.startAccessingAllBookmarks()
        #endif

        #if !FILE_PROVIDER_EXTENSION
        let encryptionPassword = getOrGenerateSharedPassword()
        // Keep the encrypted RC-password copy current for the extension.
        if !encryptionPassword.isEmpty {
            setEncryptedFPEPassword(encryptionPassword)
        }

        // Initialize the scrypt key cache for the main app (derives + caches),
        // so the extension can load keys instead of running scrypt. Sealed
        // with the stable device-local secret, NOT the rotating RC password —
        // see `scryptCacheSecret`. The app is the only minter.
        let cacheDir = scryptCacheDirectoryPath
        let cacheSecret = scryptCacheSecret(createIfMissing: true)
        RcloneInitScryptCache(cacheDir, cacheSecret)

        // Drop files this secret cannot open — the ones sealed under the old
        // rotating password. They are re-derived on next use. App only; the
        // extension never deletes.
        #if !os(tvOS)
        // The retired second location (group root) — never read again.
        if let legacy = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("scrypt_cache"),
           legacy.path != URL(fileURLWithPath: cacheDir).appendingPathComponent("scrypt_cache").path {
            try? FileManager.default.removeItem(at: legacy)
        }
        #endif
        if !cacheSecret.isEmpty {
            let validationResult = RcloneValidateAndCleanScryptCache()
            print("🔐 [MainApp] scrypt cache valid,stale = \(validationResult)")
        }
        print(RcloneGetScryptCacheDebugState())
        #endif
    }

//    func removeNonASCIICharacters(fromFileAtPath filePath: String) throws {
//        // 1. Read the content of the file into a string
//        let fileContent = try String(contentsOfFile: filePath, encoding: .utf8)
//
//        // 2. Filter out non-ASCII characters
//        let cleanedContent = fileContent.filter { character in
//            return character.isASCII
//        }
//
//        // 3. Write the cleaned content back to the file (or a new file)
//        //    This example overwrites the original file.
//        //    For a new file, change the 'filePath' argument.
//        try cleanedContent.write(toFile: filePath, atomically: true, encoding: .utf8)
//    }

//    // Example usage:
//    let filePath = "/path/to/your/file.txt" // Replace with the actual path to your file
//
//    do {
//        try removeNonASCIICharacters(fromFileAtPath: filePath)
//        print("Non-ASCII characters successfully removed from \(filePath)")
//    } catch {
//        print("Error removing non-ASCII characters: \(error)")
//    }

    // MARK: - Crash Detection and Recovery

    /// Check if the app has crashed multiple times in a row and handle recovery
    private func checkForCrashLoop() -> Bool {
        let defaults = SharedData.defaultsGroup
        let now = Date().timeIntervalSince1970

        // Get current crash count and last crash time
        let crashCount = defaults?.integer(forKey: crashCountKey) ?? 0
        let lastCrashTime = defaults?.double(forKey: lastCrashTimeKey) ?? 0

        // Reset crash count if it's been more than 30 seconds since last crash
        if now - lastCrashTime > crashTimeout {
            defaults?.set(0, forKey: crashCountKey)
            defaults?.set(now, forKey: lastCrashTimeKey)
            defaults?.synchronize()
            return false
        }

        // If we've had 3 or more consecutive crashes, trigger recovery
        if crashCount >= 3 {
            print("🚨 Detected \(crashCount) consecutive crashes - triggering rclone.conf recovery")
            performCrashRecovery()
            return true
        }

        return false
    }

    /// Handle crash recovery by resetting the crash counter.
    /// Previously this wiped rclone.conf from Keychain, KVS, and disk which
    /// caused users to lose all their remotes. Now we just reset the counter
    /// and continue — the config is almost never the cause of crashes.
    private func performCrashRecovery() {
        let defaults = SharedData.defaultsGroup
        print("🚨 Detected consecutive crashes — resetting crash counter (config preserved)")
        defaults?.set(0, forKey: crashCountKey)
        defaults?.synchronize()
    }

    /// Record a successful startup (call this when app starts normally)
    public func recordSuccessfulStartup() {
        let defaults = SharedData.defaultsGroup
        let now = Date().timeIntervalSince1970
        defaults?.set(0, forKey: crashCountKey)
        defaults?.set(now, forKey: lastCrashTimeKey)
        defaults?.synchronize()
    }

    /// Record a successful shutdown (call this when app terminates normally)
    public func recordSuccessfulShutdown() {
        let defaults = SharedData.defaultsGroup
        defaults?.set(true, forKey: "didShutdownProperly")
        defaults?.synchronize()
    }

    /// Reset crash count after successful uptime (call this after app has been running for 30+ seconds)
    public func resetCrashCountAfterSuccessfulUptime() {
        let defaults = SharedData.defaultsGroup
        defaults?.set(0, forKey: crashCountKey)
        defaults?.synchronize()
        print("✅ Reset crash count after 30 seconds of successful operation")
    }

    /// Record a crash (call this from crash handler or at next startup)
    public func recordCrash() {
        let defaults = SharedData.defaultsGroup
        let now = Date().timeIntervalSince1970

        let currentCount = defaults?.integer(forKey: crashCountKey) ?? 0
        defaults?.set(currentCount + 1, forKey: crashCountKey)
        defaults?.set(now, forKey: lastCrashTimeKey)
        defaults?.synchronize()

        print("📊 Recorded crash #\(currentCount + 1)")
    }

    /// Check if the previous app session ended abnormally (call this at app startup)
    public func checkForPreviousCrash() {
        let defaults = SharedData.defaultsGroup

        // Check if the app shut down properly in the previous session
        let didShutdownProperly = defaults?.bool(forKey: "didShutdownProperly") ?? false

        // If we didn't shut down properly, it means the previous session crashed
        if !didShutdownProperly {
            recordCrash()
        } else {
            // Reset crash count on normal startup
            defaults?.set(0, forKey: crashCountKey)
            defaults?.synchronize()
        }

        // Clear the shutdown marker for this session
        defaults?.set(false, forKey: "didShutdownProperly")
        defaults?.synchronize()
    }

    /// Split an INI config into (sectionName, fullSectionText) pairs.
    /// Section text includes the `[name]` header through the line before the
    /// next header. Pre-header preamble lines are ignored (rclone configs
    /// don't use them).
    private func iniSections(_ config: String) -> [(String, String)] {
        var result: [(String, String)] = []
        var currentName: String? = nil
        var currentLines: [String] = []
        for line in config.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                if let name = currentName {
                    result.append((name, currentLines.joined(separator: "\n")))
                }
                currentName = String(trimmed.dropFirst().dropLast())
                currentLines = [line]
            } else if currentName != nil {
                currentLines.append(line)
            }
        }
        if let name = currentName {
            result.append((name, currentLines.joined(separator: "\n")))
        }
        return result
    }

    /// Just the section names of an INI config.
    private func iniSectionNames(_ config: String) -> [String] {
        iniSections(config).map { $0.0 }
    }

    /// Count INI section headers (lines like `[remotename]`) to determine how many remotes a config has.
    private func countIniSections(_ config: String) -> Int {
        config.components(separatedBy: .newlines)
            .filter { $0.hasPrefix("[") && $0.hasSuffix("]") }
            .count
    }

    // MARK: - Cross-device config generation + reconciliation
    //
    // The rclone config syncs across devices through iCloud KVS + Keychain, with
    // two on-disk working copies. The OLD reconciliation ("whichever source has
    // MORE remotes wins", plus a union-merge that re-appended any remote a master
    // appeared to have lost) could not represent a DELETION: a stale copy still
    // holding a removed remote always won, so deleted/edited remotes reappeared —
    // and the app-group-root working copy was never shrunk, so it acted as a
    // permanent zombie that resurrected deletions on the next reload. We now
    // stamp every INTENTIONAL write (add/edit/delete) with a monotonically
    // increasing GENERATION and let the newest generation win, so a deletion
    // (higher generation, fewer remotes) correctly beats a stale larger copy.

    static let kvsConfKey = "enter-space-user-rclone.conf"
    static let kvsConfGenKey = "enter-space-user-rclone.conf.gen"
    /// LWW presence records — see `ConfigReconcile.Presence`.
    static let kvsConfTombstonesKey = "enter-space-user-rclone.conf.tombstones"
    private var keychainConfGenKey: String { KeychainManager.rcloneConfigKey + ".gen" }
    private var keychainConfTombstonesKey: String { KeychainManager.rcloneConfigKey + ".tombstones" }

    /// The on-disk working copy — the FPE's native-loader file and the
    /// disk-rescue source. Distinct from `configPath`
    /// (`<group>/Documents/rclone.conf`), the RC server's copy.
    /// iOS/macOS: `<group>/rclone.conf`; tvOS: `Caches/rclone-working/`
    /// because the group root is read-only on real hardware — see
    /// `RcloneWorkingConfig`.
    private var appGroupRootConfURL: URL? { RcloneWorkingConfig.confURL }
    private var appGroupRootGenURL: URL? { RcloneWorkingConfig.genURL }

    private func parseGen(_ s: String?) -> Int64 {
        Int64((s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }
    private func kvsConfGen(_ kvs: NSUbiquitousKeyValueStore) -> Int64 { parseGen(kvs.string(forKey: Self.kvsConfGenKey)) }
    private func keychainConfGen() -> Int64 { parseGen(KeychainManager.shared.getString(forKey: keychainConfGenKey)) }
    private func appGroupRootConfGen() -> Int64 {
        guard let u = appGroupRootGenURL else { return 0 }
        return parseGen(try? String(contentsOf: u, encoding: .utf8))
    }

    /// Highest generation across all synced sources — the basis for the next
    /// intentional write's generation.
    private func currentMaxConfigGeneration() -> Int64 {
        let kvs = ICloudKVSGate.authoritative
        return max(kvsConfGen(kvs), keychainConfGen(), appGroupRootConfGen())
    }

    // MARK: - Tombstone (presence-record) plumbing

    /// Decode a tier's presence records. An absent/garbled map reads as empty
    /// — which is exactly the pre-tombstone behaviour (pure union), so an
    /// install that predates this never sees a spurious deletion.
    private func parseTombstones(_ s: String?) -> ConfigReconcile.Tombstones {
        guard let s, let data = s.data(using: .utf8),
              let map = try? JSONDecoder().decode(ConfigReconcile.Tombstones.self, from: data)
        else { return [:] }
        return map
    }

    private func encodeTombstones(_ map: ConfigReconcile.Tombstones) -> String? {
        guard let data = try? JSONEncoder().encode(map) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func kvsTombstones(_ kvs: NSUbiquitousKeyValueStore) -> ConfigReconcile.Tombstones {
        parseTombstones(kvs.string(forKey: Self.kvsConfTombstonesKey))
    }

    private func keychainTombstones() -> ConfigReconcile.Tombstones {
        parseTombstones(KeychainManager.shared.getString(forKey: keychainConfTombstonesKey))
    }

    private func diskTombstones() -> ConfigReconcile.Tombstones {
        guard let u = RcloneWorkingConfig.tombstonesURL else { return [:] }
        return parseTombstones(try? String(contentsOf: u, encoding: .utf8))
    }

    /// Every tier's presence records, merged. The basis for both reconciliation
    /// and the next intentional write's starting point.
    private func mergedTombstones() -> ConfigReconcile.Tombstones {
        let kvs = ICloudKVSGate.authoritative
        return ConfigReconcile.mergeTombstones([
            kvsTombstones(kvs), keychainTombstones(), diskTombstones(),
        ])
    }

    /// Remote names whose newest record, across every tier, says they were deleted.
    /// Reads the keychain and iCloud, so call it off the main thread.
    func deletedRemoteNames() -> Set<String> {
        Set(mergedTombstones().filter { $0.value.deleted }.keys)
    }

    // NOTE: generation stamping is intentionally NOT centralized anymore.
    // Each tier's generation is written by updateConfig ONLY after that
    // tier's conf write succeeded (see the persist block there) — the old
    // stamp-everything-unconditionally helper is what created stale-conf/
    // new-gen poisoned tiers.

    // MARK: - Config-churn idempotence gates ([ConfSync])
    //
    // Three gates that make every config write/reload path idempotent, so no
    // trigger topology (the 30 s tvOS refresh timer, the KVS external-change
    // observers — which fire for ANY key change, including media-index pokes
    // and echoes of our own writes — scene-active handlers, or the
    // per-operation ensureConfigLoaded in DirectRcloneInterface) can feed
    // back into sustained churn:
    //   1. updateConfig(nil) reconcile fast-path: no-ops on tier GENERATIONS
    //      alone (no Keychain conf read, no scrypt init, no tier writes) when
    //      nothing moved since the last completed full pass.
    //   2. updateConfig write-skip: even when a pass runs, byte-identical
    //      content is never rewritten. The conf-encryption password's
    //      presence is part of the identity, so a newly arrived password
    //      still forces the encrypt-on-disk pass.
    //   3. reloadConfigFromDisk: the Go library is never re-pointed at a
    //      config whose bytes it already loaded.
    // The Apple TV device log showed the absence of these gates as a ~1 Hz
    // write→keychain→scrypt→Go-parse cycle sustained for hours (5,802
    // occurrences in one evening).

    /// In-process broadcast that the persisted rclone config actually changed
    /// (content or conf-encryption state). DirectRcloneInterface observes the
    /// same name (string-matched there to avoid cross-target coupling) and
    /// invalidates its per-process loaded-config cache immediately, so the
    /// gates never serve a stale config after a real change.
    public static let configDidChangeNotification = Notification.Name("EnterSpaceRcloneConfigDidChange")

    private struct ConfSyncGate {
        /// Tier generations observed at (or written by) the last completed
        /// full persist pass.
        var lastKVSGen: Int64 = -1
        var lastDiskGen: Int64 = -1
        /// SHA-256 of the sanitized conf last persisted to all tiers, plus
        /// whether the conf-encryption password was present at that time.
        var lastPersistedHash: String?
        var lastPassPresent = false
        /// Gates 1 and 2 only ever skip after at least one successful full
        /// persist in this process (setup() provides it at launch).
        var hasCompletedFullPass = false
        /// SHA-256 of the on-disk bytes last pointed into the Go library by
        /// reloadConfigFromDisk (gate 3).
        var lastGoLoadedHash: String?
        /// Trigger label set by the call site right before a reload pass —
        /// names the trigger in the [ConfSync] reload line.
        var pendingTrigger: String?
        #if os(tvOS)
        /// Remotes whose delete is under way: gone from rclone's memory but
        /// not yet written, so no stored copy may bring them back.
        var tvPendingDeletes: Set<String> = []
        #endif
        /// Skip bookkeeping for the periodic summary line.
        var skipsSinceSummary = 0
        var lastSummaryAt = Date()
        var lastReloadLogAt = Date.distantPast
    }
    private let confSyncGate = OSAllocatedUnfairLock<ConfSyncGate>(initialState: .init())

    /// Label the trigger for the next updateConfig pass (shows up as
    /// `reason=` in the `[ConfSync] reload` line). Call right before
    /// RcloneManager.reloadConfig().
    public func noteConfigReloadTrigger(_ name: String) {
        confSyncGate.withLock { $0.pendingTrigger = name }
    }

    static func confSHA256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// True when a conf-encryption password is available. Its presence is
    /// part of the persisted-config identity: arrival must force a full
    /// updateConfig pass so the on-disk copy flips to RCLONE_ENCRYPT_V0:.
    /// Costs Keychain reads — only call on the SLOW path (never per tick).
    private func confPasswordPresent() -> Bool {
        guard !useFP else { return false }
        return RcloneConfPasswordManager.password?.isEmpty == false
    }

    /// Count a skipped (idempotent) pass and emit a periodic summary so the
    /// device log PROVES the gates are doing the skipping.
    private func recordConfSyncSkip() {
        let summary: String? = confSyncGate.withLock { s in
            s.skipsSinceSummary += 1
            s.pendingTrigger = nil
            let elapsed = Date().timeIntervalSince(s.lastSummaryAt)
            guard s.skipsSinceSummary >= 500 || (s.skipsSinceSummary >= 10 && elapsed >= 300) else { return nil }
            let line = "[ConfSync] gates: skipped \(s.skipsSinceSummary) redundant config pass(es) in \(Int(elapsed))s"
            s.skipsSinceSummary = 0
            s.lastSummaryAt = Date()
            return line
        }
        if let summary {
            print(summary)
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").notice("\(LogRedaction.text(summary), privacy: .public)")
        }
    }

    /// The ONE rate-limited line proving an actual reload/persist happened,
    /// and why. Acceptance bar for the tvOS loop fix: <5 of these in 10
    /// minutes of idle.
    private func logConfSyncReload(reason: String, detail: String) {
        let now = Date()
        let allowed = confSyncGate.withLock { s -> Bool in
            guard now.timeIntervalSince(s.lastReloadLogAt) >= 1 else { return false }
            s.lastReloadLogAt = now
            return true
        }
        guard allowed else { return }
        let line = "[ConfSync] reload reason=\(reason) \(detail)"
        print(line)
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").notice("\(LogRedaction.text(line), privacy: .public)")
    }

    /// Pure, unit-testable conflict resolution for the synced rclone config.
    enum ConfigReconcile {
        struct Candidate {
            let conf: String
            let generation: Int64
            /// Higher wins a same-generation tie (KVS > Keychain > on-disk).
            let priority: Int
            /// Tier name for adoption logging ("kvs" / "keychain" / "disk").
            var label: String = ""
            /// This tier's view of which remotes are deleted vs live.
            var tombstones: Tombstones = [:]
        }

        /// LAST-WRITER-WINS presence record for ONE remote name.
        ///
        /// Deletion used to be modelled as ABSENCE, and `resolve` unions
        /// sections — so the union could only be safe if the deleting copy was
        /// the sole highest generation. It isn't: `writeGeneration` is
        /// `currentMaxConfigGeneration() + 1` computed from LOCALLY VISIBLE
        /// tiers, so two devices editing before iCloud syncs both land on N+1,
        /// tie, and union each other's deleted remotes straight back. Legacy
        /// generation-0 chains union unconditionally, forever.
        ///
        /// So presence is now stated, not inferred. Every intentional write
        /// records, per remote name, whether that write had it (`deleted =
        /// false`) or dropped it (`deleted = true`), stamped with the write's
        /// generation. Merging takes the newest statement per name.
        ///
        /// `deleted = false` entries are not noise — they are the CLEARED-SET.
        /// Without them a re-added remote would be re-killed by its own stale
        /// tombstone sitting in a tier that hasn't been rewritten yet. (This is
        /// exactly the trap the same fix hit in Haven; see the removal-LWW
        /// work there.)
        struct Presence: Codable, Equatable {
            var deleted: Bool
            var generation: Int64

            enum CodingKeys: String, CodingKey {
                // Short keys: this rides in an iCloud KVS value alongside a
                // 25KB config, and KVS is space-limited.
                case deleted = "d"
                case generation = "g"
            }
        }

        typealias Tombstones = [String: Presence]

        /// Merge tier tombstone maps, newest statement per name wins.
        /// A tie prefers `deleted` — a delete that raced an unrelated edit at
        /// the same generation should still stick, since the alternative is
        /// the resurrection this whole mechanism exists to stop.
        static func mergeTombstones(_ maps: [Tombstones]) -> Tombstones {
            var merged: Tombstones = [:]
            for map in maps {
                for (name, entry) in map {
                    guard let existing = merged[name] else { merged[name] = entry; continue }
                    if entry.generation > existing.generation {
                        merged[name] = entry
                    } else if entry.generation == existing.generation, entry.deleted {
                        merged[name] = entry
                    }
                }
            }
            return merged
        }

        /// The tombstone map an intentional write should persist: start from
        /// what's already known, then state this write's view of every name it
        /// added, kept, or dropped.
        ///
        /// Deletion is DIFFED here rather than declared by callers, so every
        /// path that can remove a remote — `RcloneManager.deleteRemote`, a
        /// hand-edit of the config in the code editor, a backup restore — gets
        /// tombstones without having to remember to.
        /// A write that drops MORE than this share of the known remotes is
        /// treated as a broken input, not an intent to delete.
        ///
        /// Most writes here are `config/dump` → `jsonToIni`, i.e. whatever the
        /// Go library currently holds in memory. If Go is ever partial (failed
        /// load, stale state, a dump that raced a reload), that subset used to
        /// be harmless — the old union merge quietly put the missing remotes
        /// back. Inferring deletions from a diff removes that accidental
        /// protection and turns a partial dump into a mass tombstoning that
        /// propagates to every device through iCloud KVS.
        ///
        /// Real deletions are one or two remotes at a time. Losing most of the
        /// config in a single write is a bug. The threshold buys back the old
        /// safety for the catastrophic case without blunting normal deletes.
        static let massDeletionShare = 0.5
        /// Below this many dropped remotes, never treat a write as suspicious —
        /// otherwise deleting 1 of 2 remotes would trip the share test.
        static let massDeletionFloor = 3

        static func tombstones(
            forWrite newConf: String,
            previousConf: String,
            existing: Tombstones,
            generation: Int64,
            authored: Set<String> = []
        ) -> Tombstones {
            var out = existing
            let newNames = Set(sections(newConf).map(\.name))
            let oldNames = Set(sections(previousConf).map(\.name))
            let dropped = oldNames.subtracting(newNames)

            // Present in this write → live at this generation. This CLEARS any
            // older tombstone (a re-add), which is the half that keeps a
            // resurrected-then-deleted-then-re-added remote from flip-flopping.
            //
            // …but ONLY when the write AUTHORED that name. Nearly every write
            // in this app is `config/dump` → `jsonToIni`, i.e. a round-trip of
            // whatever the Go library currently holds in memory, plus one
            // small edit. That dump routinely still contains a remote that was
            // deleted on ANOTHER device (or in another process) — and clearing
            // the tombstone from it stamped the corpse `live` at a brand-new
            // generation and pushed it back to every device through iCloud KVS.
            // That is the resurrection: absence stopped being the signal, but
            // incidental PRESENCE silently became one.
            //
            // So an unauthored write says NOTHING about such a name: it leaves
            // the existing deletion record exactly as it found it, generation
            // and all.
            //
            // Leaving the generation ALONE is the load-bearing half. It is
            // tempting to re-stamp the tombstone at this write's generation so
            // it "stays at the head of the chain", but that would be a lie —
            // this write is not evidence about the remote, it is a config dump
            // that happened to still contain it — and the lie suppresses real
            // work: if another device deliberately re-creates `gdrive` at
            // generation 7, a routine derived write here re-stamping
            // `deleted@7` ties that re-add and (ties prefer the delete) kills
            // it. Held at the generation the user actually deleted at, the
            // re-add is unambiguously the newer statement and wins.
            // `resolve` needs no help from the generation to apply the
            // deletion: it takes the newest STATEMENT per name, and a derived
            // write makes none.
            for name in newNames {
                if existing[name]?.deleted == true, !authored.contains(name) { continue }
                out[name] = Presence(deleted: false, generation: generation)
            }

            // Implausible drop ⇒ record NO deletions. The sections still
            // present are stated live above (harmless and true), and the
            // missing ones keep whatever the tiers already say — so the union
            // restores them exactly as it did before tombstones existed.
            if isMassDeletion(dropped: dropped.count, known: oldNames.count) {
                return out
            }

            // Was there, isn't now → deleted at this generation.
            for name in dropped {
                out[name] = Presence(deleted: true, generation: generation)
            }
            return out
        }

        /// The names in `conf` that carry an ACTIVE deletion record and were
        /// not deliberately authored by the write carrying them — i.e. corpses
        /// a stale `config/dump` dragged along. They must be stripped from the
        /// bytes we persist, not merely tombstoned: the working copy is what
        /// the Go library reloads and dumps again next time, so leaving them
        /// in place re-offers the same corpse on every subsequent write.
        static func staleRevivals(in conf: String,
                                  existing: Tombstones,
                                  authored: Set<String>) -> Set<String> {
            var out = Set<String>()
            for sec in sections(conf) where existing[sec.name]?.deleted == true {
                if !authored.contains(sec.name) { out.insert(sec.name) }
            }
            return out
        }

        /// `conf` with the named `[section]`s removed. Sections are re-joined
        /// exactly as `resolve` joins them, so a stripped config is
        /// byte-comparable with a reconciled one.
        static func removingSections(_ names: Set<String>, from conf: String) -> String {
            guard !names.isEmpty else { return conf }
            return sections(conf)
                .filter { !names.contains($0.name) }
                .map(\.body)
                .joined(separator: "\n")
        }

        /// `newConf` with any sections `previous` had put back, when the drop
        /// is implausible for a non-authored write.
        ///
        /// Observed 2026-10-31: a write dropped 20 of ~71 remotes (28%). That is
        /// under `massDeletionShare`, so it was recorded as 20 deliberate deletions
        /// and synced to every device. And the old answer to a tripped guard —
        /// "don't tombstone, the union will restore them" — was wrong even when it
        /// fired: the smaller config was still persisted at the newest generation,
        /// and `resolve` only unions the tiers at the TOP generation, so nothing
        /// was left to union with. The dropped remotes have to be kept in the
        /// bytes we write.
        ///
        /// Uses the adoption bar (`massAdoptionLossShare`), not the 0.5 write bar:
        /// real deletes through `config/dump` are one or two remotes at a time.
        /// Callers do not pass `.authored` text here — a hand edit or a backup
        /// restore may legitimately remove many.
        static func restoringImplausibleDrops(
            into newConf: String, from previous: String
        ) -> (conf: String, restored: Set<String>) {
            let newNames = Set(sections(newConf).map(\.name))
            let prior = sections(previous)
            let missing = prior.filter { !newNames.contains($0.name) }
            guard isUnexplainedMassLoss(dropped: missing.count, known: prior.count) else {
                return (newConf, [])
            }
            let head = newConf.hasSuffix("\n") ? newConf : newConf + "\n"
            let tail = missing.map(\.body).joined(separator: "\n")
            return (head + "\n" + tail, Set(missing.map(\.name)))
        }

        /// True when a write drops an implausible share of the known remotes.

        /// Names present in `old` that `new` does not carry, EXCLUDING the ones
        /// a tombstone says were deliberately deleted. Deliberate deletes are
        /// the point of the tombstone machinery and must not look like loss.
        static func unexplainedLosses(old: String, new: String,
                                      tombstones: Tombstones) -> Set<String> {
            let oldNames = Set(sections(old).map(\.name))
            let newNames = Set(sections(new).map(\.name))
            return oldNames.subtracting(newNames).filter { tombstones[$0]?.deleted != true }
        }

        /// Share of the working copy an ADOPTION may lose, unexplained, before
        /// it is refused. Much stricter than `massDeletionShare` (0.5), and
        /// deliberately so: a write is the user doing something, an adoption is
        /// one tier out-voting another. The 2026-08-05 incident dropped 19 of
        /// 72 — 26%, comfortably under the write-side bar, and every one of
        /// them a remote the user still used.
        ///
        /// Refusing is the safe direction. A tier that legitimately deleted
        /// remotes publishes its tombstones in the same tiers as its config, so
        /// real deletions arrive explained; what this bar stops is a tier that
        /// is merely OLD, and keeping the richer copy one more pass costs
        /// nothing, because a genuinely newer tier is still newer next pass.
        static let massAdoptionLossShare = 0.10

        /// True when adopting `new` over `old` would silently drop an
        /// implausible share of remotes that NOTHING accounts for.
        static func isUnexplainedMassLoss(dropped: Int, known: Int) -> Bool {
            guard known > 0, dropped >= massDeletionFloor else { return false }
            return Double(dropped) / Double(known) > massAdoptionLossShare
        }

        static func isMassDeletion(dropped: Int, known: Int) -> Bool {
            guard known > 0, dropped >= massDeletionFloor else { return false }
            return Double(dropped) / Double(known) > massDeletionShare
        }

        /// True when `conf` is an adoptable plaintext rclone INI: non-blank,
        /// not an `RCLONE_ENCRYPT_V0:` blob (the sync masters are plaintext
        /// by contract — an encrypted blob here is a copy we cannot read),
        /// and parses to at least one `[section]`. A tier that fails this
        /// must NEVER be adopted — and never contributes its generation to
        /// the race — so a copy we couldn't decrypt/parse can't be stamped
        /// as current and can't shrink the working config.
        static func isUsable(_ conf: String) -> Bool {
            let trimmed = conf.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            guard !trimmed.hasPrefix("RCLONE_ENCRYPT_V0:") else { return false }
            return !sections(conf).isEmpty
        }

        /// Parse an rclone INI into ordered (sectionName, sectionBody) pairs.
        static func sections(_ config: String) -> [(name: String, body: String)] {
            var result: [(String, String)] = []
            var name: String? = nil
            var lines: [String] = []
            for line in config.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("["), t.hasSuffix("]") {
                    if let n = name { result.append((n, lines.joined(separator: "\n"))) }
                    name = String(t.dropFirst().dropLast()); lines = [line]
                } else if name != nil { lines.append(line) }
            }
            if let n = name { result.append((n, lines.joined(separator: "\n"))) }
            return result.map { (name: $0.0, body: $0.1) }
        }

        /// Reconcile all sources. Returns the winning config + its generation
        /// (+ the labels of the tier(s) it came from, for logging), or nil when
        /// no source is usable (so an accidental blank/garbled source can never
        /// wipe a real config).
        ///
        /// Rules: ignore unusable candidates (blank, encrypted, unparseable);
        /// the highest GENERATION wins; among the sources sharing that winning
        /// generation (concurrent edits, or legacy generation 0) UNION their
        /// sections so a fresh add isn't dropped, higher priority winning a
        /// same-named section.
        ///
        /// Then SUBTRACT tombstoned names. The union alone cannot express a
        /// deletion — absence is indistinguishable from "this tier hasn't heard
        /// about it yet" — so a delete that ties another device's write on
        /// generation used to be unioned straight back. A remote is dropped
        /// when the NEWEST statement about it says deleted; a later re-add
        /// outranks its own tombstone (it is a newer statement) and survives.
        ///
        /// The drop deliberately does NOT also require the tombstone's
        /// generation to reach the winning config's: `mergeTombstones` has
        /// already settled delete-vs-re-add by generation, and re-checking the
        /// CONFIG's generation double-counted it — any tier whose conf ran
        /// ahead of the delete (an unrelated add on another device bumps the
        /// generation without touching the tombstone) walked straight past the
        /// guard and resurrected the remote.
        static func resolve(_ candidates: [Candidate]) -> (conf: String, generation: Int64, winners: [String])? {
            let usable = candidates.filter { isUsable($0.conf) }
            guard let maxGen = usable.map(\.generation).max() else { return nil }
            let top = usable.filter { $0.generation == maxGen }
                .sorted { $0.priority > $1.priority }
            // Tombstones from EVERY usable tier, not just the winning
            // generation: a tier that lost the race still knows what it
            // deleted, and that statement stays true.
            let graveyard = mergeTombstones(usable.map(\.tombstones))
            var seen = Set<String>()
            var bodies: [String] = []
            for cand in top {
                for sec in sections(cand.conf) where !seen.contains(sec.name) {
                    seen.insert(sec.name)
                    if graveyard[sec.name]?.deleted == true { continue }
                    bodies.append(sec.body)
                }
            }
            return (bodies.joined(separator: "\n"), maxGen, top.map(\.label))
        }
    }

    // MARK: - Tier reading, candidate policy, and adoption logging

    /// One tier of the synced config, as read for reconciliation.
    private struct ConfigTier {
        let label: String
        let conf: String
        let gen: Int64
        let priority: Int
        var tombstones: ConfigReconcile.Tombstones = [:]
    }

    /// Read the "disk" tier: the working copy + its generation, as a
    /// consistent (conf, gen) pair from the SAME location.
    ///
    /// tvOS one-time migration: while the relocated working copy
    /// (`Caches/rclone-working/rclone.conf`) doesn't exist yet, fall
    /// back to READING the legacy app-group-root file so an existing
    /// install's last-good config still competes in reconciliation. The
    /// legacy path is never written again on tvOS (the root is read-only on
    /// real hardware); absent/unreadable legacy files are harmless — the
    /// tier just reads empty.
    private func readDiskTier() -> (conf: String, gen: Int64) {
        let newConf: String = {
            guard let u = appGroupRootConfURL else { return "" }
            return (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        }()
        #if os(tvOS)
        if newConf.isEmpty, let legacy = RcloneWorkingConfig.legacyRootConfURL,
           let legacyConf = try? String(contentsOf: legacy, encoding: .utf8),
           !legacyConf.isEmpty {
            let legacyGen = parseGen(RcloneWorkingConfig.legacyRootGenURL
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) })
            return (legacyConf, legacyGen)
        }
        #endif
        return (newConf, appGroupRootConfGen())
    }

    /// Read all three synced tiers (KVS / Keychain / working-copy disk).
    private func readConfigTiers(_ kvs: NSUbiquitousKeyValueStore) -> [ConfigTier] {
        let kvsConf = kvs.string(forKey: Self.kvsConfKey) ?? ""
        let keychainConf = KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey) ?? ""
        let disk = readDiskTier()
        return [
            ConfigTier(label: "kvs", conf: kvsConf, gen: kvsConfGen(kvs), priority: 2,
                       tombstones: kvsTombstones(kvs)),
            ConfigTier(label: "keychain", conf: keychainConf, gen: keychainConfGen(), priority: 1,
                       tombstones: keychainTombstones()),
            ConfigTier(label: "disk", conf: disk.conf, gen: disk.gen, priority: 0,
                       tombstones: diskTombstones()),
        ]
    }

    /// Turn the raw tiers into reconcile candidates, applying per-platform
    /// trust policy.
    ///
    /// tvOS: Apple TV does not participate in iCloud Keychain, so the
    /// Keychain tier there is effectively DEVICE-LOCAL — it only ever holds
    /// this TV's own last adoption, never fresher cross-device state, and
    /// every local write stamps KVS in the same breath as the Keychain. It
    /// therefore can never legitimately be newer than a usable KVS copy —
    /// but it CAN carry a stale conf wearing a newer generation (the
    /// historic poison: generations were stamped even when the 25 KB conf
    /// write itself failed). Demote it to bootstrap-only: it participates
    /// ONLY while KVS has no usable config (fresh install before the first
    /// iCloud KVS sync, or iCloud signed out). This is what stops a stale
    /// TV keychain copy from beating the Mac's actively-synced config
    /// (the "didn't find section in config file" regression).
    private func reconcileCandidates(from tiers: [ConfigTier]) -> [ConfigReconcile.Candidate] {
        var tiers = tiers
        #if os(tvOS)
        let kvsUsable = tiers.contains { $0.label == "kvs" && ConfigReconcile.isUsable($0.conf) }
        if kvsUsable {
            tiers.removeAll { $0.label == "keychain" }
        }
        #endif
        return tiers.map {
            .init(conf: $0.conf, generation: $0.gen, priority: $0.priority,
                  label: $0.label, tombstones: $0.tombstones)
        }
    }

    /// Single greppable adoption log line: each tier's generation + parsed
    /// remote-section COUNT (section headers only — never contents/secrets),
    /// and which tier(s) won. `source` tags the adoption path.
    /// Example:
    ///   [ConfSync] source=reconcile adopt=kvs gen=42 remotes=17 | kvs(gen=42 remotes=17) keychain(gen=40 remotes=15 demoted) disk(gen=0 remotes=0 unusable)
    private func logConfigAdoption(source: String,
                                   tiers: [ConfigTier],
                                   candidates: [ConfigReconcile.Candidate],
                                   result: (conf: String, generation: Int64, winners: [String])?) {
        let candidateLabels = Set(candidates.map(\.label))
        let tierDesc = tiers.map { t -> String in
            var flags = ""
            if !ConfigReconcile.isUsable(t.conf) { flags += " unusable" }
            if !candidateLabels.contains(t.label) { flags += " demoted" }
            return "\(t.label)(gen=\(t.gen) remotes=\(countIniSections(t.conf))\(flags))"
        }.joined(separator: " ")
        let head: String
        if let result {
            head = "adopt=\(result.winners.joined(separator: "+")) gen=\(result.generation) remotes=\(countIniSections(result.conf))"
        } else {
            head = "adopt=none"
        }
        // Tombstone COUNT only — never the names, which are user-chosen and
        // can identify a service. This is the diagnostic for "a deleted remote
        // came back": a resurrect with buried=0 means the delete never recorded
        // a tombstone; with buried>0 it means resolve failed to apply one.
        let buried = ConfigReconcile.mergeTombstones(candidates.map(\.tombstones))
            .values.filter(\.deleted).count
        var line = "[ConfSync] source=\(source) \(head) buried=\(buried) | \(tierDesc)"
        // Once per launch, record WHERE the working copy resolves (directory
        // only — never contents) so device logs confirm the tvOS relocation
        // out of the read-only app-group root.
        if !Self.hasLoggedWorkingConfDir {
            Self.hasLoggedWorkingConfDir = true
            line += " workdir=\(RcloneWorkingConfig.directoryURL?.path ?? "unresolved")"
        }
        print(line)
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").notice("\(LogRedaction.text(line), privacy: .public)")
    }

    /// Who AUTHORED the config text handed to `updateConfig`, and therefore
    /// which remote names that text is allowed to state back into existence.
    ///
    /// This exists because presence in a config write is NOT evidence that the
    /// remote should exist. Almost every write here is `config/dump` →
    /// `jsonToIni` — a round-trip of rclone's in-memory config with one edit
    /// applied. That dump happily still contains a remote deleted on another
    /// device (or in another process, or before a reload the Go library
    /// skipped), and treating its presence as an assertion of existence is the
    /// bug that kept resurrecting deleted remotes: it cleared the tombstone
    /// and re-published the corpse at a fresh generation.
    ///
    /// Deletion still cannot be inferred from the intent — a `.derived` write
    /// that DROPS a remote tombstones it exactly as before. The intent only
    /// governs REVIVAL, so an unannotated call site can never suppress a
    /// legitimate new remote; the worst it can do is fail to revive a name the
    /// user previously deleted, and every path that can create a remote is
    /// annotated below.
    public enum ConfigWriteIntent {
        /// Round-tripped from rclone's in-memory config. May add names that
        /// were never deleted, may edit, may delete — but may NOT resurrect a
        /// name carrying an active deletion record.
        case derived
        /// The caller deliberately created / re-created exactly these remotes
        /// (`config/create`, a rename's new name, an alias the app just made).
        /// Their tombstones are cleared.
        case creating(Set<String>)
        /// The whole text is user-authored — the in-app rclone.conf editor, or
        /// a restore from a backup the user picked. Every section in it is an
        /// explicit statement of existence.
        case authored

        /// Names this write is entitled to state back into existence.
        func authoredNames(in conf: String) -> Set<String> {
            switch self {
            case .derived: return []
            case .creating(let names): return names
            case .authored: return Set(ConfigReconcile.sections(conf).map(\.name))
            }
        }
    }

    /// - Parameter force: bypass the ConfSync idempotence gates for this
    ///   pass (used when an out-of-band input changed that the gates can't
    ///   see — e.g. the conf-encryption password arriving via the tvOS
    ///   iCloud-Keychain poll, which must trigger the encrypt-on-disk step
    ///   even though the config text is unchanged).
    /// - Parameter intent: see `ConfigWriteIntent`. Defaults to the SAFE
    ///   value: a write that may not resurrect deleted remotes.
    /// - Parameter deletingRemote: the remote a delete is removing. tvOS
    ///   accepts a write with no remotes only when this was the last one.
    @discardableResult
    public func updateConfig(_ config: String? = nil,
                             force: Bool = false,
                             intent: ConfigWriteIntent = .derived,
                             deletingRemote: String? = nil) -> Bool {
        // SCREENSHOT MODE: never persist ANYTHING. The demo dataset flows
        // through the RC interception, so any updateConfig call here would be
        // writing fictional config into the user's REAL sync chain. Keychain
        // writes were already gated inside KeychainManager, but the KVS and
        // on-disk writes below were not — that gap once leaked the demo config
        // into iCloud KVS and wiped real remotes from the UI. Hard stop.
        if EnterSpaceScreenshotMode.isActive {
            fputs("[UpdateConfig] 📸 Screenshot mode — refusing to write config\n", stderr)
            return false
        }
        fputs("[UpdateConfig] Called with config=\(config == nil ? "nil" : "\(config!.count) chars")\n", stderr)
        // A reconcile pass (nil config) with the daemon silent would read the KVS
        // tier as empty and could adopt or re-stamp from what is left. Skip the
        // pass and keep the working copy on every thread, because the RC server
        // waits for this at launch: nothing is written anywhere, the server comes
        // up on what is on disk, and the recovery event reconciles.
        //
        // An intentional write is different and still waits: its generation has to
        // beat the one in KVS, or peers would discard the user's edit. Hence
        // `authoritative` throughout this path.
        if config == nil, ICloudKVSGate.daemonIsSilent {
            fputs("[UpdateConfig] iCloud KVS daemon not answering — skipping this reconcile pass\n", stderr)
            return false
        }
        // Check for crash loop before proceeding with config update
        if checkForCrashLoop() {
            fputs("[UpdateConfig] 🚨 Skipping due to crash recovery!\n", stderr)
            print("🚨 Skipping rclone.conf update due to crash recovery")
            return false
        }

        // Determine the config to persist AND the generation to stamp it with.
        //  • EXPLICIT config (config != nil) = an intentional add/edit/delete:
        //    stamp a FRESH generation above everything currently synced, so a
        //    deletion wins reconciliation everywhere despite having fewer remotes.
        //  • nil config = "reconcile what's already synced": pick the newest
        //    generation across KVS / Keychain / on-disk-root and propagate it.
        var conf = config
        let writeGeneration: Int64
        // tvOS reconcile-only guard: when this run merely re-adopted a
        // bootstrap tier because KVS had nothing usable yet, do NOT write the
        // result into KVS. Seeding iCloud KVS from a TV-local copy rides
        // last-writer-wins over the Mac's real config the moment iCloud
        // merges — exactly how a stale TV keychain copy once clobbered the
        // actively-synced config. Intentional writes (config != nil) always
        // propagate.
        #if os(tvOS)
        var mayWriteKVS = true
        #endif
        // KVS/disk generations observed by this pass (recorded into the gate
        // after a successful persist so gate 1 can no-op the next pass).
        var observedKVSGen: Int64 = -1
        var observedDiskGen: Int64 = -1
        // Presence records to persist with this write. For an intentional
        // write we diff it against what's currently reconciled, so any remote
        // it drops gets an explicit tombstone (and any it carries clears one).
        // A reconcile pass just re-persists the merged view.
        var writeTombstones = mergedTombstones()
        if var newConf = config {
            writeGeneration = currentMaxConfigGeneration() + 1
            // The baseline to diff against is the config as currently
            // reconciled — NOT the Go library's in-memory copy, which
            // `reloadConfigFromDisk`'s skip gate can leave a version behind
            // (that staleness is half of why deleted remotes came back:
            // `deleteRemote` dumps Go's view, subtracts one remote, and
            // re-stamps that superset as newest).
            let kvsNow = ICloudKVSGate.authoritative
            let previous = ConfigReconcile.resolve(
                reconcileCandidates(from: readConfigTiers(kvsNow))
            )?.conf ?? ""
            if ConfigReconcile.isUsable(newConf) {
                // Strip corpses BEFORE anything else looks at this text. A
                // section the write did not author, but which carries an
                // active deletion record, is a stale carry-over from the Go
                // dump — not an intent to re-create. Persisting it would put
                // it straight back into the working copy the Go library
                // reloads (and dumps again on the next write), so the
                // resurrection would survive even with the tombstone intact.
                // Encrypted / unparseable text never reaches here (isUsable),
                // so this never section-surgeries an RCLONE_ENCRYPT_V0: blob.
                let authored = intent.authoredNames(in: newConf)
                let stale = ConfigReconcile.staleRevivals(
                    in: newConf, existing: writeTombstones, authored: authored
                )
                if !stale.isEmpty {
                    newConf = ConfigReconcile.removingSections(stale, from: newConf)
                    conf = newConf
                    // COUNT only — remote names are user-chosen and can
                    // identify a service.
                    fputs("""
                        [ConfSync] dropped \(stale.count) deleted remote(s) a non-authoring \
                        write tried to resurrect (stale rclone in-memory dump)\n
                        """, stderr)
                }
                // A derived write that drops a big slice of the config is a
                // stale or partial rclone in-memory view (a device restored
                // from an iCloud backup, a reload that raced), not a user
                // deleting twenty remotes. Keep the dropped sections; a hand
                // edit or backup restore (`.authored`) may remove many.
                if case .authored = intent {} else {
                    let kept = ConfigReconcile.restoringImplausibleDrops(into: newConf, from: previous)
                    if !kept.restored.isEmpty {
                        newConf = kept.conf
                        conf = newConf
                        let note = "[ConfSync] ⚠️ write would drop \(kept.restored.count) of "
                            + "\(ConfigReconcile.sections(previous).count) remotes — treating it as a "
                            + "stale/partial config and keeping them."
                        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync")
                            .fault("\(LogRedaction.text(note), privacy: .public)")
                        fputs(note + "\n", stderr)
                    }
                }
                writeTombstones = ConfigReconcile.tombstones(
                    forWrite: newConf, previousConf: previous,
                    existing: writeTombstones, generation: writeGeneration,
                    authored: authored
                )
                let oldNames = Set(ConfigReconcile.sections(previous).map(\.name))
                let newNames = Set(ConfigReconcile.sections(newConf).map(\.name))
                let gone = oldNames.subtracting(newNames).count
                if ConfigReconcile.isMassDeletion(dropped: gone, known: oldNames.count) {
                    // Loud: this is the case where a partial config/dump would
                    // otherwise have wiped remotes on every device. Silence
                    // here would make the skip indistinguishable from working.
                    fputs("""
                        [ConfSync] ⚠️ write drops \(gone)/\(oldNames.count) remotes — \
                        refusing to tombstone (treating as a partial/broken config, \
                        not an intent to delete). Remotes will be restored by the union.\n
                        """, stderr)
                } else if gone > 0 {
                    fputs("[ConfSync] tombstoning \(gone) removed remote(s) at gen \(writeGeneration)\n", stderr)
                }
            }
            #if os(tvOS)
            // A write with no remotes over a config that has some is a broken
            // rclone view, unless it is the delete of the last remote.
            let previousNames = Set(ConfigReconcile.sections(previous).map(\.name))
            if Self.tvRefusesWrite(newConf, previousNames: previousNames, deletingRemote: deletingRemote) {
                tvEvidenceLog("[ConfSync] refused a write with no remotes over \(previousNames.count) stored")
                return false
            }
            if ConfigReconcile.sections(newConf).isEmpty, let deletingRemote,
               previousNames.contains(deletingRemote) {
                writeTombstones[deletingRemote] = ConfigReconcile.Presence(
                    deleted: true, generation: writeGeneration)
            }
            #endif
            fputs("[UpdateConfig] Intentional write → stamping generation \(writeGeneration)\n", stderr)
        } else {
            let keyValueStore = ICloudKVSGate.authoritative
            keyValueStore.synchronize()

            // GATE 1 — reconcile fast-path: when neither the KVS nor the
            // disk generation moved since the last completed full pass,
            // nothing new can have synced in — skip the pass outright. This
            // costs one in-memory KVS read + one tiny sidecar-file read; no
            // Keychain, no tier writes, no reload. (The Keychain tier isn't
            // gen-checked here: on tvOS it's demoted whenever KVS is usable,
            // and on iOS/macOS any cross-device change lands in KVS in the
            // same breath as the Keychain — see the persist block.) Guarded
            // to stamped configs (gen > 0) so a legacy all-generation-0 sync
            // chain, whose content can change without moving a generation,
            // never gets stuck behind the gate.
            let kvsGenNow = kvsConfGen(keyValueStore)
            let diskGenNow = appGroupRootConfGen()
            observedKVSGen = kvsGenNow
            observedDiskGen = diskGenNow
            if !force, kvsGenNow > 0 || diskGenNow > 0 {
                let unchanged = confSyncGate.withLock { s in
                    s.hasCompletedFullPass && s.lastKVSGen == kvsGenNow && s.lastDiskGen == diskGenNow
                }
                if unchanged {
                    recordConfSyncSkip()
                    return false
                }
            }

            let tiers = readConfigTiers(keyValueStore)
            let candidates = reconcileCandidates(from: tiers)
            #if os(tvOS)
            mayWriteKVS = tiers.contains { $0.label == "kvs" && ConfigReconcile.isUsable($0.conf) }
            #endif

            if let resolved = ConfigReconcile.resolve(candidates) {
                logConfigAdoption(source: "reconcile", tiers: tiers, candidates: candidates, result: resolved)
                // Same guard as `materializeWorkingConfig`: a reconcile that
                // silently drops remotes nobody deleted is a stale tier
                // winning, not a decision the user made. Refuse it and keep
                // what is already on disk — the next pass reconciles again,
                // and a tier that is genuinely newer will still be newer then.
                let current = readDiskTier().conf
                let unexplained = ConfigReconcile.unexplainedLosses(
                    old: current, new: resolved.conf,
                    tombstones: ConfigReconcile.mergeTombstones(candidates.map(\.tombstones)))
                if ConfigReconcile.isUnexplainedMassLoss(dropped: unexplained.count,
                                                         known: countIniSections(current)) {
                    let refusal = "[ConfSync] REFUSED reconcile gen \(resolved.generation): drops "
                        + "\(unexplained.count) of \(countIniSections(current)) remotes with no "
                        + "tombstone — \(unexplained.sorted().joined(separator: ", ")). "
                        + "Keeping the working copy."
                    os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync")
                        .fault("\(LogRedaction.text(refusal), privacy: .public)")
                    fputs(refusal + "\n", stderr)
                    conf = current
                    writeGeneration = currentMaxConfigGeneration()
                } else {
                conf = resolved.conf
                writeGeneration = resolved.generation
                fputs("[UpdateConfig] Reconciled synced config → gen \(resolved.generation), \(self.countIniSections(resolved.conf)) remotes\n", stderr)
                }
            } else {
                logConfigAdoption(source: "reconcile", tiers: tiers, candidates: candidates, result: nil)
                writeGeneration = currentMaxConfigGeneration()
                fputs("[UpdateConfig] No config in any synced source\n", stderr)
            }
        }

        if let conf = conf {
            print("Using synced rclone.conf")
            do {
                // Record successful startup since we're about to use the config
                recordSuccessfulStartup()

                // Filter to ASCII
                let sanitizedConf = conf.filter { $0.isASCII }

                // GATE 2 — identical-content write-skip: when the exact same
                // sanitized bytes (and the same conf-encryption state) were
                // already persisted by this process and the on-disk copies
                // are still present, there is nothing to do. Without this,
                // every timer/observer pass rewrote the Keychain item, the
                // iCloud KVS value, and both on-disk copies with unchanged
                // content — the write half of the tvOS feedback loop.
                let confHash = Self.confSHA256(sanitizedConf)
                let passPresent = confPasswordPresent()
                if !force {
                    let identical = confSyncGate.withLock { s in
                        s.hasCompletedFullPass
                            && s.lastPersistedHash == confHash
                            && s.lastPassPresent == passPresent
                    }
                    let filesIntact = FileManager.default.fileExists(atPath: configPath.path)
                        && (appGroupRootConfURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? true)
                    if identical && filesIntact {
                        // Adopt the generations this pass observed so gate 1
                        // catches the next pass before any tier read.
                        let kvsGenSeen = observedKVSGen
                        let diskGenSeen = observedDiskGen
                        confSyncGate.withLock { s in
                            if kvsGenSeen >= 0 { s.lastKVSGen = kvsGenSeen }
                            if diskGenSeen >= 0 { s.lastDiskGen = diskGenSeen }
                        }
                        recordConfSyncSkip()
                        // Explicit writes report success (the content IS
                        // persisted); reconcile passes report "no change" so
                        // RcloneManager.reloadConfig skips the Go reload.
                        return config != nil
                    }
                }

                // Persist per tier, stamping each tier's generation ONLY after
                // that tier's conf write succeeded — and always conf first,
                // generation second. Stamping unconditionally (the old
                // writeConfigGeneration) is how a tier ended up wearing a
                // newer generation than the conf it actually held: the 25 KB
                // keychain conf write can fail while the tiny .gen item write
                // succeeds, and that poisoned pair then WINS reconciliation
                // with stale content — remotes that exist on other devices
                // vanish here. (Conf-newer-than-gen, the crash-window
                // leftover of the new ordering, is harmless: that tier merely
                // loses races it could have won.)
                let tombstonesJSON = encodeTombstones(writeTombstones)
                let keychainWrote = KeychainManager.shared.setString(sanitizedConf, forKey: KeychainManager.rcloneConfigKey)
                if keychainWrote {
                    KeychainManager.shared.setString(String(writeGeneration), forKey: keychainConfGenKey)
                    if let tombstonesJSON {
                        KeychainManager.shared.setString(tombstonesJSON, forKey: keychainConfTombstonesKey)
                    }
                } else {
                    print("[ConfSync] ⚠️ keychain conf write FAILED — keychain generation left unstamped")
                }

                // Also write to iCloud KVS so tvOS can read it
                // (iCloud Keychain sync for large items can be slow / absent)
                let kvs = ICloudKVSGate.authoritative
                #if os(tvOS)
                if mayWriteKVS {
                    kvs.set(sanitizedConf, forKey: Self.kvsConfKey)
                    kvs.set(String(writeGeneration), forKey: Self.kvsConfGenKey)
                    if let tombstonesJSON { kvs.set(tombstonesJSON, forKey: Self.kvsConfTombstonesKey) }
                } else {
                    print("[ConfSync] bootstrap adoption — not seeding iCloud KVS from a device-local tier")
                }
                #else
                kvs.set(sanitizedConf, forKey: Self.kvsConfKey)
                kvs.set(String(writeGeneration), forKey: Self.kvsConfGenKey)
                if let tombstonesJSON { kvs.set(tombstonesJSON, forKey: Self.kvsConfTombstonesKey) }
                #endif

                // On-disk WORKING copy (the FPE's file + disk-rescue source;
                // relocated to Caches/rclone-working/ on tvOS where
                // the group root is read-only — see RcloneWorkingConfig):
                // conf first, generation sidecar only if the conf write
                // landed, so the disk tier can never become a stale copy
                // stamped as current. Kept in lockstep so it never becomes
                // the zombie that used to resurrect deleted remotes.
                var workingCopyWrote = false
                let workingCopyBefore = appGroupRootConfURL
                    .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                if let rootURL = appGroupRootConfURL {
                    do {
                        let previous = (try? String(contentsOf: rootURL, encoding: .utf8)) ?? ""
                        RcloneWorkingConfig.backupBeforeReplace(oldContent: previous, newContent: sanitizedConf)
                        try sanitizedConf.write(to: rootURL, atomically: true, encoding: .utf8)
                        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rootURL.path)
                        if let u = appGroupRootGenURL {
                            try? String(writeGeneration).write(to: u, atomically: true, encoding: .utf8)
                        }
                        if let u = RcloneWorkingConfig.tombstonesURL, let tombstonesJSON {
                            try? tombstonesJSON.write(to: u, atomically: true, encoding: .utf8)
                            try? FileManager.default.setAttributes(
                                [.posixPermissions: 0o600], ofItemAtPath: u.path
                            )
                        }
                        workingCopyWrote = true
                    } catch {
                        // Genuine failure — with the tvOS Caches relocation
                        // this should no longer fire on Apple TV hardware.
                        print("[ConfSync] working-copy conf write failed at \(rootURL.deletingLastPathComponent().path) (\(error.localizedDescription)) — disk generation left unstamped")
                    }
                }
                kvs.synchronize()

                // Keep what this write replaces when it drops remotes, so a
                // wrong drop can be undone from Storage (RcloneConfigHistory).
                if !self.useFP {
                    let before = (try? String(contentsOf: configPath, encoding: .utf8)) ?? ""
                    // Encrypted on disk: the plaintext working copy, as it was
                    // before this pass rewrote it, stands in.
                    RcloneConfigHistory.keepIfLosing(
                        previous: Rclone.ConfigReconcile.isUsable(before) ? before : workingCopyBefore,
                        replacement: sanitizedConf)
                }

                // Write to local file for rclone to use
                try sanitizedConf.write(to: configPath, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
                print("✅ Successfully wrote rclone.conf to disk")
                fputs("[UpdateConfig] Wrote \(sanitizedConf.count) chars, \(self.countIniSections(sanitizedConf)) remotes, gen \(writeGeneration) to disk\n", stderr)

                // If the user has a conf-encryption password configured,
                // immediately convert the just-written plaintext to the
                // RCLONE_ENCRYPT_V0: form. The Keychain/KVS sync layer is
                // text-only (it stores plaintext for cross-device propagation
                // through iCloud), so without this step every app launch
                // would round-trip back to plaintext on disk and the user's
                // "encryption is on" setting would silently do nothing.
                // Skip from FPE — only the main app should touch on-disk
                // crypto state. The load + encrypt run synchronously here
                // so the file is in the right shape before the RC server
                // boots and reads it.
                if !self.useFP,
                   let confPassword = RcloneConfPasswordManager.password,
                   !confPassword.isEmpty {
                    var setErr: NSError?
                    if !RcloneSetConfigPath(configPath.path, &setErr) {
                        print("⚠️ [conf-encryption] SetConfigPath failed: \(setErr?.localizedDescription ?? "unknown")")
                    } else {
                        var loadErr: NSError?
                        // Empty customEnvVars JSON — the file is plaintext
                        // right now so LoadConfig doesn't need the password.
                        // EncryptConfig below sets the key directly.
                        if !RcloneLoadConfig(configPath.path, NSTemporaryDirectory(), "", &loadErr) {
                            print("⚠️ [conf-encryption] LoadConfig failed: \(loadErr?.localizedDescription ?? "unknown")")
                        } else {
                            var encErr: NSError?
                            if RcloneEncryptConfig(confPassword, &encErr) {
                                print("🔒 [conf-encryption] Encrypted rclone.conf on disk after sync")
                            } else {
                                print("⚠️ [conf-encryption] EncryptConfig failed: \(encErr?.localizedDescription ?? "unknown")")
                            }
                        }
                    }
                }

                // Record what this full pass persisted so gates 1+2 can
                // no-op every subsequent identical pass, then broadcast the
                // change so DirectRcloneInterface drops its loaded-config
                // cache, and emit the (rate-limited) reload proof line.
                let persistedKVSGen: Int64
                #if os(tvOS)
                persistedKVSGen = mayWriteKVS ? writeGeneration : observedKVSGen
                #else
                persistedKVSGen = writeGeneration
                #endif
                // A failed working-copy write leaves the disk tier
                // unstamped — poison the cached gen so the next pass
                // retries instead of gen-skipping.
                let persistedDiskGen: Int64 = workingCopyWrote ? writeGeneration : -1
                let isExplicit = config != nil
                let reloadTrigger: String = confSyncGate.withLock { s in
                    s.lastPersistedHash = confHash
                    s.lastPassPresent = passPresent
                    s.lastKVSGen = persistedKVSGen
                    s.lastDiskGen = persistedDiskGen
                    s.hasCompletedFullPass = true
                    let t = s.pendingTrigger ?? (isExplicit ? "explicit-write" : "reconcile")
                    s.pendingTrigger = nil
                    return t
                }
                NotificationCenter.default.post(name: Self.configDidChangeNotification, object: nil)
                logConfSyncReload(reason: reloadTrigger,
                                  detail: "gen=\(writeGeneration) remotes=\(countIniSections(sanitizedConf)) chars=\(sanitizedConf.count)")
                return true
            } catch {
                print("❌ Error saving rclone.conf: \(error)")
                // Record crash if we fail to save config (might indicate corruption)
                recordCrash()
                return false
            }
        } else {
            print("⚠️ No config available to save")
            fputs("[UpdateConfig] ⚠️ No config available to save!\n", stderr)
            return false
        }
    }
    
    // Remote restrictions removed - all remotes are available on all platforms

    // MARK: - Periodic Health Checks

    /// Starts periodic health checks to ensure rclone server is responsive
    /// Runs every 30 seconds in a background task
    /// - Parameter domain: Optional NSFileProviderDomain for iOS File Provider Extension
    #if canImport(FileProvider)
    public func startPeriodicHealthChecks(domain: NSFileProviderDomain? = nil) {
        // Cancel any prior task first — this resets the watchdog cleanly even if the old
        // task was killed silently by the OS (avoids the stuck-bool problem)
        healthCheckTask?.cancel()

        let intervalNs: UInt64 = 60_000_000_000 // 60 seconds
        let intervalSec = intervalNs / 1_000_000_000
        print("🏥 Starting rclone watchdog (checks every \(intervalSec) seconds)")

        healthCheckTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.performHealthCheck(domain: domain)
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }

        #if os(macOS)
        setupSystemWakeObserver()
        #endif
    }
    #else
    public func startPeriodicHealthChecks() {
        // Cancel any prior task first — this resets the watchdog cleanly even if the old
        // task was killed silently by the OS (avoids the stuck-bool problem)
        healthCheckTask?.cancel()

        let intervalNs: UInt64 = 60_000_000_000 // 60 seconds
        let intervalSec = intervalNs / 1_000_000_000
        print("🏥 Starting rclone watchdog (checks every \(intervalSec) seconds)")

        healthCheckTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.performHealthCheck()
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }

        #if os(macOS)
        setupSystemWakeObserver()
        #endif
    }
    #endif

    #if os(macOS)
    /// Registers a one-time-setup observer that fires an immediate health check whenever
    /// the Mac wakes from sleep. rclone (a Go in-process library) commonly dies on wake,
    /// and the 15-second polling loop may not fire quickly enough after the system resumes.
    private func setupSystemWakeObserver() {
        // Remove any stale observer before adding a fresh one
        if let existing = systemWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(existing)
        }
        systemWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            print("☀️ System woke from sleep — running post-wake rclone health check")
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                // Give the Go runtime and network stack a moment to recover after wake
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let alive = await self.testRcloneConnectivity()
                if !alive {
                    // Retry once more after a longer delay — Go's goroutines may need
                    // extra time to resume after a long sleep
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    let retryAlive = await self.testRcloneConnectivity()
                    if !retryAlive {
                        // Respect cooldown to avoid cascading restarts
                        let timeSinceLast = Date().timeIntervalSince(self.lastRestartTime)
                        if timeSinceLast >= self.restartCooldown {
                            print("💔 Post-wake: rclone not responding after retry — restarting")
                            self.lastRestartTime = Date()
                            self.start()
                        } else {
                            print("⏳ Post-wake: rclone not responding but cooldown active (\(Int(self.restartCooldown - timeSinceLast))s remaining)")
                        }
                    } else {
                        print("💚 Post-wake: rclone recovered on retry")
                    }
                } else {
                    print("💚 Post-wake: rclone is responsive")
                }
            }
        }
        print("😴 Registered macOS sleep/wake observer for rclone watchdog")
    }
    #endif

    /// Performs a health check on the rclone server and attempts recovery if needed
    #if canImport(FileProvider)
    private func performHealthCheck(domain: NSFileProviderDomain?) async {
        #if os(iOS)
        // On iOS, check if we have any stuck sync operations
        if let domain = domain, let manager = NSFileProviderManager(for: domain) {
            if await testRcloneConnectivity() == false {
                let timeSinceLast = Date().timeIntervalSince(lastRestartTime)
                if timeSinceLast >= restartCooldown {
                    lastRestartTime = Date()
                    start()
                } else {
                    print("⏳ Health check: Rclone not responding but cooldown active (\(Int(restartCooldown - timeSinceLast))s remaining) — skipping restart")
                }
            }
            do {
                // Try to signal enumerators to check if sync is responsive
                try await manager.signalEnumerator(for: .workingSet)
                print("💚 Health check: Sync appears responsive")
            } catch {
                print("💔 Health check: Sync may be stuck, attempting recovery")
                // Force a refresh to try to unstuck sync
                SharedData.shouldRefresh = true
            }
        }
        #else
        // On macOS, just check if server is responsive and restart if needed
        healthCheckCount += 1
        if await testRcloneConnectivity() == false {
            let timeSinceLast = Date().timeIntervalSince(lastRestartTime)
            if timeSinceLast < restartCooldown {
                print("⏳ Health check: Rclone not responding but cooldown active (\(Int(restartCooldown - timeSinceLast))s remaining) — skipping restart")
            } else {
                print("💔 Health check: Rclone server not responding, attempting restart")
                lastRestartTime = Date()
                start()
            }
        } else if healthCheckCount % 20 == 0 {
            // Only log healthy status every ~5 minutes to reduce log noise
            print("💚 Health check #\(healthCheckCount): Rclone server is responsive")
        }
        #endif
    }
    #else
    private func performHealthCheck() async {
        healthCheckCount += 1
        // Just check if server is responsive and restart if needed
        if await testRcloneConnectivity() == false {
            let timeSinceLast = Date().timeIntervalSince(lastRestartTime)
            if timeSinceLast < restartCooldown {
                print("⏳ Health check: Rclone not responding but cooldown active (\(Int(restartCooldown - timeSinceLast))s remaining) — skipping restart")
            } else {
                print("💔 Health check: Rclone server not responding, attempting restart")
                lastRestartTime = Date()
                start()
            }
        } else {
            if DEBUG_MODE {
                // In debug mode, also query job/list during health checks to monitor active jobs
                Rclone.getInstance().request(queryString: "job/list", timeout: 5) { (response: String?, error) in
                    if let response = response {
                        print("🐛 [DEBUG] Health check — job/list: \(response)")
                    }
                }
            }
            if healthCheckCount % 20 == 0 {
                print("💚 Health check #\(healthCheckCount): Rclone server is responsive")
            }
        }
    }
    #endif

    /// Tests basic rclone server connectivity with a version check
    /// - Returns: True if server is reachable and responding, false otherwise
    public func testRcloneConnectivity() async -> Bool {
        struct RcloneVersion: Codable {
            let version: String?
        }

        return await withCheckedContinuation { continuation in
            // Test basic connectivity with a simple version check.
            // Use a 20s timeout — a 5s timeout causes false negatives when rclone is busy
            // processing large sync operations, which then triggers an unnecessary restart.
            Rclone.getInstance().request(queryString: "core/version", jsonData: nil, timeout: 20, decodeAs: RcloneVersion.self) { (result: RcloneVersion?, error) in
                if let error = error {
                    print("🔍 Rclone connectivity test failed: \(error)")
                    continuation.resume(returning: false)
                } else if let result = result {
                    // Log rclone version once per session
                    if !Rclone.hasLoggedRcloneVersion, let v = result.version {
                        Rclone.hasLoggedRcloneVersion = true
                        print("🔧 Rclone version: \(v)")
                    }
                    // Only log in DEBUG_MODE to reduce noise — healthy checks happen every 15s
                    if DEBUG_MODE {
                        print("🔍 Rclone server is responding (version: \(result.version ?? "unknown"))")
                    }
                    continuation.resume(returning: true)
                } else {
                    print("🔍 Rclone server returned empty response")
                    continuation.resume(returning: false)
                }
            }
        }
    }

    // MARK: - Port Finding

    /// Checks if a port is available for binding
    /// - Parameter port: The port number to check
    /// - Returns: True if port is available, false if in use
    private func isPortAvailable(_ port: UInt16) -> Bool {
        let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socketFD != -1 else { return false }

        defer { close(socketFD) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        return bindResult == 0
    }

    /// Finds 3 sequential available ports starting from a given port
    /// - Parameter startingPort: The port to start searching from (default: 10000)
    /// - Returns: A tuple of (httpPort, fpPort, httpsPort) or nil if not found
    private func findAvailablePortSequence(startingFrom startingPort: UInt16 = 10000) -> (http: UInt16, fp: UInt16, https: UInt16)? {
        let maxPort: UInt16 = 65535

        for basePort in stride(from: startingPort, to: maxPort - 2, by: 1) {
            let port1 = basePort
            let port2 = basePort + 1
            let port3 = basePort + 2

            // Check if all 3 sequential ports are available
            if isPortAvailable(port1) && isPortAvailable(port2) && isPortAvailable(port3) {
                print("✅ Found available port sequence: \(port1), \(port2), \(port3)")
                return (http: port1, fp: port2, https: port3)
            }
        }

        print("❌ Could not find 3 sequential available ports")
        return nil
    }

    // MARK: - Memory Monitoring

    /// Gets current memory usage in MB
    private func getCurrentMemoryUsage() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size)/4

        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_,
                         task_flavor_t(MACH_TASK_BASIC_INFO),
                         $0,
                         &count)
            }
        }

        if kerr == KERN_SUCCESS {
            let usedMemory = Double(info.resident_size) / 1024.0 / 1024.0 // Convert to MB
            return usedMemory
        }
        return 0
    }

    /// Starts periodic memory monitoring
    private func startMemoryMonitoring() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            // Cancel existing timer
            self.memoryMonitorTimer?.invalidate()

            // Check memory every 30 seconds
            self.memoryMonitorTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }

                let memoryUsage = self.getCurrentMemoryUsage()
                // Only log memory usage in DEBUG_MODE to avoid constant log spam every 30s
                if DEBUG_MODE {
                    print("📊 Memory usage: \(String(format: "%.2f", memoryUsage)) MB")
                }

                // Restart server if memory usage exceeds threshold —
                // but never more than one restart at a time, and never
                // more often than memoryRestartMinInterval. Without this
                // guard a sustained spike queued a new concurrent
                // start() every 30 s until the thread pool was exhausted
                // and the process aborted.
                self.memoryRestartLock.lock()
                let shouldRestart = Rclone.shouldRestartForMemory(
                    usageMB: memoryUsage,
                    thresholdMB: self.memoryThresholdMB,
                    restartInFlight: self.memoryRestartInFlight,
                    lastRestart: self.lastMemoryRestart
                )
                if shouldRestart {
                    self.memoryRestartInFlight = true
                    self.lastMemoryRestart = Date()
                }
                self.memoryRestartLock.unlock()

                if shouldRestart {
                    print("⚠️ Memory usage (\(String(format: "%.2f", memoryUsage)) MB) exceeds threshold (\(self.memoryThresholdMB) MB)")
                    print("🔄 Restarting rclone server to free memory...")

                    // Restart on background queue with utility QoS
                    DispatchQueue.global(qos: .utility).async {
                        self.start()
                        self.memoryRestartLock.lock()
                        self.memoryRestartInFlight = false
                        self.memoryRestartLock.unlock()
                    }
                }
            }
        }
    }

    /// Stops memory monitoring
    private func stopMemoryMonitoring() {
        DispatchQueue.main.async { [weak self] in
            self?.memoryMonitorTimer?.invalidate()
            self?.memoryMonitorTimer = nil
        }
    }

    /// Pauses memory monitoring when the app backgrounds on iOS with no active work.
    /// The rclone server stays alive but the 30-second timer stops firing,
    /// allowing iOS to keep the CPU idle and reducing battery drain.
    func pauseMemoryMonitoring() {
        stopMemoryMonitoring()
    }

    /// Resumes memory monitoring when the app returns to the foreground on iOS.
    func resumeMemoryMonitoring() {
        startMemoryMonitoring()
    }

    // MARK: - Server Startup

    func start(user: String = defaultUser, pass: String? = nil, cert: String = "", key: String = "", port: UInt16? = nil) {
        stop()
        setup()

        // Start memory monitoring
        startMemoryMonitoring()

        #if os(macOS)
        // On macOS, try to kill any process using port 9983 if startup fails
        let targetPort = port ?? httpPort
        var startupAttempts = 0
        let maxAttempts = 3

        while startupAttempts < maxAttempts {
            if attemptRcloneStartup(user: user, pass: pass, cert: cert, key: key, port: targetPort) {
                // Startup successful - sync port to iCloud for iOS app
                let keyValueStore = NSUbiquitousKeyValueStore.gatedDefault
                keyValueStore.set(Int(httpPort), forKey: "enter-space-macOS-httpPort")
                keyValueStore.synchronize()
                print("📡 Synced httpPort \(httpPort) to iCloud")
                // Notify listeners that the RC server is ready (e.g. ServeManager)
                fputs("[Rclone] RC server ready — posting rcloneServerReady\n", stderr)
                NotificationCenter.default.post(name: .rcloneServerReady, object: nil)
                return
            }

            startupAttempts += 1
            print("Rclone startup attempt \(startupAttempts) failed")

            if startupAttempts < maxAttempts {
                print("Killing process on port \(targetPort) and retrying...")
                killProcessOnPort(targetPort)
                // Wait a moment before retry
                Thread.sleep(forTimeInterval: 1.0)
            }
        }

        print("⚠️ Failed to start rclone with default ports after \(maxAttempts) attempts")
        print("🔍 Searching for available ports as fallback...")

        // Try to find alternative ports
        if let availablePorts = findAvailablePortSequence() {
            print("📡 Using fallback ports: HTTP=\(availablePorts.http), FP=\(availablePorts.fp), HTTPS=\(availablePorts.https)")

            // Update port configuration
            httpPort = availablePorts.http
            fileproviderPort = availablePorts.fp
            httpsPort = availablePorts.https

            // Sync the new port to iCloud for iOS app (macOS only)
            let keyValueStore = NSUbiquitousKeyValueStore.gatedDefault
            keyValueStore.set(Int(httpPort), forKey: "enter-space-macOS-httpPort")
            keyValueStore.synchronize()
            print("📡 Synced new httpPort \(httpPort) to iCloud")

            // Try one more time with the new ports
            if attemptRcloneStartup(user: user, pass: pass, cert: cert, key: key, port: availablePorts.http) {
                fputs("[Rclone] RC server ready (fallback ports) — posting rcloneServerReady\n", stderr)
                NotificationCenter.default.post(name: .rcloneServerReady, object: nil)
                return
            }
        }

        print("❌ Failed to start rclone even with fallback ports")
        #else
        // iOS - try default port first, then fallback
        if attemptRcloneStartup(user: user, pass: pass, cert: cert, key: key, port: port ?? httpPort) {
            fputs("[Rclone] RC server ready — posting rcloneServerReady\n", stderr)
            NotificationCenter.default.post(name: .rcloneServerReady, object: nil)
            return
        }

        print("⚠️ Failed to start rclone with default ports")
        print("🔍 Searching for available ports as fallback...")

        // Try to find alternative ports
        if let availablePorts = findAvailablePortSequence() {
            print("📡 Using fallback ports: HTTP=\(availablePorts.http), FP=\(availablePorts.fp), HTTPS=\(availablePorts.https)")

            // Update port configuration
            httpPort = availablePorts.http
            fileproviderPort = availablePorts.fp
            httpsPort = availablePorts.https

            // Try one more time with the new ports
            if attemptRcloneStartup(user: user, pass: pass, cert: cert, key: key, port: availablePorts.http) {
                fputs("[Rclone] RC server ready (fallback ports) — posting rcloneServerReady\n", stderr)
                NotificationCenter.default.post(name: .rcloneServerReady, object: nil)
                return
            }
        }

        print("❌ Failed to start rclone even with fallback ports")
        #endif
    }
    
    private func attemptRcloneStartup(user: String, pass: String?, cert: String, key: String, port: UInt16) -> Bool {
        var err: NSError?
        // Note: user/pass parameters are kept for API compatibility but not used
        // Authentication is handled via htpasswd file with sharedPassword

        // Always make sure a self-signed cert exists. The app's RC server is now
        // HTTPS-only (loopback by default, all-interfaces if the user enabled
        // external HTTPS) so every URLSession / WKWebView / MediaStream client
        // talks TLS to it. The trust delegate pins the SHA-256 of this cert,
        // which is the only thing that lets us drop the ATS exceptions.
        var certPath = cert
        var keyPath = key
        if let bootstrapped = RCCertificateBootstrap.ensureReady() {
            certPath = bootstrapped.certPath
            keyPath = bootstrapped.keyPath
        } else if let savedCertPath = SharedData.sslCertificatePath,
                  let savedKeyPath = SharedData.sslKeyPath,
                  FileManager.default.fileExists(atPath: savedCertPath),
                  FileManager.default.fileExists(atPath: savedKeyPath) {
            // Fallback: if bootstrap failed for some reason but a previously
            // generated cert exists on disk, use it.
            certPath = savedCertPath
            keyPath = savedKeyPath
        } else {
            print("⚠️ RC certificate bootstrap failed and no cached cert found — RC server will start in HTTP mode (insecure fallback)")
        }

        self.cert = certPath
        self.key = keyPath
        self.httpPort = port

        var tmpDir: String = getWritableTempDirectory()?.path ?? ""
        if !tmpDir.isEmpty {
            tmpDir = "\(tmpDir)/"
        }
        let memBuffSize: String = ""
        // When DEBUG_MODE is on, pass the rclone log file so the Go layer writes
        // its own DEBUG-level entries alongside the Swift app log.
        let logurl: String
        if DEBUG_MODE, let groupUrl = appGroupUrl {
            let rcloneLogURL = groupUrl.appendingPathComponent("rclone-debug.log")
            // Rotate a bloated log to rclone-debug.previous.log before rclone
            // opens it for this run (rclone holds it open, so launch is the
            // only safe point to roll it).
            rotateLogIfTooLarge(rcloneLogURL)
            let rcloneLogPath = rcloneLogURL.path
            // Ensure the file exists so rclone's isFileWritable check passes
            if !FileManager.default.fileExists(atPath: rcloneLogPath) {
                FileManager.default.createFile(atPath: rcloneLogPath, contents: nil)
            }
            logurl = rcloneLogPath
            print("🐛 [DEBUG_MODE] Rclone internal log file: \(rcloneLogPath)")
        } else {
            logurl = ""
        }
        // HTTPS-only RC binding. Every client (URLSession, WKWebView,
        // MediaStream, AVPlayer-via-resource-loader) speaks TLS to a
        // self-signed cert that the app pins by SHA-256. Dropping the
        // plaintext HTTP listener is what makes it possible to remove
        // the ATS exceptions for localhost.
        //
        // FPE is the one exception: it allocates its own port and uses
        // its own native (non-RC) Go entry points. We keep its bind
        // unchanged here.
        let haveTLS = !self.cert.isEmpty && !self.key.isEmpty
        var listenAddress = ""
        var listenHttpsAddress = ""

        // Signing in to the server reaches every remote, so while any is
        // locked it is not opened to the network and has no web accounts.
        #if os(tvOS)
        let storageIsLocked = false
        #else
        let storageIsLocked = ESLockdown.anyLocked || FreeAccess.isFree
        if !self.useFP { applyWebAccessPolicy() }
        #endif
        let externalEnabled = SharedData.enableExternalHTTPS && !self.useFP && !storageIsLocked
        let httpsBindHost = externalEnabled ? "0.0.0.0" : rcHostLocal

        if haveTLS {
            listenHttpsAddress = "\(httpsBindHost):\(httpsPort)"
            if self.useFP {
                listenAddress = "\(rcHostLocal):\(self.fileproviderPort)"
            }
        } else {
            // Cert bootstrap entirely failed — degraded fallback to HTTP only.
            let host = externalEnabled ? "0.0.0.0" : rcHostLocal
            listenAddress = "\(host):\(self.useFP ? self.fileproviderPort : httpPort)"
        }

        print("Starting rclone on \(listenAddress)")
        // When using htpasswd, pass empty user/pass to avoid conflicts
        // The htpasswd file handles all authentication
        print("🔐 Server auth: using htpasswd")
        // Restrict CORS to localhost only — prevents cross-origin attacks from external sites
        let allowOrigin = "http://localhost"
        var customEnvVars = KeychainManager.shared.getRcloneEnvironmentVariablesJSON()
        // In DEBUG_MODE, inject RCLONE_LOG_LEVEL=INFO into custom env vars.
        // ⚠️ Do NOT use DEBUG level — rclone's Go layer dumps backend configs at DEBUG
        //    which includes tokens, passwords, and API keys in plain text.
        //    INFO level still logs file checks, transfers, and errors which is sufficient
        //    for diagnosing sync stalls. Detailed diagnostics come from Swift-side logging.
        // Build up env var overrides
        var envDict: [String: String] = [:]
        if !customEnvVars.isEmpty,
           let data = customEnvVars.data(using: .utf8),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            envDict = existing
        }
        if DEBUG_MODE {
            envDict["RCLONE_LOG_LEVEL"] = "INFO"
            print("🐛 [DEBUG_MODE] Rclone log level set to INFO via custom env vars")
        }
        // Encrypted-conf support: if the user saved a password in the
        // settings UI, surface it to rclone via RCLONE_CONFIG_PASS so the
        // RC server can decrypt the conf at startup. The Go-side
        // scryptcache fork patch is what keeps the FPE under its 5 MB
        // jetsam cap by skipping the scrypt derive when a cached key is
        // available; the env var here only feeds the password string,
        // not the derived key, so the foreground app still pays the
        // first-run scrypt cost.
        if let confPassword = RcloneConfPasswordManager.password,
           !confPassword.isEmpty,
           envDict["RCLONE_CONFIG_PASS"] == nil {
            envDict["RCLONE_CONFIG_PASS"] = confPassword
        }
        #if os(macOS)
        if SharedData.reduceCPUUsage {
            let cpuCount = ProcessInfo.processInfo.processorCount
            let limitedCores = max(2, cpuCount / 2)
            envDict["GOMAXPROCS"] = "\(limitedCores)"
            print("⚡ Reduce CPU: GOMAXPROCS=\(limitedCores) (of \(cpuCount) cores)")
        }
        #endif
        // Clamp RCLONE_CHECKERS in the ENVIRONMENT, before rclone ever parses it.
        //
        // The `options/set` floor further down races with rclone's own env-var
        // config load: on 6.1.4 build 1021 it logged "Checkers>=4 applied" at
        // startup and Checkers was still 1 half an hour later, with 1,793
        // goroutines parked on fs/walk/walk.go:434 — the same pile-up this was
        // meant to prevent. The env var is the authoritative source, so fix it
        // here and leave the options/set as a belt-and-braces re-assert.
        // Always SET this, don't merely clamp a value that happens to be there.
        //
        // rclone STARTS at Checkers=1 and only reaches the floor once an
        // options/set lands, so there is a startup window — measured on build
        // 1023, which read Checkers=1 on one sample and Checkers=4 a few
        // minutes later — during which any listing that begins runs with a
        // capacity-1 walker channel. A walk started inside that window keeps
        // its channel capacity for its whole life, so the window is not
        // harmless. Worse, when the startup options/set fails outright (3 of 7
        // observed restarts, NSURLError -1004 because the RC was not yet
        // listening) nothing raises it at all for that run.
        //
        // Setting it in the environment closes the window: rclone comes up at
        // the floor instead of climbing to it. This is exactly why UseListR is
        // reliable — RCLONE_FAST_LIST is set unconditionally below, and it
        // holds even on runs where its options/set never logged success.
        // The enforcer in startRcloneOptionFloorEnforcer stays as the backstop.
        let existingCheckers = envDict["RCLONE_CHECKERS"].flatMap(Int.init)
        if existingCheckers == nil || existingCheckers! < Self.checkersFloor {
            envDict["RCLONE_CHECKERS"] = "\(Self.checkersFloor)"
            print("🧵 Checkers floor: RCLONE_CHECKERS=\(Self.checkersFloor) (was \(existingCheckers.map(String.init) ?? "unset"))")
        }

        // Default UseListR (--fast-list) ON.
        //
        // rclone takes the native server-side listing path only when
        // `UseListR` is set AND the backend implements ListR
        // (fs/march/march.go:135 for a sync, fs/walk/walk.go:73 for a
        // listing). UseListR defaulted to false here, so even backends that DO
        // implement ListR (12 of this user's 17 — B2, Drive, PCloud, E2,
        // Stronghold, …) were listing a directory at a time. Turning it on is
        // a real speed-up for those; backends without ListR (OneDrive,
        // Dropbox, Fortified, FORTRESS, DC Fileserver) are unaffected either
        // way and are handled by the capability gate on the caller side.
        //
        // CORRECTION: this used to claim that with UseListR off rclone "falls
        // back to listRwalk, the goroutine-per-directory walker behind the
        // 54 GB heap", and therefore that forcing it on was a safety
        // interlock. It is not. The false branch of both gates above is
        // `list.DirSortedFn` / `walkListDirSorted` — bounded, one directory at
        // a time. `listRwalk` is reached from fs/walk/walk.go:160, whose gate
        // is `doListR == nil || fi.HaveFilesFrom() || maxLevel >= 0 || …` and
        // never consults `ci.UseListR`. Forcing UseListR on does not prevent
        // it; only `backendSupportsListR` on the caller side does.
        //
        // So this floor is a performance DEFAULT for ad-hoc operations that
        // carry no per-job `_config`, and nothing more. A scheduled sync sends
        // its own UseListR both ways and is not overridden by it.
        //
        // Only a default — an explicit user RCLONE_FAST_LIST always wins.
        if envDict["RCLONE_FAST_LIST"] == nil {
            envDict["RCLONE_FAST_LIST"] = "true"
            print("📃 UseListR: defaulting RCLONE_FAST_LIST=true (skips fs/walk on ListR-capable backends)")
        }

        if let data = try? JSONSerialization.data(withJSONObject: envDict),
           let json = String(data: data, encoding: .utf8) {
            customEnvVars = json
        }
        Self.activateClientCertificateRoot()
        RcloneStartRC(listenAddress, allowOrigin, "", "", self.cert, self.key, listenHttpsAddress, "/", tmpDir, memBuffSize, logurl, self.useFP ? "[File Provider]" : "[Main App] ", htpasswd, customEnvVars, &err)

        if let error = err {
            print("Rclone startup failed: \(error.localizedDescription)")
            // A certificate and key that don't match stop the server for good:
            // make a fresh pair; the next attempt picks it up (ensureReady).
            if !self.useFP, RCCertificateBootstrap.replaceAfterTLSFailure(error.localizedDescription) {
                print("🔐 Replaced the RC certificate after rclone refused it — retrying")
            }
            return false
        }

        // Publish the port only now that the listener is up, so a failed attempt
        // (or the fallback search) never leaves a port nobody bound. The macOS
        // File Provider extension reads it to reach the RC.
        if !self.useFP {
            SharedData.rcHttpsPort = haveTLS ? httpsPort : nil
        }
        let scheme = !self.cert.isEmpty && !self.key.isEmpty ? "https" : "http"
        print("Rclone started successfully on \(scheme)://\(listenAddress)")

        // Self-heal: if the user has a conf-encryption password stored
        // but the on-disk rclone.conf is still plaintext, re-encrypt it
        // now. Covers upgrades from builds that stored the password
        // without ever calling RcloneEncryptConfig, and any other code
        // path that overwrites the file with plaintext while a password
        // is configured. Skip from FPE — only the main app should
        // mutate the on-disk conf.
        if !self.useFP,
           let confPassword = RcloneConfPasswordManager.password,
           !confPassword.isEmpty,
           let confURL = appGroupUrl?.appendingPathComponent("rclone.conf"),
           let header = try? Data(contentsOf: confURL).prefix(8 * 1024),
           !RcloneConfCrypto.isEncrypted(Data(header)) {
            var encErr: NSError?
            if RcloneEncryptConfig(confPassword, &encErr) {
                print("🔒 [conf-encryption] Self-heal: rclone.conf re-encrypted from plaintext")
            } else {
                print("⚠️ [conf-encryption] Self-heal failed: \(encErr?.localizedDescription ?? "unknown")")
            }
        }

        // Enforce a floor on Checkers regardless of how it was configured.
        //
        // `--checkers 1` is pathological, not merely slow. rclone's directory
        // walker (fs/walk) feeds jobs through `make(chan listJob, Checkers)`
        // consumed by `Checkers` workers, and every directory with children
        // spawns a goroutine that blocks writing into it. At Checkers=1 that is
        // a capacity-1 channel with a single consumer, so on a large tree the
        // blocked senders accumulate without bound — a live instance was found
        // with 31,454 goroutines parked on walk.go:434, each pinning a
        // directory listing, for a 54 GB Go heap.
        //
        // Users can set RCLONE_CHECKERS in Settings → Advanced, and a value of
        // 1 there is what produced that state, so this runs unconditionally
        // rather than only under the reduce-CPU branch below.
        startRcloneOptionFloorEnforcer()

        #if os(macOS)
        if SharedData.reduceCPUUsage {
            // Apply reduced concurrency via options/set RC call.
            // Note: per-sync requests in ScheduledSyncManager also set Transfers=2/Checkers=4
            // via _config overrides, which take precedence for those jobs. This global
            // setting covers ad-hoc RC operations outside the scheduled-sync path.
            //
            // Transfers throttles bandwidth/CPU and is safe to drop to 1;
            // Checkers must stay at or above `checkersFloor` (see above).
            let globalTransfers = 1
            let globalCheckers = max(2, Self.checkersFloor)
            let optionsJSON: [String: Any] = ["main": ["Transfers": globalTransfers, "Checkers": globalCheckers]]
            if let jsonData = try? JSONSerialization.data(withJSONObject: optionsJSON) {
                struct Empty: Decodable {}
                self.request(queryString: "options/set", jsonData: jsonData, timeout: 5, decodeAs: Empty.self) { (_, error) in
                    if let error = error {
                        print("⚡ Reduce CPU: failed to set options: \(error)")
                    } else {
                        print("⚡ Reduce CPU: global Transfers=\(globalTransfers), Checkers=\(globalCheckers) applied")
                    }
                }
            }
        }
        #endif

        if DEBUG_MODE {
            // Dump effective rclone options after startup for diagnosis
            print("🐛 [DEBUG_MODE] Querying options/get after rclone startup...")
            self.request(queryString: "options/get", timeout: 5) { (response: String?, error) in
                if let response = response {
                    print("🐛 [DEBUG_MODE] Rclone options/get (sanitized):\n\(sanitizeJsonStringForLogging(response))")
                } else if let error = error {
                    print("🐛 [DEBUG_MODE] Failed to query options/get: \(error)")
                }
            }
        }

        return true
    }
    
    #if os(macOS)
    private func killProcessOnPort(_ port: UInt16) {
        // The QA variant runs beside the real app and must never signal a
        // process it did not start — the holder of a contended port is most
        // likely the production Enter Space.
        if Self.isQAVariant {
            print("QA variant: not killing whatever holds port \(port)")
            return
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-ti:tcp:\(port)"]
        
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        
        do {
            try task.run()
            task.waitUntilExit()
            
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            
            if let pidString = output, !pidString.isEmpty, let pid = Int(pidString) {
                print("Found process \(pid) using port \(port), attempting to kill...")
                
                let killTask = Process()
                killTask.executableURL = URL(fileURLWithPath: "/bin/kill")
                killTask.arguments = ["-9", String(pid)]
                
                try killTask.run()
                killTask.waitUntilExit()
                
                if killTask.terminationStatus == 0 {
                    print("Successfully killed process \(pid)")
                } else {
                    print("Failed to kill process \(pid)")
                }
            } else {
                print("No process found using port \(port)")
            }
        } catch {
            print("Error finding/killing process on port \(port): \(error)")
        }
    }
    #endif
    
    func stop() {
        var err: NSError?
        RcloneStopRC(&err)
        // Never leave a stale port for the extension to dial.
        if !useFP { SharedData.rcHttpsPort = nil }
        if err != nil {
            print(err?.localizedDescription ?? "Unspecified error stopping server")
        }

        // Stop memory monitoring when server stops
        stopMemoryMonitoring()

        // Stop accessing all local bookmarks when rclone stops
        #if !FILE_PROVIDER_EXTENSION && !os(tvOS)
        BookmarkManager.shared.stopAccessingAllBookmarks()
        #endif
    }
    
    nonisolated struct ErrorResponse: Decodable, Sendable {
        let error: String
    }

    nonisolated struct Size: Decodable, Sendable {
        let bytes: Int64
        let count: Int
    }
}

/// Resolves the directory transfers stage files in. The File Provider domain's
/// temporary directory is asked for over a synchronous XPC call, so the answer is
/// kept: this runs on launch and from ~25 call sites, often on background tasks.
nonisolated final class WritableTempDirectoryResolver: @unchecked Sendable {
    static let shared = WritableTempDirectoryResolver {
        #if canImport(FileProvider)
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"), displayName: "Enter Space")
        return try NSFileProviderManager(for: domain)?.temporaryDirectoryURL()
        #else
        return nil
        #endif
    }

    private let domainProvider: @Sendable () throws -> URL?
    private let fallback: URL
    private let retryInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var cached: URL?
    private var lastMiss: Date?

    init(domainProvider: @escaping @Sendable () throws -> URL?,
         fallback: URL = FileManager.default.temporaryDirectory,
         retryInterval: TimeInterval = 30,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.domainProvider = domainProvider
        self.fallback = fallback
        self.retryInterval = retryInterval
        self.now = now
    }

    /// A domain that is unregistered, failing or unwritable is not asked again for
    /// `retryInterval`; callers get the app's own temporary directory meanwhile.
    func resolve() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        if let cached, cached.isWritableFolder() { return cached }
        cached = nil
        let missRecently = lastMiss.map { now().timeIntervalSince($0) < retryInterval } ?? false
        if !missRecently {
            do {
                if let url = try domainProvider(), url.isWritableFolder() {
                    cached = url
                    lastMiss = nil
                    return url
                }
            } catch {
                os.Logger(subsystem: "com.blainemiller.ReSpace", category: "extension").fault("[Temp Dir Error] \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            }
            lastMiss = now()
        }
        return fallback.isWritableFolder() ? fallback : nil
    }
}

nonisolated func getWritableTempDirectory() -> URL? {
    WritableTempDirectoryResolver.shared.resolve()
}

/// Cleans up old temporary files and progress files from the writable temp directory
/// Removes files older than 24 hours and all progress files
nonisolated func cleanupTempDirectory() {
    guard let tempDir = getWritableTempDirectory() else {
        print("⚠️ Could not get writable temp directory for cleanup")
        return
    }

    let fileManager = FileManager.default
    let now = Date()
    let maxAge: TimeInterval = 15 * 60 // 15 minutes (aggressive cleanup for temp files)

    guard let files = try? fileManager.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
        print("⚠️ Failed to list temp directory contents for cleanup")
        return
    }

    var cleanedCount = 0
    var cleanedSize: Int64 = 0

    for fileURL in files {
        // Always remove progress files
        if fileURL.lastPathComponent.hasPrefix(".download_progress_") || fileURL.lastPathComponent.hasPrefix(".upload_progress_") {
            if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
               let fileSize = attrs[.size] as? Int64 {
                cleanedSize += fileSize
            }
            try? fileManager.removeItem(at: fileURL)
            cleanedCount += 1
            continue
        }

        // Remove old temporary files and directories (older than 15 minutes)
        if let modificationDate = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            if now.timeIntervalSince(modificationDate) > maxAge {
                if let attrs = try? fileManager.attributesOfItem(atPath: fileURL.path),
                   let fileSize = attrs[.size] as? Int64 {
                    cleanedSize += fileSize
                }
                try? fileManager.removeItem(at: fileURL)
                cleanedCount += 1
            }
        }
    }

    if cleanedCount > 0 {
        let sizeString = ByteCountFormatter.string(fromByteCount: cleanedSize, countStyle: .file)
        print("🧹 Cleaned up \(cleanedCount) temp files/folders (\(sizeString))")
    }
}

// MARK: - Proper Temporary Storage Functions

/// Returns system temporary directory for short-lived preview files
/// These files are automatically cleaned up by the system
func getSystemTempDirectory() -> URL? {
    let tempDir = FileManager.default.temporaryDirectory
    if tempDir.isWritableFolder() {
        return tempDir
    }
    return nil
}

/// Creates a temporary directory for QuickLook preview files with automatic cleanup
/// Returns a subdirectory in the system temp directory for better organization
func getQuickLookTempDirectory() -> URL? {
    guard let systemTemp = getSystemTempDirectory() else {
        return nil
    }
    
    let quickLookDir = systemTemp.appendingPathComponent("EnterSpace_QuickLook", isDirectory: true)
    
    do {
        // Create directory if it doesn't exist
        if !FileManager.default.fileExists(atPath: quickLookDir.path) {
            try FileManager.default.createDirectory(at: quickLookDir, withIntermediateDirectories: true)
        }
        return quickLookDir
    } catch {
        print("❌ Failed to create QuickLook temp directory: \(error)")
        return systemTemp // Fallback to system temp
    }
}

/// Cleans up old QuickLook temporary files (older than 1 hour)
/// Call this periodically to prevent temp directory bloat
func cleanupOldQuickLookFiles() {
    guard let quickLookDir = getQuickLookTempDirectory() else { return }
    
    do {
        let files = try FileManager.default.contentsOfDirectory(at: quickLookDir, includingPropertiesForKeys: [.creationDateKey])
        let oneHourAgo = Date().addingTimeInterval(-3600) // 1 hour ago
        
        for file in files {
            let attributes = try file.resourceValues(forKeys: [.creationDateKey])
            if let creationDate = attributes.creationDate, creationDate < oneHourAgo {
                try FileManager.default.removeItem(at: file)
                print("🧹 Cleaned up old QuickLook file: \(file.lastPathComponent)")
            }
        }
    } catch {
        print("❌ Failed to cleanup old QuickLook files: \(error)")
    }
}


nonisolated struct Empty: Decodable, Sendable {
}

/// Response from an async rclone RC request (contains jobid)
nonisolated struct AsyncJobResponse: Decodable, Sendable {
    let jobid: Int
}

/// Response from job/status polling
nonisolated struct JobStatusResponse: Decodable, Sendable {
    let finished: Bool
    let success: Bool?
    let error: String?
    let id: Int?
    let duration: Double?
}

/// Response from core/stats — tracks transfer/delete progress
nonisolated struct RcloneStatsResponse: Decodable, Sendable {
    let deletes: Int
    let deletedDirs: Int
    let checks: Int
    let totalChecks: Int
    let transfers: Int
    let totalTransfers: Int
    let bytes: Int64
    let totalBytes: Int64
    let errors: Int

    enum CodingKeys: String, CodingKey {
        case deletes, deletedDirs, checks, totalChecks
        case transfers, totalTransfers, bytes, totalBytes, errors
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deletes = (try? c.decode(Int.self, forKey: .deletes)) ?? 0
        deletedDirs = (try? c.decode(Int.self, forKey: .deletedDirs)) ?? 0
        checks = (try? c.decode(Int.self, forKey: .checks)) ?? 0
        totalChecks = (try? c.decode(Int.self, forKey: .totalChecks)) ?? 0
        transfers = (try? c.decode(Int.self, forKey: .transfers)) ?? 0
        totalTransfers = (try? c.decode(Int.self, forKey: .totalTransfers)) ?? 0
        bytes = (try? c.decode(Int64.self, forKey: .bytes)) ?? 0
        totalBytes = (try? c.decode(Int64.self, forKey: .totalBytes)) ?? 0
        errors = (try? c.decode(Int.self, forKey: .errors)) ?? 0
    }
}

// MARK: - Certificate Trust Helper

// Re-enabled for the HTTPS-only RC migration. The earlier comment claiming
// URLSession can't be made to trust a self-signed cert was wrong — the
// authentication-challenge delegate path is the canonical pattern. With the
// pinned SHA-256 cert from RCCertificateBootstrap, the trust delegate accepts
// only OUR cert for OUR loopback hosts and rejects everything else, which is
// exactly the property we need to drop the ATS exceptions.

/// Helper utilities to make URLSession and WKWebView trust self-signed certificates
class CertificateTrustHelper {

    /// Check if a certificate should be trusted for a given host
    /// - Parameters:
    ///   - serverTrust: The server trust to evaluate
    ///   - host: The hostname being connected to
    /// - Returns: True if the certificate should be trusted
    nonisolated static func shouldTrustCertificate(serverTrust: SecTrust, forHost host: String) -> Bool {
        // Only trust our self-signed certificate for localhost connections
        // This ensures we don't accidentally trust other certificates
        guard host == "127.0.0.1" || host == "localhost" else {
            return false
        }

        // Get the certificate from server trust
        guard let certificateChain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
              let serverCertificate = certificateChain.first else {
            print("❌ Could not get server certificate")
            return false
        }

        // Get our stored certificate. `defaultsGroup` is nonisolated (the App
        // Group suite; standard defaults on tvOS) — the same store
        // `SharedData.sslCertificatePath` writes.
        let defaults: UserDefaults? = SharedData.defaultsGroup
        guard let ourCertPath = defaults?.string(forKey: "sslCertificatePath"),
              FileManager.default.fileExists(atPath: ourCertPath),
              let ourCertPEMData = try? Data(contentsOf: URL(fileURLWithPath: ourCertPath)) else {
            print("❌ Could not load our certificate")
            return false
        }

        // Parse our certificate from PEM format
        guard let ourCertificate = parseCertificateFromPEM(data: ourCertPEMData) else {
            print("❌ Could not parse our certificate")
            return false
        }

        // Compare certificates
        let serverCertData = SecCertificateCopyData(serverCertificate) as Data
        let ourCertData = SecCertificateCopyData(ourCertificate) as Data

        if serverCertData == ourCertData {
            print("✅ Server certificate matches our self-signed certificate")
            return true
        } else {
            print("⚠️ Server certificate does not match our self-signed certificate")
            return false
        }
    }

    /// Parse a certificate from PEM data
    nonisolated private static func parseCertificateFromPEM(data: Data) -> SecCertificate? {
        // Convert PEM to DER by removing headers and decoding base64
        guard let pemString = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Remove PEM headers and footers
        let lines = pemString.components(separatedBy: .newlines)
        let base64Lines = lines.filter { line in
            !line.hasPrefix("-----BEGIN") && !line.hasPrefix("-----END") && !line.isEmpty
        }
        let base64String = base64Lines.joined()

        // Decode base64 to get DER data
        guard let derData = Data(base64Encoded: base64String) else {
            print("❌ Failed to decode base64 certificate data")
            return nil
        }

        // Create certificate from DER data
        return SecCertificateCreateWithData(nil, derData as CFData)
    }

    /// Create a URLSession that trusts our self-signed certificate.
    ///
    /// Tuned for talking to the in-process rclone HTTPS server on
    /// 127.0.0.1:
    ///
    ///   - `httpMaximumConnectionsPerHost = 16` — default is 6, which
    ///     becomes a bottleneck when a tvOS file browser fan-fires
    ///     thumbnail GETs at the same time as user-driven RC requests.
    ///     Localhost has effectively unlimited TCP, so a larger window
    ///     just amortizes TLS handshakes across more parallel calls.
    ///
    ///   - `waitsForConnectivity = false` — defaults to true on iOS-y
    ///     platforms, but the loopback peer is always "online" and we
    ///     don't want a stalled HTTPS handshake to spin in the
    ///     wait-for-WiFi limbo state.
    ///
    ///   - `timeoutIntervalForResource` left at default (7 days) —
    ///     individual requests use shorter `URLRequest.timeoutInterval`
    ///     values where it matters.
    ///
    /// HTTP/2 is negotiated transparently via ALPN whenever the peer
    /// supports it (Go's `net/http` enables h2 by default on TLS
    /// listeners), giving us cheap request multiplexing on top.
    /// Alamofire server-trust evaluator that delegates to the SAME
    /// self-signed-cert pin the URLSession paths use. Without this the two
    /// `AF.` call sites (the string-response RC request and the multipart
    /// upload) evaluated trust with Alamofire's DEFAULT logic, rejected the
    /// loopback RC's self-signed cert (-1202 / -9807), and surfaced to the
    /// user as "Your device couldn't connect to the server" — most visibly
    /// breaking config/dump persistence after adding a remote.
    private final class PinnedTrustEvaluator: ServerTrustEvaluating {
        func evaluate(_ trust: SecTrust, forHost host: String) throws {
            guard CertificateTrustHelper.shouldTrustCertificate(serverTrust: trust, forHost: host) else {
                throw AFError.serverTrustEvaluationFailed(
                    reason: .trustEvaluationFailed(error: nil))
            }
        }
    }

    /// Shared Alamofire session pinned to the loopback RC's self-signed cert.
    /// ALL `AF.`-style calls in this file must go through this session.
    static let pinnedAFSession: Session = {
        let configuration = URLSessionConfiguration.af.default
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let trust = ServerTrustManager(
            allHostsMustBeEvaluated: false,
            evaluators: [
                "127.0.0.1": PinnedTrustEvaluator(),
                "localhost": PinnedTrustEvaluator(),
            ])
        return Session(configuration: configuration, serverTrustManager: trust)
    }()

    static func createTrustingURLSession() -> URLSession {
        let delegate = SelfSignedCertificateTrustDelegate()
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    /// Drop-in handler for a URLSession `didReceive challenge` callback.
    /// Custom `URLSessionDelegate` subclasses (DownloadProgressDelegate,
    /// MultiFileDownloadDelegate, ProgressTrackingDelegate, …) need their
    /// own `urlSession(_:didReceive:completionHandler:)` so HTTPS to the
    /// app's loopback RC works under strict ATS — but each one shouldn't
    /// re-implement the pin logic. Calling this from the delegate's
    /// challenge method makes every custom session honor the same pin
    /// the shared trust delegate uses.
    ///
    /// Returns true if the challenge was handled (i.e. completionHandler
    /// already invoked); false to let the caller fall through to default
    /// handling (typically `.performDefaultHandling`).
    @discardableResult
    static func handleServerTrustChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) -> Bool {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return false
        }
        let host = challenge.protectionSpace.host
        if shouldTrustCertificate(serverTrust: serverTrust, forHost: host) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return true
        }
        return false
    }

    /// Process-wide shared session for talking to the rclone RC server.
    /// Created lazily and reused so we don't pay the cost of spinning up a
    /// fresh `URLSession` (and a delegate-backed operation queue) on every
    /// call. Reset on cert rotation so any in-flight TLS sessions to the
    /// previous cert are dropped — see the `didRotateNotification` observer
    /// installed below.
    private static let _trustingSessionLock = NSLock()
    nonisolated(unsafe) private static var _cachedTrustingSession: URLSession?
    private static let _rotationObserver: NSObjectProtocol = {
        NotificationCenter.default.addObserver(
            forName: RCCertificateBootstrap.didRotateNotification,
            object: nil,
            queue: nil
        ) { _ in
            _trustingSessionLock.lock()
            defer { _trustingSessionLock.unlock() }
            _cachedTrustingSession?.invalidateAndCancel()
            _cachedTrustingSession = nil
        }
    }()

    /// The shared trusting session every RC client should use.
    static var sharedTrustingSession: URLSession {
        _trustingSessionLock.lock()
        defer { _trustingSessionLock.unlock() }
        // Touch the rotation observer so it's installed on first use.
        _ = _rotationObserver
        if let session = _cachedTrustingSession {
            return session
        }
        let session = createTrustingURLSession()
        _cachedTrustingSession = session
        return session
    }
}

/// URLSession delegate that trusts our self-signed certificate
class SelfSignedCertificateTrustDelegate: NSObject, URLSessionDelegate {

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Only handle server trust challenges
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host

        // Check if we should trust this certificate
        if CertificateTrustHelper.shouldTrustCertificate(serverTrust: serverTrust, forHost: host) {
            let credential = URLCredential(trust: serverTrust)
            completionHandler(.useCredential, credential)
        } else {
            // For other certificates, use default handling
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

// MARK: - RC Certificate Bootstrap
//
// Inlined here (rather than its own file) so it's guaranteed to be in every
// target Rclone.swift compiles into. Xcode 16's PBXFileSystemSynchronizedRoot-
// Group only refreshes the file list when the project is reopened, and CLI
// xcodebuild can't see new files that haven't been registered there yet.

public enum RCCertificateBootstrap {
    /// Roll the cert when it's older than this many days.
    public static let rotationDays = 30

    /// Posted on `NotificationCenter.default` after a fresh cert is installed.
    public static let didRotateNotification = Notification.Name("rcCertificateRotated")

    /// SHA-256 of the active cert's DER bytes — set on `ensureReady`, cleared
    /// on rotation. Trust delegates can query this for fast pin checks.
    @MainActor public private(set) static var pinnedSHA256: Data?

    private enum Keys {
        static let lastRotatedAt = "rcCertificate.lastRotatedAt"
    }

    @discardableResult
    public static func ensureReady() -> (certPath: String, keyPath: String)? {
        if let existing = currentValidCertificate() {
            cachePin(certPath: existing.certPath)
            return existing
        }
        return withRotationLock {
            // Another process (the Finder extension starts rclone too) may
            // have rotated while this one waited for the lock: use its pair.
            if let existing = currentValidCertificate() {
                cachePin(certPath: existing.certPath)
                return existing
            }
            return rotateLocked(reason: "no usable certificate found")
        }
    }

    /// Make a fresh certificate and key. Serialised across processes.
    @discardableResult
    public static func rotate(reason: String) -> (certPath: String, keyPath: String)? {
        withRotationLock { rotateLocked(reason: reason) }
    }

    /// The certificate and key don't match, by rclone's own check at
    /// startup ("tls: private key does not match public key"). Replaced once
    /// per process, so a pair that keeps failing for another reason can't
    /// rotate in a loop.
    public static func replaceAfterTLSFailure(_ message: String) -> Bool {
        let lowered = message.lowercased()
        guard lowered.contains("tls:") || lowered.contains("private key") || lowered.contains("certificate") else {
            return false
        }
        let first = tlsRepairLock.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard first else { return false }
        return rotate(reason: "rclone refused the certificate: \(message)") != nil
    }

    private static let tlsRepairLock = OSAllocatedUnfairLock(initialState: false)

    /// Run `body` holding an exclusive lock shared by every process in the
    /// app group. Two processes rotating at once used to interleave: same
    /// file names (one per second) and the cert and key paths saved as two
    /// separate settings, so one's certificate could end up saved with the
    /// other's key — and that pair was reused on every launch for 30 days,
    /// with rclone refusing to start each time.
    private static func withRotationLock<T>(_ body: () -> T) -> T {
        guard let dir = certificatesDirectory else { return body() }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(dir.appendingPathComponent(".rotate.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    static var certificatesDirectory: URL? {
        #if os(tvOS)
        return TVStorage.url(.certificates)
        #else
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("Certificates", isDirectory: true)
        #endif
    }

    /// True when a generated certificate and key come from the same
    /// generation (`cert_<stamp>.pem` / `key_<stamp>.pem`). Imported pairs
    /// are named by their own import times, so they aren't judged here;
    /// rclone's startup check (`replaceAfterTLSFailure`) catches those.
    static func isMatchedPair(certPath: String, keyPath: String) -> Bool {
        let cert = (certPath as NSString).lastPathComponent
        let key = (keyPath as NSString).lastPathComponent
        guard cert.hasPrefix("cert_"), key.hasPrefix("key_") else { return true }
        return cert.dropFirst("cert_".count) == key.dropFirst("key_".count)
    }

    private static func rotateLocked(reason: String) -> (certPath: String, keyPath: String)? {
        do {
            let result = try CertificateGenerator.generateSelfSignedCertificate(
                commonName: "localhost",
                validityDays: 365,
                keySize: 2048
            )
            SharedData.sslCertificatePath = result.certPath
            SharedData.sslKeyPath = result.keyPath
            UserDefaults.appGroup.set(Date(), forKey: Keys.lastRotatedAt)
            cachePin(certPath: result.certPath)
            print("🔐 RC certificate rotated (\(reason)) — \(result.certPath)")
            pruneOldCertificates(keep: 2)
            NotificationCenter.default.post(name: didRotateNotification, object: nil)
            return result
        } catch {
            print("❌ RC certificate rotation failed: \(error)")
            return nil
        }
    }

    private static func currentValidCertificate() -> (certPath: String, keyPath: String)? {
        guard let certPath = SharedData.sslCertificatePath,
              let keyPath = SharedData.sslKeyPath,
              FileManager.default.fileExists(atPath: certPath),
              FileManager.default.fileExists(atPath: keyPath),
              isMatchedPair(certPath: certPath, keyPath: keyPath) else {
            return nil
        }
        if let lastRotated = UserDefaults.appGroup.object(forKey: Keys.lastRotatedAt) as? Date {
            if Date().timeIntervalSince(lastRotated) > Double(rotationDays) * 86_400 {
                return nil
            }
        } else {
            return nil
        }
        return (certPath: certPath, keyPath: keyPath)
    }

    private static func cachePin(certPath: String) {
        guard let pemData = try? Data(contentsOf: URL(fileURLWithPath: certPath)),
              let pem = String(data: pemData, encoding: .utf8) else { return }
        let lines = pem.components(separatedBy: .newlines).filter {
            !$0.hasPrefix("-----") && !$0.isEmpty
        }
        guard let der = Data(base64Encoded: lines.joined()) else { return }
        let digest = SHA256.hash(data: der)
        Task { @MainActor in
            pinnedSHA256 = Data(digest)
        }
    }

    /// Keep the newest `keep` certificate/key pairs (and the pair in use),
    /// removing older pairs and any half of a pair left on its own.
    private static func pruneOldCertificates(keep: Int) {
        guard let certsDir = certificatesDirectory,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: certsDir.path) else {
            return
        }
        func stem(_ name: String, _ prefix: String) -> String? {
            guard name.hasPrefix(prefix), name.hasSuffix(".pem") else { return nil }
            return String(name.dropFirst(prefix.count).dropLast(".pem".count))
        }
        let certStems = Set(entries.compactMap { stem($0, "cert_") })
        let keyStems = Set(entries.compactMap { stem($0, "key_") })
        var kept = Set(certStems.intersection(keyStems).sorted(by: >).prefix(keep))
        for active in [SharedData.sslCertificatePath, SharedData.sslKeyPath].compactMap({ $0 }) {
            let name = (active as NSString).lastPathComponent
            if let s = stem(name, "cert_") ?? stem(name, "key_") { kept.insert(s) }
        }
        for name in entries {
            guard let s = stem(name, "cert_") ?? stem(name, "key_"), !kept.contains(s) else { continue }
            try? FileManager.default.removeItem(at: certsDir.appendingPathComponent(name))
        }
    }
}

// MARK: - Config history and lost-remote recovery

/// Nothing rclone.conf held is lost for good.
///
/// Remotes have vanished from the config in use while copies elsewhere still
/// held them: a stale device writing a partial config (fixed in 7.3.5, but
/// the remotes it already dropped stayed dropped), a reconcile that adopted
/// a smaller copy, a restore of the wrong file. Two halves:
/// - every write that drops remotes keeps the config it replaced
///   (`keepIfLosing`), the last `keep` of them, on this device only;
/// - `Rclone.recoverableRemotes()` finds remotes that any older copy holds
///   and the config in use doesn't, for the Storage list to offer back.
enum RcloneConfigHistory {

    struct Recoverable: Identifiable, Equatable, Sendable {
        var name: String
        var type: String?
        /// The whole `[name]` section, as the older copy has it.
        var body: String
        /// Where it was found, for the user ("a saved copy from 3 Nov").
        var source: String
        var id: String { name }
    }

    #if DEBUG
    nonisolated(unsafe) static var directoryOverride: URL?
    #endif

    static var directory: URL? {
        #if DEBUG
        if let directoryOverride { return directoryOverride }
        // Tests share the app group with the real app: never write test
        // configs where the real app would offer them back.
        if NSClassFromString("XCTestCase") != nil { return nil }
        #endif
        return realDirectory
    }

    static var realDirectory: URL? {
        #if os(tvOS)
        return TVStorage.url(.configHistory)
        #else
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library/Application Support/rclone-config-history", isDirectory: true)
        #endif
    }

    /// How many replaced configs are kept.
    static let keep = 20

    /// Keep `previous` when `replacement` drops any of its remotes.
    static func keepIfLosing(previous: String, replacement: String, now: Date = Date()) {
        guard Rclone.ConfigReconcile.isUsable(previous) else { return }
        let kept = Set(Rclone.ConfigReconcile.sections(replacement).map(\.name))
        guard Rclone.ConfigReconcile.sections(previous).contains(where: { !kept.contains($0.name) }),
              let directory else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stamp = Int64(now.timeIntervalSince1970 * 1000)
            let url = directory.appendingPathComponent("rclone-\(stamp).conf")
            try previous.write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutable = url
            try? mutable.setResourceValues(values)
            fputs("[ConfSync] kept the replaced config (it held remotes the new one drops)\n", stderr)
        } catch {
            fputs("[ConfSync] couldn't keep the replaced config: \(error.localizedDescription)\n", stderr)
        }
        for stale in snapshotURLs().dropFirst(keep) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    /// Kept configs, newest first.
    static func snapshotURLs() -> [URL] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasPrefix("rclone-") && $0.hasSuffix(".conf") }
            .sorted { stamp($0) > stamp($1) }
            .map { directory.appendingPathComponent($0) }
    }

    private static func stamp(_ name: String) -> Int64 {
        Int64(name.dropFirst("rclone-".count).dropLast(".conf".count)) ?? 0
    }

    static func snapshots() -> [(label: String, conf: String)] {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        return snapshotURLs().compactMap { url in
            guard let conf = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let date = Date(timeIntervalSince1970: Double(stamp(url.lastPathComponent)) / 1000)
            return ("a copy saved \(format.string(from: date))", conf)
        }
    }

    /// Remotes the `sources` hold and `current` doesn't. The first source
    /// that has a name wins, so pass the newest first. Leaves out the app's
    /// own internal remotes, another device's local-folder remotes, and
    /// names the user said not to restore.
    static func missing(from current: String, in sources: [(label: String, conf: String)],
                        dismissed: Set<String>,
                        belongsHere: (String) -> Bool = { name in
                            !DeviceIdentifier.isDeviceSpecificRemote(name)
                                || DeviceIdentifier.shared.belongsToThisDevice(name)
                        }) -> [Recoverable] {
        let have = Set(Rclone.ConfigReconcile.sections(current).map(\.name))
        var found: [String: Recoverable] = [:]
        var order: [String] = []
        for source in sources where Rclone.ConfigReconcile.isUsable(source.conf) {
            for section in Rclone.ConfigReconcile.sections(source.conf) {
                let name = section.name
                guard !have.contains(name), found[name] == nil, !dismissed.contains(name),
                      !name.hasPrefix(".enter-space-serve-"), !name.hasSuffix(".flash-previewer"),
                      belongsHere(name) else { continue }
                found[name] = Recoverable(name: name, type: type(of: section.body),
                                          body: section.body, source: source.label)
                order.append(name)
            }
        }
        return order.compactMap { found[$0] }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func type(of body: String) -> String? {
        for line in body.components(separatedBy: .newlines) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "type" { return parts[1] }
        }
        return nil
    }

    // MARK: Names the user chose not to restore

    private static let dismissedKey = "rcloneRecoveryDismissed.v1"

    static var dismissed: Set<String> {
        Set(UserDefaults(suiteName: ESAppGroup.id)?.stringArray(forKey: dismissedKey) ?? [])
    }

    static func dismiss(_ names: Set<String>) {
        let all = dismissed.union(names)
        UserDefaults(suiteName: ESAppGroup.id)?.set(all.sorted(), forKey: dismissedKey)
    }
}

extension Rclone {

    /// Remotes an older copy of the config holds that the config in use
    /// doesn't: kept configs, each synced copy, the on-disk copies and any
    /// `rclone.conf_broken_*` backup. Reads the keychain, iCloud and disk —
    /// call it off the main thread.
    func recoverableRemotes() -> [RcloneConfigHistory.Recoverable] {
        guard !ICloudKVSGate.daemonIsSilent else { return [] }
        let tiers = readConfigTiers(ICloudKVSGate.authoritative)
        let current = ConfigReconcile.resolve(reconcileCandidates(from: tiers))?.conf ?? ""
        var sources = RcloneConfigHistory.snapshots()
        // The working copy's rolling backups (every change, last 10).
        if let dir = RcloneWorkingConfig.backupsDirectoryURL,
           let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for name in names.filter({ $0.hasPrefix("rclone.conf.") }).sorted(by: >) {
                if let conf = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) {
                    sources.append(("a backup from \(name.dropFirst("rclone.conf.".count).prefix(10))", conf))
                }
            }
        }
        sources += tiers.sorted { $0.gen > $1.gen }.map { ("an iCloud-synced copy (\($0.label))", $0.conf) }
        var files = [configPath]
        let folders = [configPath.deletingLastPathComponent(),
                       FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first]
            .compactMap { $0 }
        for folder in folders {
            files.append(folder.appendingPathComponent("rclone.conf"))
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            files += names.filter { $0.hasPrefix("rclone.conf_broken_") }.sorted(by: >)
                .map { folder.appendingPathComponent($0) }
        }
        var seen = Set<String>()
        for url in files where seen.insert(url.standardizedFileURL.path).inserted {
            if let conf = try? String(contentsOf: url, encoding: .utf8) {
                sources.append(("the file \(url.lastPathComponent)", conf))
            }
        }
        return RcloneConfigHistory.missing(from: current, in: sources, dismissed: RcloneConfigHistory.dismissed)
    }

    /// Put `remotes` back into the config, as deliberate re-creations: their
    /// deletion records are cleared on every device.
    @discardableResult
    func restoreRemotes(_ remotes: [RcloneConfigHistory.Recoverable]) -> Bool {
        guard !remotes.isEmpty else { return false }
        let tiers = readConfigTiers(ICloudKVSGate.authoritative)
        var conf = ConfigReconcile.resolve(reconcileCandidates(from: tiers))?.conf ?? ""
        let have = Set(ConfigReconcile.sections(conf).map(\.name))
        let adding = remotes.filter { !have.contains($0.name) }
        guard !adding.isEmpty else { return false }
        if !conf.isEmpty, !conf.hasSuffix("\n") { conf += "\n" }
        conf += adding.map(\.body).joined(separator: "\n") + "\n"
        return updateConfig(conf, intent: .creating(Set(adding.map(\.name))))
    }
}

#if os(tvOS)
// MARK: - Apple TV: keeping saved remotes visible

/// Apple TV keeps both on-disk copies in purgeable Caches, so an empty answer
/// from rclone is checked against what is still stored before it is believed.
extension Rclone {
    nonisolated static func tvRefusesWrite(_ newConf: String, previousNames: Set<String>,
                                           deletingRemote: String?) -> Bool {
        guard !newConf.contains("RCLONE_ENCRYPT_V0:"), !previousNames.isEmpty else { return false }
        let hasSection = newConf.components(separatedBy: .newlines).contains {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("[") && line.hasSuffix("]")
        }
        if hasSection { return false }
        guard let deletingRemote else { return true }
        return previousNames != [deletingRemote]
    }

    /// Pair with `tvEndDelete`, around a delete from start to saved.
    func tvBeginDelete(_ name: String) {
        confSyncGate.withLock { _ = $0.tvPendingDeletes.insert(name) }
    }

    func tvEndDelete(_ name: String) {
        confSyncGate.withLock { _ = $0.tvPendingDeletes.remove(name) }
    }

    private var tvPendingDeletes: Set<String> {
        confSyncGate.withLock { $0.tvPendingDeletes }
    }

    private static func tvHoldsConfig(_ conf: String) -> Bool {
        conf.contains("RCLONE_ENCRYPT_V0:") || !ConfigReconcile.sections(conf).isEmpty
    }

    /// True when the file the server reads holds remotes (or is encrypted).
    var tvServerConfigIsUsable: Bool {
        Self.tvHoldsConfig((try? String(contentsOf: configPath, encoding: .utf8)) ?? "")
    }

    /// Names of the remotes any stored copy still holds and nobody deleted.
    /// Other devices' local-folder bookmarks never show on a TV, so they do
    /// not count.
    var tvStoredRemoteNames: Set<String> {
        var confs = [
            readDiskTier().conf,
            KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey) ?? "",
        ]
        var tombstones = [diskTombstones(), keychainTombstones()]
        if !ICloudKVSGate.daemonIsSilent {
            let kvs = ICloudKVSGate.authoritative
            confs.append(kvs.string(forKey: Self.kvsConfKey) ?? "")
            tombstones.append(kvsTombstones(kvs))
        }
        let buried = ConfigReconcile.mergeTombstones(tombstones)
        let deleting = tvPendingDeletes
        return Set(confs.flatMap { ConfigReconcile.sections($0).map(\.name) }.filter {
            buried[$0]?.deleted != true && !deleting.contains($0)
                && !DeviceIdentifier.isDeviceSpecificRemote($0)
        })
    }

    /// Rewrite the server's config file from the working copy, or else the
    /// Keychain, when it is missing or holds no remotes. Runs even when the
    /// reconcile pass is skipped (silent iCloud daemon, crash guard, gates).
    @discardableResult
    func tvSeedConfigFileIfNeeded() -> Bool {
        if EnterSpaceScreenshotMode.isActive || tvServerConfigIsUsable { return false }
        let copies = [
            ("working-copy", readDiskTier().conf),
            ("keychain", KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey) ?? ""),
        ]
        var tombstones = [diskTombstones(), keychainTombstones()]
        // Includes deletes made on other devices, when iCloud is answering.
        if !ICloudKVSGate.daemonIsSilent {
            tombstones.append(kvsTombstones(ICloudKVSGate.authoritative))
        }
        let buried = Set(ConfigReconcile.mergeTombstones(tombstones)
            .filter { $0.value.deleted }.keys)
            .union(tvPendingDeletes)
        for (source, conf) in copies where ConfigReconcile.isUsable(conf) {
            let seed = ConfigReconcile.removingSections(buried, from: conf)
            guard ConfigReconcile.isUsable(seed) else { continue }
            do {
                try FileManager.default.createDirectory(
                    at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
                try seed.write(to: configPath, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: configPath.path)
            } catch {
                tvEvidenceLog("[ConfSync] could not seed rclone.conf code=\((error as NSError).code)")
                return false
            }
            // The next full pass must rewrite (and re-encrypt) it.
            confSyncGate.withLock { $0.hasCompletedFullPass = false }
            tvEvidenceLog("[ConfSync] seeded rclone.conf from \(source) "
                + "remotes=\(ConfigReconcile.sections(seed).count)")
            return true
        }
        return false
    }

    /// A full reconcile and a Go reload, whatever the gates remember.
    func tvForceReload() {
        // A pass now would write the remote being deleted back.
        guard tvPendingDeletes.isEmpty else { return }
        updateConfig(force: true)
        confSyncGate.withLock { $0.lastGoLoadedHash = nil }
        reloadConfigFromDisk()
    }

    /// Launch evidence: remote count, generation and size of each config tier,
    /// and the size of the large defaults keys. No names, no contents.
    func tvLaunchEvidence() -> [String] {
        func tier(_ label: String, _ conf: String, _ gen: Int64) -> String {
            "[Launch] tier=\(label) remotes=\(countIniSections(conf)) gen=\(gen) bytes=\(conf.utf8.count)"
        }
        var lines: [String] = []
        if ICloudKVSGate.daemonIsSilent {
            lines.append("[Launch] tier=kvs daemon not answering")
        } else {
            let kvs = ICloudKVSGate.authoritative
            lines.append(tier("kvs", kvs.string(forKey: Self.kvsConfKey) ?? "", kvsConfGen(kvs)))
            let all = kvs.dictionaryRepresentation
            lines.append("[Launch] kvs keys=\(all.count) "
                + "bytes=\(all.values.reduce(0) { $0 + Self.tvStoredSize($1) })")
        }
        lines.append(tier("keychain",
                          KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey) ?? "",
                          keychainConfGen()))
        let disk = readDiskTier()
        lines.append(tier("working-copy", disk.conf, disk.gen))
        lines.append(tier("server-copy", (try? String(contentsOf: configPath, encoding: .utf8)) ?? "", 0))

        // Only fixed key names are written; others can embed remote names or paths.
        let knownKeys: Set<String> = [
            "theaterLibraryCacheV1", "theaterWatchRecords", "theaterWatchRecords.recent",
            "theaterPlaybackPreferences",
            "theaterDiscLayouts.v2", "theaterDiscRefined.v2", "theaterLengthChecks.v1",
            "theaterEpisodeChoices.v1", AppGroupMatchOverrideStore.defaultStorageKey,
        ]
        for (label, domain) in [("standard", Bundle.main.bundleIdentifier ?? ""), ("group", ESAppGroup.id)] {
            let values = UserDefaults.standard.persistentDomain(forName: domain) ?? [:]
            let sizes = values.map { (key: $0.key, bytes: Self.tvStoredSize($0.value)) }
            lines.append("[Launch] defaults=\(label) keys=\(sizes.count) "
                + "bytes=\(sizes.reduce(0) { $0 + $1.bytes })")
            for entry in sizes where entry.bytes >= 16_384 {
                let name = knownKeys.contains(entry.key) ? entry.key : "other"
                lines.append("[Launch] defaults=\(label) large key=\(name) bytes=\(entry.bytes)")
            }
        }
        return lines
    }

    private static func tvStoredSize(_ value: Any) -> Int {
        if let data = value as? Data { return data.count }
        if let string = value as? String { return string.utf8.count }
        return (try? PropertyListSerialization.data(
            fromPropertyList: [value], format: .binary, options: 0))?.count ?? 0
    }
}
#endif
