//
//  SharedData.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/25/25.
//

import Foundation
#if canImport(FileProvider)
import FileProvider
#endif
#if canImport(UIKit)
import UIKit
typealias ScreenshotImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias ScreenshotImage = NSImage
#endif

/// Size at which log files roll over to `<name>.previous.log`.
nonisolated let logRotationSizeLimitBytes: Int64 = 20 * 1024 * 1024

/// If `fileURL` is larger than `sizeLimitBytes`, rotates it to
/// `<name>.previous.log` (replacing any prior one) so the next write starts
/// a fresh file. Same idiom as StderrCapture's stderr.previous.log, except
/// gated on size so short runs keep accumulating context.
nonisolated func rotateLogIfTooLarge(_ fileURL: URL, sizeLimitBytes: Int64 = logRotationSizeLimitBytes) {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? Int64,
          size > sizeLimitBytes else { return }
    let base = fileURL.deletingPathExtension().lastPathComponent
    let previous = fileURL.deletingLastPathComponent()
        .appendingPathComponent("\(base).previous.log")
    try? FileManager.default.removeItem(at: previous)
    try? FileManager.default.moveItem(at: fileURL, to: previous)
}

// Notification for developer mode changes
extension Notification.Name {
    static let developerModeChanged = Notification.Name("developerModeChanged")
    /// Posted when an add-remote flow fully completes (remote saved, window
    /// closing) so the macOS add-remote Window scene can reset its content —
    /// Window scenes keep their @State across close/reopen, which otherwise
    /// re-presents the finished flow's stale pages on the next open.
    static let addRemoteFlowFinished = Notification.Name("addRemoteFlowFinished")
    /// Posted by Rclone.start() on macOS when the RC server has successfully started.
    static let rcloneServerReady = Notification.Name("rcloneServerReady")
    /// Posted when a storage-usage-bar appearance setting changes (hidden /
    /// monochrome) so the live RemoteSpaceBar instances refresh immediately.
    static let storageUsageBarSettingsChanged = Notification.Name("storageUsageBarSettingsChanged")
    /// Posted when the Storage list sort order changes from the Settings
    /// control, so the Storage list (which mirrors the mode into @State)
    /// re-sorts immediately instead of waiting for a relaunch.
    static let storageSortModeChanged = Notification.Name("storageSortModeChanged")
}

#if os(macOS)
/// How enabled remotes surface in macOS Finder.
public enum PlatformIntegrationMode: String, CaseIterable {
    /// File Provider Extension only (default legacy behaviour)
    case finder = "finder"
    /// rclone serve webdav mounted via NetFS (single Finder sidebar volume)
    case nfs    = "nfs"
    /// Both FPE and WebDAV mount simultaneously
    case both   = "both"

    public var displayName: String {
        switch self {
        case .finder: return "Finder (File Provider)"
        case .nfs:    return "Volume Mount"
        case .both:   return "Both"
        }
    }
}
#endif

class SharedData {
    // nonisolated(unsafe): UserDefaults is documented thread-safe (it just
    // isn't marked Sendable in the SDK); the nonisolated iCloudSyncEnabled
    // accessor (read by KeychainManager off-main) needs it.
    #if os(tvOS)
    // tvOS: app group container is not writable, use standard UserDefaults
    nonisolated(unsafe) private static let groupDefaults: UserDefaults? = UserDefaults.standard
    #else
    nonisolated(unsafe) private static let groupDefaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id)
    #endif
    nonisolated static var defaultsGroup: UserDefaults? {
        #if DEBUG
        if let testDefaults = testStoresOverride?.defaults { return testDefaults }
        #endif
        return groupDefaults
    }

    #if DEBUG
    /// Unit tests only: a throwaway defaults suite and a detached key-value
    /// store to read and write in place of the App Group suite and iCloud KVS.
    /// The macOS/iOS test host runs under the production identity, so without
    /// this a settings test reads and rewrites the user's live preferences —
    /// and, through KVS, every one of their devices'.
    nonisolated(unsafe) static var testStoresOverride: (defaults: UserDefaults, kvs: NSUbiquitousKeyValueStore)?
    #endif
    static var icloud: NSUbiquitousKeyValueStore { .gatedDefault }
    
    static var enabledRemotes: [String] {
        get {
            // Screenshot automation: report the demo remotes as enabled WITHOUT
            // reading the (shared) app-group store, and never persist — the
            // user's real running app shares this suite and must be untouched.
            if EnterSpaceScreenshotMode.isActive {
                return EnterSpaceScreenshotMode.remotes.map { $0.0 }
            }
            // Force sync from disk to ensure we have latest data from other processes
            defaultsGroup?.synchronize()
            let remotes = defaultsGroup?.array(forKey: "enabledRemotes") as? [String] ?? []
            return remotes
        } set {
            // No-op in screenshot mode (see getter) — protects the real config.
            if EnterSpaceScreenshotMode.isActive { return }
            defaultsGroup?.set(newValue, forKey: "enabledRemotes")
            // Mark that the enabled-remotes list has been explicitly set at least
            // once. After this, an EMPTY list means "the user disabled everything",
            // NOT "needs first-time seeding" — so the FPE must never auto-re-enable
            // all remotes (that clobbered toggles and made disabling look broken).
            defaultsGroup?.set(true, forKey: "enabledRemotesInitialized")
            defaultsGroup?.synchronize()
            SharedData.shouldRefresh = true
        }
    }

    /// True once `enabledRemotes` has been written at least once (first-setup
    /// seeding guard). See the `enabledRemotes` setter.
    static var enabledRemotesInitialized: Bool {
        get {
            defaultsGroup?.synchronize()
            return defaultsGroup?.bool(forKey: "enabledRemotesInitialized") ?? false
        }
        set {
            defaultsGroup?.set(newValue, forKey: "enabledRemotesInitialized")
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Storage list sort + recently-used tracking

    /// Raw value of the unified Storage list sort mode ("alphabetical" / "recentlyUsed").
    static var storageSortModeRaw: String {
        get { defaultsGroup?.string(forKey: "storageSortMode") ?? "alphabetical" }
        set {
            defaultsGroup?.set(newValue, forKey: "storageSortMode")
            defaultsGroup?.synchronize()
        }
    }

    /// Map of storage item key (remote name / bookmark id / "App Documents") to
    /// the last-access epoch time. Used by the "Recently Used" sort mode.
    static var storageLastAccessed: [String: Double] {
        get { (defaultsGroup?.dictionary(forKey: "storageLastAccessed") as? [String: Double]) ?? [:] }
        set {
            defaultsGroup?.set(newValue, forKey: "storageLastAccessed")
            defaultsGroup?.synchronize()
        }
    }

    /// Record that a storage item was just opened (for Recently Used sorting).
    /// The timestamp is supplied by the caller so this stays usable from contexts
    /// without a clock dependency.
    static func recordStorageAccess(_ key: String, at time: Double) {
        guard !key.isEmpty else { return }
        var map = storageLastAccessed
        map[key] = time
        storageLastAccessed = map
    }

    // MARK: - FPE Write Routing
    //
    // When enabled, writes that arrive at the FPE root (i.e. apps trying to "Save to
    // Enter Space" at the top level, where there's no real writable backing) get
    // transparently redirected to a user-configured nested path on a real remote.
    // The same nested path's contents also surface AT the FPE root alongside the
    // remote folders, so the user sees a single "files saved here" experience.
    //
    // Three settings, all stored in the App Group so the FPE can read them:
    //   - writeRoutingEnabled  : feature gate
    //   - writeRoutingRemote   : remote name (must be in enabledRemotes to take effect)
    //   - writeRoutingPath     : path within that remote, e.g. "Inbox/iOS Saves".
    //                             No leading or trailing slash; empty means the remote root.
    //
    // Collision rule: if a routed-into-root item shares a filename with an enabled
    // remote, the REMOTE wins (the routed item is hidden until renamed). This keeps
    // the user's mental model that "the remote list is the source of truth at root."
    //
    // Reachability rule: when the destination is offline / not configured / not in
    // enabledRemotes, root-level writes fail with a clear error. We do NOT buffer
    // locally — that would add a sync queue and could mask configuration mistakes.

    static var writeRoutingEnabled: Bool {
        get {
            defaultsGroup?.synchronize()
            return defaultsGroup?.bool(forKey: "writeRoutingEnabled") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "writeRoutingEnabled")
            defaultsGroup?.synchronize()
            // Root contents change shape when the toggle flips; signal a refresh so
            // the FPE's root enumerator gets re-asked.
            SharedData.shouldRefresh = true
        }
    }

    /// Remote name (matching one of `enabledRemotes`). nil/empty disables routing
    /// even when `writeRoutingEnabled` is true.
    static var writeRoutingRemote: String? {
        get {
            defaultsGroup?.synchronize()
            let value = defaultsGroup?.string(forKey: "writeRoutingRemote")
            return (value?.isEmpty == true) ? nil : value
        } set {
            if let v = newValue, !v.isEmpty {
                defaultsGroup?.set(v, forKey: "writeRoutingRemote")
            } else {
                defaultsGroup?.removeObject(forKey: "writeRoutingRemote")
            }
            defaultsGroup?.synchronize()
            SharedData.shouldRefresh = true
        }
    }

    /// Path under the chosen remote, normalized to no leading/trailing slash.
    /// Empty string = the remote's root (allowed, though unusual).
    static var writeRoutingPath: String {
        get {
            defaultsGroup?.synchronize()
            let raw = defaultsGroup?.string(forKey: "writeRoutingPath") ?? ""
            return WriteRoutingConfig.normalize(path: raw)
        } set {
            defaultsGroup?.set(WriteRoutingConfig.normalize(path: newValue), forKey: "writeRoutingPath")
            defaultsGroup?.synchronize()
            SharedData.shouldRefresh = true
        }
    }
    
    static var shouldRefresh: Bool {
        get {
            defaultsGroup?.bool(forKey: "shouldRefresh") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "shouldRefresh")
            defaultsGroup?.synchronize()
            // Don't signal enumerators here - let per-directory refresh handle it
            // Working set is managed automatically by File Provider
        }
    }

    /// Set of item identifiers that need to be refreshed (per-folder refresh)
    static var itemIdentifiersNeedingRefresh: Set<String> {
        get {
            if let array = defaultsGroup?.array(forKey: "itemIdentifiersNeedingRefresh") as? [String] {
                return Set(array)
            }
            return []
        } set {
            defaultsGroup?.set(Array(newValue), forKey: "itemIdentifiersNeedingRefresh")
            defaultsGroup?.synchronize()
        }
    }

    /// Mark a specific item identifier as needing refresh
    static func markForRefresh(_ identifier: String) {
        var identifiers = itemIdentifiersNeedingRefresh

        print("📝 [Refresh] Current identifiers needing refresh: \(identifiers)")
        identifiers.insert(identifier)
        itemIdentifiersNeedingRefresh = identifiers
        print("🔄 [Refresh] Marked for refresh: \(identifier)")

        // Force immediate synchronization
        defaultsGroup?.synchronize()

        // Verify it was saved
        let saved = itemIdentifiersNeedingRefresh
        print("✅ [Refresh] Verified saved identifiers: \(saved)")
    }

    /// Check if a specific item identifier needs refresh (and clear it if so)
    static func checkAndClearRefreshNeeded(for identifier: String) -> Bool {
        let identifiers = itemIdentifiersNeedingRefresh
        print("🔍 [Refresh] Checking if refresh needed for: \(identifier)")
        print("🔍 [Refresh] Current identifiers in storage: \(identifiers)")

        if identifiers.contains(identifier) {
            var mutableIdentifiers = identifiers
            mutableIdentifiers.remove(identifier)
            itemIdentifiersNeedingRefresh = mutableIdentifiers

            // If no more identifiers need refresh, clear the global flag
            if mutableIdentifiers.isEmpty {
                shouldRefresh = false
                print("🔒 [Refresh] All per-identifier refreshes complete - cleared global shouldRefresh flag")
            } else {
                print("⏳ [Refresh] \(mutableIdentifiers.count) identifiers still need refresh - keeping global flag true")
            }

            // Force immediate synchronization
            defaultsGroup?.synchronize()

            print("✅ [Refresh] Refresh needed and cleared for: \(identifier)")
            return true
        }

        print("❌ [Refresh] No refresh needed for: \(identifier)")
        return false
    }

    /// Force FPE to refresh all content
    static func refreshFileProvider() {
        print("🔄 Forcing File Provider refresh...")
        #if !FILE_PROVIDER_EXTENSION
        FuzzyAnchorManager.forceRefresh()
        #endif
        shouldRefresh = true

        // Clear all crash detection state to prevent folders from being incorrectly cached as unavailable
        clearAllCrashDetectionState()
    }

    /// Clear all crash detection state
    static func clearAllCrashDetectionState() {
        print("🧹 Clearing all crash detection state...")
        mostRecentEnumerationPath = nil
        pendingCrashedPath = nil
        clearPendingAuthReason()
        crashedPathsWithTimestamps = [:]
        print("✅ All crash detection state cleared")
    }
    
    // MARK: - File Provider Crash Detection

    /// Path currently being enumerated - cleared after successful enumeration
    static var mostRecentEnumerationPath: String? {
        get {
            defaultsGroup?.string(forKey: "mostRecentEnumerationPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "mostRecentEnumerationPath")
            } else {
                defaultsGroup?.removeObject(forKey: "mostRecentEnumerationPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Indicates a path that needs to be opened in the app due to FPE crash
    static var pendingCrashedPath: String? {
        get {
            defaultsGroup?.string(forKey: "pendingCrashedPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "pendingCrashedPath")
            } else {
                defaultsGroup?.removeObject(forKey: "pendingCrashedPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Reason why the FPE requested authentication (opening the main app)
    enum FPEAuthReason: String {
        /// Encrypted remote needs to be opened once in the app to cache the decryption key
        case encryptedRemoteKeyNotCached = "encrypted_remote"
        /// Folder is too large for the FPE's memory constraints
        case largeDirectoryMemoryLimit = "large_directory"
        /// The storage is in lockdown and has to be unlocked in the app
        case lockdown = "lockdown"
        /// Generic/unknown error
        case unknown = "unknown"
    }

    /// The reason for the pending authentication request
    static var pendingAuthReason: FPEAuthReason {
        get {
            if let rawValue = defaultsGroup?.string(forKey: "pendingAuthReason"),
               let reason = FPEAuthReason(rawValue: rawValue) {
                return reason
            }
            return .unknown
        } set {
            defaultsGroup?.set(newValue.rawValue, forKey: "pendingAuthReason")
            defaultsGroup?.synchronize()
        }
    }

    /// Clear the pending auth reason
    static func clearPendingAuthReason() {
        defaultsGroup?.removeObject(forKey: "pendingAuthReason")
        defaultsGroup?.synchronize()
    }

    /// Dictionary of crashed paths with their timestamps [path: timestamp]
    private static var crashedPathsWithTimestamps: [String: TimeInterval] {
        get {
            defaultsGroup?.dictionary(forKey: "crashedPathsWithTimestamps") as? [String: TimeInterval] ?? [:]
        } set {
            defaultsGroup?.set(newValue, forKey: "crashedPathsWithTimestamps")
            defaultsGroup?.synchronize()
        }
    }

    /// Timeout for crashed paths (5 minutes)
    private static let crashedPathTimeout: TimeInterval = 300

    /// List of paths that have crashed (for backwards compatibility)
    static var crashedPaths: [String] {
        get {
            Array(crashedPathsWithTimestamps.keys)
        } set {
            // Convert to timestamped format
            let now = Date().timeIntervalSince1970
            var timestamped: [String: TimeInterval] = [:]
            for path in newValue {
                timestamped[path] = now
            }
            crashedPathsWithTimestamps = timestamped
        }
    }

    /// Add a path to the crashed paths list with current timestamp
    static func addCrashedPath(_ path: String) {
        cleanupExpiredCrashedPaths()
        var paths = crashedPathsWithTimestamps
        paths[path] = Date().timeIntervalSince1970
        crashedPathsWithTimestamps = paths
        print("📝 Added crashed path: \(path)")
    }

    /// Check if a path is in the crashed paths list (and not expired)
    static func isPathCrashed(_ path: String) -> Bool {
        cleanupExpiredCrashedPaths()
        return crashedPathsWithTimestamps.keys.contains(path)
    }

    /// Clean up expired crashed paths (older than timeout)
    static func cleanupExpiredCrashedPaths() {
        let now = Date().timeIntervalSince1970
        var paths = crashedPathsWithTimestamps
        let originalCount = paths.count

        paths = paths.filter { (path, timestamp) in
            let isExpired = (now - timestamp) < crashedPathTimeout
            if !isExpired {
                print("🧹 Removing expired crashed path: \(path)")
            }
            return isExpired
        }

        if paths.count != originalCount {
            crashedPathsWithTimestamps = paths
        }
    }

    /// Clear crashed path for a specific path (when successfully enumerated elsewhere)
    static func clearCrashedPath(_ path: String) {
        var paths = crashedPathsWithTimestamps
        if paths.removeValue(forKey: path) != nil {
            crashedPathsWithTimestamps = paths
            print("✅ Cleared crashed path: \(path)")
        }
    }

    /// Clear crashed path if user navigates away (enumerated a different path)
    static func clearCrashedPathIfNavigatedAway(currentPath: String) {
        // If mostRecentEnumerationPath is set and it's different from currentPath,
        // it means user navigated to a different folder
        if let previousPath = mostRecentEnumerationPath,
           previousPath != currentPath,
           isPathCrashed(previousPath) {
            clearCrashedPath(previousPath)
            print("✅ User navigated away - cleared crashed path: \(previousPath)")
        }
    }

    // MARK: - HTTPS/SSL Certificate Settings

    /// Enable external HTTPS connections (forces 0.0.0.0 binding and uses SSL certificates)
    static var enableExternalHTTPS: Bool {
        get {
            defaultsGroup?.bool(forKey: "enableExternalHTTPS") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "enableExternalHTTPS")
            defaultsGroup?.synchronize()
        }
    }

    /// Path to the SSL certificate file
    static var sslCertificatePath: String? {
        get {
            defaultsGroup?.string(forKey: "sslCertificatePath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "sslCertificatePath")
            } else {
                defaultsGroup?.removeObject(forKey: "sslCertificatePath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Path to the SSL private key file
    static var sslKeyPath: String? {
        get {
            defaultsGroup?.string(forKey: "sslKeyPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "sslKeyPath")
            } else {
                defaultsGroup?.removeObject(forKey: "sslKeyPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// HTTPS port the main app's RC server is listening on, published for the
    /// File Provider extension (which cannot read the app's in-memory port).
    static var rcHttpsPort: UInt16? {
        get {
            guard let v = defaultsGroup?.object(forKey: "rcHttpsPort") as? Int, v > 0, v <= 65535 else { return nil }
            return UInt16(v)
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(Int(newValue), forKey: "rcHttpsPort")
            } else {
                defaultsGroup?.removeObject(forKey: "rcHttpsPort")
            }
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Display Awake Settings

    /// Keep display awake and prevent device sleep (iOS only, max 1 hour per app session)
    static var keepDisplayAwake: Bool {
        get {
            defaultsGroup?.bool(forKey: "keepDisplayAwake") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "keepDisplayAwake")
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Storage Usage Bars

    /// When true, the used/free capacity bar under each storage row is hidden
    /// entirely (rows fall back to the normal list separator). Default false.
    static var storageUsageBarHidden: Bool {
        get {
            defaultsGroup?.bool(forKey: "storageUsageBarHidden") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "storageUsageBarHidden")
            defaultsGroup?.synchronize()
            NotificationCenter.default.post(name: .storageUsageBarSettingsChanged, object: nil)
        }
    }

    /// When true, the usage-bar FILL uses a single neutral (gray) color instead
    /// of the red/orange/accent severity coding. The faint track is unchanged.
    /// Default false (full color).
    static var storageUsageBarMonochrome: Bool {
        get {
            defaultsGroup?.bool(forKey: "storageUsageBarMonochrome") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "storageUsageBarMonochrome")
            defaultsGroup?.synchronize()
            NotificationCenter.default.post(name: .storageUsageBarSettingsChanged, object: nil)
        }
    }

    // MARK: - Media Downloads

    /// When true, downloaded media files are encrypted at rest using the rolling shared password.
    /// Background audio playback (mini player, lock screen controls) is disabled when encryption is on.
    static var encryptDownloadedMedia: Bool {
        get {
            defaultsGroup?.bool(forKey: "encryptDownloadedMedia") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "encryptDownloadedMedia")
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Recently Played

    static var recentlyPlayedEnabled: Bool {
        get {
            defaultsGroup?.object(forKey: "recentlyPlayedEnabled") == nil ? true : defaultsGroup!.bool(forKey: "recentlyPlayedEnabled")
        } set {
            defaultsGroup?.set(newValue, forKey: "recentlyPlayedEnabled")
            defaultsGroup?.synchronize()
        }
    }

    /// Master toggle for iCloud feature integration. Default ON. When the
    /// user opts out, all NEW Keychain writes go local-only (SSH keys,
    /// PATs stay on this device) and PlaybackPositionStore writes route
    /// to local UserDefaults instead of NSUbiquitousKeyValueStore.
    /// Existing iCloud-synced items remain accessible — we don't yank
    /// them mid-session, the user can clear them via the relevant UI.
    /// nonisolated: UserDefaults is thread-safe and the (nonisolated)
    /// KeychainManager reads this flag from arbitrary executors.
    nonisolated static var iCloudSyncEnabled: Bool {
        get {
            // The group is always there in a signed build; the plain defaults only answer when it is
            // not (an unsigned development build), so the choice still holds there.
            let store = defaultsGroup ?? UserDefaults.standard
            return store.object(forKey: "iCloudSyncEnabled") == nil ? true : store.bool(forKey: "iCloudSyncEnabled")
        } set {
            (defaultsGroup ?? UserDefaults.standard).set(newValue, forKey: "iCloudSyncEnabled")
            defaultsGroup?.synchronize()
        }
    }

    /// True once the user has answered the "sync through iCloud?" question
    /// (onboarding card, or the Advanced switch). Until then the first-remote
    /// flow asks it. Separate from `iCloudSyncEnabled`, whose unset default
    /// is ON so existing installs keep syncing without being asked.
    nonisolated static var iCloudChoiceMade: Bool {
        get { (defaultsGroup ?? UserDefaults.standard).bool(forKey: "iCloudChoiceMade") }
        set {
            (defaultsGroup ?? UserDefaults.standard).set(newValue, forKey: "iCloudChoiceMade")
            defaultsGroup?.synchronize()
        }
    }

    /// Set once the one-time migration of every keychain item into the macOS
    /// data-protection keychain has completed (see
    /// `KeychainManager.migrateLegacyKeychainToDataProtection`). Persisted in
    /// the app-group defaults so it survives across launches but re-runs if the
    /// user reinstalls. Versioned so a future schema change can re-trigger.
    static var didMigrateDataProtectionKeychain: Bool {
        get { defaultsGroup?.bool(forKey: "didMigrateDataProtectionKeychainV1") ?? false }
        set {
            defaultsGroup?.set(newValue, forKey: "didMigrateDataProtectionKeychainV1")
            defaultsGroup?.synchronize()
        }
    }

    /// Wipe everything we wrote to iCloud — synced Keychain entries
    /// (SSH keys, PATs, generic keychain items) and NSUbiquitousKeyValueStore
    /// entries (playback positions, recently-played timestamps). Local
    /// (non-synced) entries stay intact: SSH keys / PATs that were
    /// written after iCloud sync was turned off remain on this device.
    /// Returns a summary count for the UI banner.
    @discardableResult
    static func clearAllICloudData() -> (keychainItems: Int, kvsKeys: Int) {
        var keychainCount = 0
        var kvsCount = 0

        #if !os(tvOS)
        // 1. Synced Keychain items — match anything in our keychain
        // groups with kSecAttrSynchronizable=true. Matching by the
        // synchronizable flag explicitly (instead of SynchronizableAny)
        // ensures we DON'T delete local-only items.
        let services = [
            "com.blainemiller.ReSpace.git-pat",  // GitCredentialStore PATs
            "com.blainemiller.ReSpace.sshkeys",  // SSHKeyManager (note: plural)
            "com.blainemiller.ReSpace"           // KeychainManager catch-all
                                                 // (rclone remote credentials,
                                                 // serve passwords, etc.)
        ]
        for service in services {
            // Synced items now live in the data-protection keychain (see
            // KeychainManager). Count + delete there first, then sweep any
            // legacy login-keychain stragglers left behind by the one-time
            // migration so "Clear iCloud Data" is honest on both stores.
            for dataProtection in [true, false] {
                var query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrSynchronizable as String: true,
                    kSecMatchLimit as String: kSecMatchLimitAll
                ]
                query[kSecAttrAccessGroup as String] = ESAppGroup.id
                if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
                // Count first so the UI summary is honest, then delete.
                var result: AnyObject?
                query[kSecReturnAttributes as String] = true
                if ESKeychain.copyMatching(query as CFDictionary, &result) == errSecSuccess,
                   let items = result as? [[String: Any]] {
                    keychainCount += items.count
                }
                query.removeValue(forKey: kSecReturnAttributes as String)
                query.removeValue(forKey: kSecMatchLimit as String)
                _ = ESKeychain.delete(query as CFDictionary)
            }
        }
        #endif

        // 2. NSUbiquitousKeyValueStore entries — clear anything we
        // wrote with our known prefixes. Doesn't touch system keys or
        // any other app's KVS data (different App ID == different KVS).
        //
        // IMPORTANT: only the iCloud (KVS) copy is cleared — the local
        // UserDefaults mirror is preserved. The PlaybackPositionStore.save
        // path mirrors every write to localStore exactly so this wipe
        // doesn't strand the user's recently-played history on this
        // device. Other devices on the same iCloud account will see
        // their iCloud copy of playback positions disappear (which is
        // the user's stated intent — that's why they hit "Clear iCloud
        // Synced Data"); they'll each retain whatever their own local
        // mirror holds.
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        let prefixes = ["playbackPosition:", "playbackTimestamp:"]
        for (key, _) in kvs.dictionaryRepresentation
            where prefixes.contains(where: { key.hasPrefix($0) }) {
            kvs.removeObject(forKey: key)
            kvsCount += 1
        }
        kvs.synchronize()

        return (keychainItems: keychainCount, kvsKeys: kvsCount)
    }

    // MARK: - FPE Context Menu Actions

    /// Pending path for opening in code editor from FPE context menu
    static var pendingCodeEditorPath: String? {
        get {
            defaultsGroup?.string(forKey: "pendingCodeEditorPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "pendingCodeEditorPath")
            } else {
                defaultsGroup?.removeObject(forKey: "pendingCodeEditorPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Pending path for opening in media gallery from FPE context menu
    static var pendingMediaGalleryPath: String? {
        get {
            defaultsGroup?.string(forKey: "pendingMediaGalleryPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "pendingMediaGalleryPath")
            } else {
                defaultsGroup?.removeObject(forKey: "pendingMediaGalleryPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Pending path for generating public link from FPE context menu
    static var pendingPublicLinkPath: String? {
        get {
            defaultsGroup?.string(forKey: "pendingPublicLinkPath")
        } set {
            if let newValue = newValue {
                defaultsGroup?.set(newValue, forKey: "pendingPublicLinkPath")
            } else {
                defaultsGroup?.removeObject(forKey: "pendingPublicLinkPath")
            }
            defaultsGroup?.synchronize()
        }
    }

    /// Cached list of remotes that support public links
    /// Updated by main app when remotes are configured
    static var remotesWithPublicLinkSupport: Set<String> {
        get {
            defaultsGroup?.synchronize()
            if let array = defaultsGroup?.array(forKey: "remotesWithPublicLinkSupport") as? [String] {
                return Set(array)
            }
            return []
        }
        set {
            defaultsGroup?.set(Array(newValue), forKey: "remotesWithPublicLinkSupport")
            defaultsGroup?.synchronize()
        }
    }

    /// Check if a remote supports public links (from cache)
    static func supportsPublicLink(remote: String) -> Bool {
        return remotesWithPublicLinkSupport.contains(remote)
    }

    /// Update the public link support cache for a remote
    static func setPublicLinkSupport(remote: String, supported: Bool) {
        var current = remotesWithPublicLinkSupport
        if supported {
            current.insert(remote)
        } else {
            current.remove(remote)
        }
        remotesWithPublicLinkSupport = current
    }

    // MARK: - Share Extension Pending Actions
    //
    // The iOS Share Extension copies items into the App Group container
    // and appends a PendingShareAction record here. The main app drains
    // the queue on `applicationDidBecomeActive` / `.onAppear` of the
    // root view. The Share Extension target ships its own copy of these
    // types in `EnterSpaceShare/ShareInbox.swift` so it doesn't have to
    // pull in the rest of SharedData's dep graph.

    public enum PendingShareActionKind: String, Codable {
        case openInCodeEditor
        case openInMediaGallery
        case openMediaGalleryFolder
        case addFolderBookmark
        case saveToRemote
        case secureDropSend
        /// Open Time Portal at the version history of the shared path. The
        /// dispatcher resolves the shared file's original path to its covering
        /// ScheduledSync and opens the Time Portal at that sync's backup-dir.
        case openInTimePortal
    }

    public struct PendingShareAction: Codable, Equatable {
        public let kind: PendingShareActionKind
        public let localPath: String
        /// Security-scoped bookmark (base64) when the share extension
        /// captured an in-place URL (Files.app, drag from Finder). The
        /// host app resolves it to re-grant scope to the original
        /// location instead of acting on an inbox copy. Photos / data
        /// attachments leave this nil.
        public let bookmarkBase64: String?
        public let displayName: String
        public let isDirectory: Bool
        public let createdAt: Date

        public init(kind: PendingShareActionKind,
                    localPath: String,
                    bookmarkBase64: String? = nil,
                    displayName: String,
                    isDirectory: Bool,
                    createdAt: Date = Date()) {
            self.kind = kind
            self.localPath = localPath
            self.bookmarkBase64 = bookmarkBase64
            self.displayName = displayName
            self.isDirectory = isDirectory
            self.createdAt = createdAt
        }
    }

    private static let pendingShareActionsKey = "pendingShareActions"

    static func appendPendingShareAction(_ action: PendingShareAction) {
        defaultsGroup?.synchronize()
        var current = readPendingShareActions()
        current.append(action)
        writePendingShareActions(current)
    }

    static func drainPendingShareActions() -> [PendingShareAction] {
        defaultsGroup?.synchronize()
        let current = readPendingShareActions()
        guard !current.isEmpty else { return [] }
        defaultsGroup?.removeObject(forKey: pendingShareActionsKey)
        defaultsGroup?.synchronize()
        return current
    }

    /// Read-only inspection of the queued share actions' source paths
    /// without draining. Used by the macOS URL handler to know which
    /// inbound file URLs are share-extension Launch-Services handoffs
    /// (so we retain their security scope before the drain runs).
    static func peekPendingShareActionPaths() -> [String] {
        defaultsGroup?.synchronize()
        return readPendingShareActions().map { $0.localPath }
    }

    // MARK: - Time Portal eligibility cache (mirror of ShareInbox API)
    //
    // Published by the host app every time scheduled syncs change. Carries the
    // set of LOCAL source paths covered by an enabled sync with backup-dir on
    // (i.e. there's a `.previous-versions` tree on the destination). The share
    // extensions read this via the matching `ShareInbox.timePortalEligibleSourcePaths()`
    // helper to gate display of the "Open in Time Portal" action.
    // We mirror the API on SharedData so the main-app target can call it
    // without depending on the EnterSpaceShare target's source files.

    private static let timePortalEligiblePathsKey = "timePortalEligibleSourcePaths"

    static func setTimePortalEligibleSourcePaths(_ paths: [String]) {
        defaultsGroup?.set(paths, forKey: timePortalEligiblePathsKey)
        defaultsGroup?.synchronize()
    }

    static func timePortalEligibleSourcePaths() -> [String] {
        defaultsGroup?.synchronize()
        return defaultsGroup?.stringArray(forKey: timePortalEligiblePathsKey) ?? []
    }

    private static func readPendingShareActions() -> [PendingShareAction] {
        guard let data = defaultsGroup?.data(forKey: pendingShareActionsKey) else { return [] }
        return (try? JSONDecoder().decode([PendingShareAction].self, from: data)) ?? []
    }

    private static func writePendingShareActions(_ actions: [PendingShareAction]) {
        guard let data = try? JSONEncoder().encode(actions) else { return }
        defaultsGroup?.set(data, forKey: pendingShareActionsKey)
        defaultsGroup?.synchronize()
    }

    static func shareInboxDirectory() -> URL? {
        guard let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id
        ) else { return nil }
        let dir = base.appendingPathComponent("ShareInbox", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    // MARK: - Debug Mode

    /// When enabled, heavy diagnostic logging is written for sync stall investigation.
    /// Defaults to false — enable via Developer Mode in settings.
    static var debugModeEnabled: Bool {
        get {
            defaultsGroup?.bool(forKey: "debugModeEnabled") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "debugModeEnabled")
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Preview Mode (Hidden Remotes for Testing)

    /// Preview mode is active (hide/show remotes for testing)
    static var previewModeEnabled: Bool {
        get {
            defaultsGroup?.bool(forKey: "previewModeEnabled") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "previewModeEnabled")
            defaultsGroup?.synchronize()
            NotificationCenter.default.post(name: .developerModeChanged, object: nil)
        }
    }

    /// Set of remote names that are hidden in preview mode
    static var hiddenRemoteNames: Set<String> {
        get {
            if let array = defaultsGroup?.array(forKey: "hiddenRemoteNames") as? [String] {
                return Set(array)
            }
            return []
        } set {
            defaultsGroup?.set(Array(newValue), forKey: "hiddenRemoteNames")
            defaultsGroup?.synchronize()
        }
    }

    /// Remotes the user has switched OFF from surfacing as a filesystem at all.
    ///
    /// Stored as the set of DISABLED names rather than enabled ones so that a
    /// remote with no entry is exposed — no migration, and a remote added on
    /// another device arrives visible.
    ///
    /// This is the master switch behind the provider icon in the storage list.
    /// It is deliberately separate from `enabledRemotes`, which is the File
    /// Provider domain's membership list and is DERIVED (see
    /// `filesystemExposureChanged`): the Finder Integration picker rewrites
    /// `enabledRemotes` whenever the mode changes, so it cannot also carry the
    /// user's on/off intent — an FSKit-only remote is deliberately absent from
    /// it while still being very much exposed.
    static var filesystemDisabledRemoteNames: Set<String> {
        get {
            if EnterSpaceScreenshotMode.isActive { return [] }
            defaultsGroup?.synchronize()
            if let array = defaultsGroup?.array(forKey: "filesystemDisabledRemoteNames") as? [String] {
                return Set(array)
            }
            return []
        } set {
            if EnterSpaceScreenshotMode.isActive { return }
            defaultsGroup?.set(Array(newValue), forKey: "filesystemDisabledRemoteNames")
            defaultsGroup?.synchronize()
        }
    }

    /// Whether `remoteName` surfaces as a filesystem at all. The integration
    /// mode decides WHERE it surfaces; this decides WHETHER.
    static func remoteIsFilesystemExposed(_ remoteName: String) -> Bool {
        !filesystemDisabledRemoteNames.contains(remoteName)
    }

    /// Set the master switch and bring `enabledRemotes` back in line with it.
    ///
    /// `enabledRemotes` is what the File Provider extension reads, so it has to
    /// end up as exactly "exposed AND the mode uses the File Provider".
    static func setRemoteFilesystemExposed(_ exposed: Bool, for remoteName: String) {
        var disabled = filesystemDisabledRemoteNames
        if exposed { disabled.remove(remoteName) } else { disabled.insert(remoteName) }
        filesystemDisabledRemoteNames = disabled
        reconcileEnabledRemotes(for: remoteName)
    }

    /// Recompute one remote's File Provider membership from the master switch
    /// and its integration mode. Call after either input changes.
    static func reconcileEnabledRemotes(for remoteName: String) {
        #if !os(tvOS)
        let shouldBeEnabled = remoteIsFilesystemExposed(remoteName)
            && filesystemIntegrationMode(for: remoteName).usesFileProvider
        var enabled = enabledRemotes
        let isEnabled = enabled.contains(remoteName)
        if shouldBeEnabled, !isEnabled {
            enabled.append(remoteName)
        } else if !shouldBeEnabled, isEnabled {
            enabled.removeAll { $0 == remoteName }
        } else {
            return
        }
        enabledRemotes = enabled
        #endif
    }

    /// Check if a remote should be hidden (hidden unless preview/developer mode is active)
    static func isRemoteHidden(_ remoteName: String) -> Bool {
        if EnterSpaceScreenshotMode.isActive { return false }  // skip KVS-backed hidden list
        return !previewModeEnabled && hiddenSetContains(remoteName)
    }

    /// Membership test against the hidden-remote set that is ROBUST to the
    /// `__device_<uuid>__` prefix. A locally-backed storage location is stored
    /// in `hiddenRemoteNames` under one name form (e.g. the device-prefixed
    /// rclone remote) while a watch-sync selection / browse path may reference
    /// the same location under its display name (prefix stripped) — an exact
    /// `contains` then misses, so a hidden source's media synced to the watch
    /// arrived tagged `hidden=false` (886 bug: nested folder from hidden "B2"
    /// showed unhidden on the watch). Compare prefix-stripped on BOTH sides, the
    /// way `versioningConfig(for:)` already does, so either name form matches.
    static func hiddenSetContains(_ remoteName: String) -> Bool {
        let set = hiddenRemoteNames
        if set.contains(remoteName) { return true }
        let stripped = stripDevicePrefix(from: remoteName)
        return set.contains { stripDevicePrefix(from: $0) == stripped }
    }

    /// PREVIEW-MODE-INDEPENDENT membership check: is this remote part of the
    /// hidden set AT ALL, regardless of whether preview/developer mode is
    /// currently revealing it?
    ///
    /// `isRemoteHidden` answers "should the UI hide this *right now*", which is
    /// FALSE while preview mode is on — exactly the state the user is in when
    /// they browse a hidden folder to Sync it to the watch. Using that gate to
    /// tag watch-manifest entries meant hidden-source items synced with
    /// `hidden=false` and could never be gated on the watch (PRIORITY 2). This
    /// method answers the DURABLE question "is this a hidden-SOURCE remote",
    /// which is what the watch-sync pipeline must persist into each manifest
    /// entry's `hidden` flag.
    static func isRemoteHiddenSource(_ remoteName: String) -> Bool {
        if EnterSpaceScreenshotMode.isActive { return false }  // skip KVS-backed hidden list
        return hiddenSetContains(remoteName)
    }

    /// Toggle hidden state for a remote
    static func toggleRemoteHidden(_ remoteName: String) {
        var hidden = hiddenRemoteNames
        if hidden.contains(remoteName) {
            hidden.remove(remoteName)
        } else {
            hidden.insert(remoteName)
            // Also disable file provider state when hiding a remote
            var enabled = enabledRemotes
            if let index = enabled.firstIndex(of: remoteName) {
                enabled.remove(at: index)
                enabledRemotes = enabled
            }
        }
        hiddenRemoteNames = hidden
    }

    // MARK: - Secure Drop Preferences

    static var lastSecureDropRemote: String? {
        get { defaultsGroup?.string(forKey: "lastSecureDropRemote") }
        set {
            defaultsGroup?.set(newValue, forKey: "lastSecureDropRemote")
            defaultsGroup?.synchronize()
        }
    }

    static var lastSecureDropPath: String? {
        get { defaultsGroup?.string(forKey: "lastSecureDropPath") }
        set {
            defaultsGroup?.set(newValue, forKey: "lastSecureDropPath")
            defaultsGroup?.synchronize()
        }
    }

    /// Set of scheduled sync IDs that are hidden in preview mode
    static var hiddenScheduledSyncIDs: Set<String> {
        get {
            if let array = defaultsGroup?.array(forKey: "hiddenScheduledSyncIDs") as? [String] {
                return Set(array)
            }
            return []
        } set {
            defaultsGroup?.set(Array(newValue), forKey: "hiddenScheduledSyncIDs")
            defaultsGroup?.synchronize()
        }
    }

    /// Check if a scheduled sync should be hidden
    static func isScheduledSyncHidden(_ syncID: String) -> Bool {
        return !previewModeEnabled && hiddenScheduledSyncIDs.contains(syncID)
    }

    /// Toggle hidden state for a scheduled sync
    static func toggleScheduledSyncHidden(_ syncID: String) {
        var hidden = hiddenScheduledSyncIDs
        if hidden.contains(syncID) {
            hidden.remove(syncID)
        } else {
            hidden.insert(syncID)
        }
        hiddenScheduledSyncIDs = hidden
    }

    /// Set of local bookmark IDs that are hidden in preview mode
    static var hiddenBookmarkIDs: Set<String> {
        get {
            if let array = defaultsGroup?.array(forKey: "hiddenBookmarkIDs") as? [String] {
                return Set(array)
            }
            return []
        } set {
            defaultsGroup?.set(Array(newValue), forKey: "hiddenBookmarkIDs")
            defaultsGroup?.synchronize()
        }
    }

    /// Check if a bookmark should be hidden
    static func isBookmarkHidden(_ bookmarkID: String) -> Bool {
        return !previewModeEnabled && hiddenBookmarkIDs.contains(bookmarkID)
    }

    /// Toggle hidden state for a bookmark
    static func toggleBookmarkHidden(_ bookmarkID: String) {
        var hidden = hiddenBookmarkIDs
        if hidden.contains(bookmarkID) {
            hidden.remove(bookmarkID)
        } else {
            hidden.insert(bookmarkID)
        }
        hiddenBookmarkIDs = hidden
    }

    // MARK: - Time Portal / Remote Versioning

    /// Storage key for remote versioning configurations
    private static let remoteVersioningConfigsKey = "remoteVersioningConfigs"
    private static let remoteFilesystemConfigsKey = "remoteFilesystemConfigs"

    /// iCloud key-value store for syncing settings across devices
    private static var iCloudStore: NSUbiquitousKeyValueStore {
        #if DEBUG
        if let testKVS = testStoresOverride?.kvs { return testKVS }
        #endif
        return .gatedDefault
    }

    /// Strip device prefix from a remote name if present. Defined OUTSIDE the
    /// `#if !os(tvOS)` versioning block below because tvOS's `hiddenSetContains`
    /// calls it too — leaving it inside broke the tvOS build.
    /// Device prefixes have the format: __device_<uuid>__
    private static func stripDevicePrefix(from remoteName: String) -> String {
        guard remoteName.hasPrefix("__device_") else {
            return remoteName
        }
        // Find the closing "__" after "__device_"
        let searchStart = remoteName.index(remoteName.startIndex, offsetBy: 9)
        guard let closingRange = remoteName.range(of: "__", range: searchStart..<remoteName.endIndex) else {
            return remoteName
        }
        return String(remoteName[closingRange.upperBound...])
    }

    #if !os(tvOS)
    /// Get all remote versioning configurations (synced via iCloud)
    static var remoteVersioningConfigs: [RemoteVersioningConfig] {
        get {
            #if FILE_PROVIDER_EXTENSION
            // In FPE context, ALWAYS use local UserDefaults (App Group)
            // iCloud KV store is not reliably synced in extensions and may return stale data
            // App Group UserDefaults is immediately synced between main app and FPE
            defaultsGroup?.synchronize()
            if let data = defaultsGroup?.data(forKey: remoteVersioningConfigsKey) {
                do {
                    let configs = try JSONDecoder().decode([RemoteVersioningConfig].self, from: data)
                    print("[SharedData-FPE] Loaded \(configs.count) versioning configs from local UserDefaults")
                    return configs
                } catch {
                    print("[SharedData-FPE] Failed to decode versioning configs from local: \(error)")
                }
            }
            print("[SharedData-FPE] No versioning configs found in local UserDefaults")
            return []
            #else
            // In main app context, try iCloud first for cross-device sync
            iCloudStore.synchronize()
            if let data = iCloudStore.data(forKey: remoteVersioningConfigsKey) {
                do {
                    let configs = try JSONDecoder().decode([RemoteVersioningConfig].self, from: data)
                    return configs
                } catch {
                    print("[SharedData] Failed to decode versioning configs from iCloud: \(error)")
                }
            }

            // Fall back to local UserDefaults
            defaultsGroup?.synchronize()
            if let data = defaultsGroup?.data(forKey: remoteVersioningConfigsKey) {
                do {
                    let configs = try JSONDecoder().decode([RemoteVersioningConfig].self, from: data)
                    // Migrate to iCloud, unless the empty read above only means the
                    // daemon is silent: this copy could overwrite a newer one.
                    if !ICloudKVSGate.shouldAvoidOnThisThread,
                       let encodedData = try? JSONEncoder().encode(configs) {
                        iCloudStore.set(encodedData, forKey: remoteVersioningConfigsKey)
                        iCloudStore.synchronize()
                    }
                    return configs
                } catch {
                    print("[SharedData] Failed to decode versioning configs from local: \(error)")
                }
            }

            return []
            #endif
        }
        set {
            do {
                let data = try JSONEncoder().encode(newValue)
                // Save to iCloud
                iCloudStore.set(data, forKey: remoteVersioningConfigsKey)
                iCloudStore.synchronize()
                // Also save to local as backup
                defaultsGroup?.set(data, forKey: remoteVersioningConfigsKey)
                defaultsGroup?.synchronize()
                print("[SharedData] Saved \(newValue.count) versioning configs to iCloud and local")
            } catch {
                print("[SharedData] Failed to encode versioning configs: \(error)")
            }
        }
    }

    /// Get versioning config for a specific remote
    /// Checks both the exact name and the display name (with device prefix stripped)
    static func versioningConfig(for remoteName: String) -> RemoteVersioningConfig? {
        // First try exact match
        if let config = remoteVersioningConfigs.first(where: { $0.remoteName == remoteName }) {
            return config
        }

        // Try matching with display name (strip device prefix from both)
        let displayName = stripDevicePrefix(from: remoteName)
        return remoteVersioningConfigs.first { config in
            let configDisplayName = stripDevicePrefix(from: config.remoteName)
            return configDisplayName == displayName || config.remoteName == displayName
        }
    }

    /// Check if versioning is enabled for a remote
    static func isVersioningEnabled(for remoteName: String) -> Bool {
        return versioningConfig(for: remoteName)?.enabled ?? false
    }

    /// Enable or update versioning for a remote
    static func setVersioningConfig(_ config: RemoteVersioningConfig) {
        var configs = remoteVersioningConfigs
        if let index = configs.firstIndex(where: { $0.remoteName == config.remoteName }) {
            configs[index] = config
        } else {
            configs.append(config)
        }
        remoteVersioningConfigs = configs
    }

    /// Disable versioning for a remote
    static func disableVersioning(for remoteName: String) {
        var configs = remoteVersioningConfigs
        if let index = configs.firstIndex(where: { $0.remoteName == remoteName }) {
            configs[index].enabled = false
            remoteVersioningConfigs = configs
        }
    }

    /// Remove versioning config for a remote
    static func removeVersioningConfig(for remoteName: String) {
        var configs = remoteVersioningConfigs
        configs.removeAll { $0.remoteName == remoteName }
        remoteVersioningConfigs = configs
    }

    /// Get all remotes with versioning enabled
    static var remotesWithVersioningEnabled: [String] {
        return remoteVersioningConfigs.filter { $0.enabled }.map { $0.remoteName }
    }

    // MARK: - Per-Remote Filesystem Integration (FPE / FSKit / Both)

    /// Per-remote filesystem-integration configs (synced via iCloud, mirrors versioning).
    /// Absent entries are treated as `.fpe` (the default) by `filesystemIntegrationMode(for:)`.
    static var remoteFilesystemConfigs: [RemoteFilesystemIntegrationConfig] {
        get {
            #if FILE_PROVIDER_EXTENSION
            // Extensions read the App Group store directly — iCloud KVS is unreliable here.
            defaultsGroup?.synchronize()
            if let data = defaultsGroup?.data(forKey: remoteFilesystemConfigsKey) {
                if let configs = try? JSONDecoder().decode([RemoteFilesystemIntegrationConfig].self, from: data) {
                    return configs
                }
            }
            return []
            #else
            iCloudStore.synchronize()
            if let data = iCloudStore.data(forKey: remoteFilesystemConfigsKey) {
                if let configs = try? JSONDecoder().decode([RemoteFilesystemIntegrationConfig].self, from: data) {
                    return configs
                }
            }
            defaultsGroup?.synchronize()
            if let data = defaultsGroup?.data(forKey: remoteFilesystemConfigsKey) {
                if let configs = try? JSONDecoder().decode([RemoteFilesystemIntegrationConfig].self, from: data) {
                    // Migrate to iCloud, unless the empty read above only means the
                    // daemon is silent: this copy could overwrite a newer one.
                    if !ICloudKVSGate.shouldAvoidOnThisThread,
                       let encoded = try? JSONEncoder().encode(configs) {
                        iCloudStore.set(encoded, forKey: remoteFilesystemConfigsKey)
                        iCloudStore.synchronize()
                    }
                    return configs
                }
            }
            return []
            #endif
        }
        set {
            do {
                let data = try JSONEncoder().encode(newValue)
                iCloudStore.set(data, forKey: remoteFilesystemConfigsKey)
                iCloudStore.synchronize()
                defaultsGroup?.set(data, forKey: remoteFilesystemConfigsKey)
                defaultsGroup?.synchronize()
            } catch {
                print("[SharedData] Failed to encode filesystem configs: \(error)")
            }
        }
    }

    /// Filesystem-integration config for a remote (exact name, then device-prefix-stripped).
    static func filesystemIntegrationConfig(for remoteName: String) -> RemoteFilesystemIntegrationConfig? {
        if let config = remoteFilesystemConfigs.first(where: { $0.remoteName == remoteName }) {
            return config
        }
        let displayName = stripDevicePrefix(from: remoteName)
        return remoteFilesystemConfigs.first { config in
            let configDisplayName = stripDevicePrefix(from: config.remoteName)
            return configDisplayName == displayName || config.remoteName == displayName
        }
    }

    /// Resolved integration mode for a remote. Defaults to `.fpe` when unconfigured.
    static func filesystemIntegrationMode(for remoteName: String) -> FilesystemIntegrationMode {
        return filesystemIntegrationConfig(for: remoteName)?.mode ?? .fpe
    }

    /// Insert or update a remote's filesystem-integration config.
    static func setFilesystemIntegrationConfig(_ config: RemoteFilesystemIntegrationConfig) {
        var configs = remoteFilesystemConfigs
        if let index = configs.firstIndex(where: { $0.remoteName == config.remoteName }) {
            configs[index] = config
        } else {
            configs.append(config)
        }
        remoteFilesystemConfigs = configs
    }

    /// Set a remote's integration mode, creating a config if needed.
    static func setFilesystemIntegrationMode(_ mode: FilesystemIntegrationMode, for remoteName: String) {
        var config = filesystemIntegrationConfig(for: remoteName) ?? RemoteFilesystemIntegrationConfig(remoteName: remoteName)
        config.mode = mode
        setFilesystemIntegrationConfig(config)
    }

    /// Remove a remote's filesystem-integration config (reverts it to the `.fpe` default).
    static func removeFilesystemIntegrationConfig(for remoteName: String) {
        var configs = remoteFilesystemConfigs
        configs.removeAll { $0.remoteName == remoteName }
        remoteFilesystemConfigs = configs
    }

    /// `configs` with every entry for `oldName` re-keyed to `newName`.
    ///
    /// Configs are keyed by the INTERNAL remote name, so without this a renamed
    /// remote lost its Finder Integration mode (falling back to File Provider)
    /// and the FSKit volume kept asking the bridge for a name that no longer
    /// exists — the folder could not follow the rename.
    nonisolated static func renamingRemote(
        in configs: [RemoteFilesystemIntegrationConfig], from oldName: String, to newName: String
    ) -> [RemoteFilesystemIntegrationConfig] {
        guard oldName != newName, configs.contains(where: { $0.remoteName == oldName }) else {
            return configs
        }
        // A stale entry already under the new name would shadow the moved one.
        return configs
            .filter { $0.remoteName != newName }
            .map { config in
                guard config.remoteName == oldName else { return config }
                var moved = config
                moved.remoteName = newName
                return moved
            }
    }

    /// Deleted remotes whose Finder/Files folders the extension has yet to report as
    /// deleted. The app adds to this and the extension's working set drains it.
    static var fileProviderRemovedRemotes: [String] {
        get {
            defaultsGroup?.synchronize()
            return defaultsGroup?.stringArray(forKey: "fpeRemovedRemotes") ?? []
        }
        set {
            defaultsGroup?.set(newValue, forKey: "fpeRemovedRemotes")
            defaultsGroup?.synchronize()
        }
    }

    /// Folders (File Provider identifiers) the app changed itself. The extension's
    /// working set drains this and re-lists them at once, so Files shows the change
    /// without waiting for the next scheduled check.
    static var fileProviderChangedFolders: [String] {
        get {
            defaultsGroup?.synchronize()
            return defaultsGroup?.stringArray(forKey: "fpeChangedFolders") ?? []
        }
        set {
            defaultsGroup?.set(newValue, forKey: "fpeChangedFolders")
            defaultsGroup?.synchronize()
        }
    }

    /// Drop deleted remotes from the File Provider list and clear their filesystem
    /// settings, so a new remote that reuses the name starts clean. Also queues their
    /// folders for removal from Finder/Files.
    static func forgetDeletedRemotes(_ names: [String]) {
        guard !names.isEmpty else { return }
        let gone = Set(names)
        enabledRemotes = enabledRemotes.filter { !gone.contains($0) }

        let configs = remoteFilesystemConfigs
        let kept = configs.filter { !gone.contains($0.remoteName) }
        if kept != configs { remoteFilesystemConfigs = kept }

        let disabled = filesystemDisabledRemoteNames
        if !disabled.isDisjoint(with: gone) { filesystemDisabledRemoteNames = disabled.subtracting(gone) }

        let queued = fileProviderRemovedRemotes
        fileProviderRemovedRemotes = queued + names.filter { !queued.contains($0) }
    }

    /// Carry a remote's filesystem settings (integration mode, master switch,
    /// File Provider membership) over to its new name after a rename.
    static func renameRemoteFilesystemSettings(from oldName: String, to newName: String) {
        guard oldName != newName else { return }
        let configs = remoteFilesystemConfigs
        let moved = renamingRemote(in: configs, from: oldName, to: newName)
        if moved != configs { remoteFilesystemConfigs = moved }

        var disabled = filesystemDisabledRemoteNames
        if disabled.remove(oldName) != nil {
            disabled.insert(newName)
            filesystemDisabledRemoteNames = disabled
        }

        var enabled = enabledRemotes
        if let index = enabled.firstIndex(of: oldName) {
            enabled[index] = newName
            var seen = Set<String>()
            enabledRemotes = enabled.filter { seen.insert($0).inserted }
        }
    }

    /// All remotes whose resolved mode mounts a native FSKit volume (`.fskit` or `.both`).
    static var remotesWithFSKitEnabled: [String] {
        return remoteFilesystemConfigs.filter { $0.mode.usesFSKit }.map { $0.remoteName }
    }
    #endif // !os(tvOS)

    // MARK: - Shared Remote Loading & Filtering

    /// Load and filter remotes for display in location pickers.
    /// This applies the same filtering as the main remotes tab:
    /// 1. Filters out device-specific remotes that don't belong to this device
    /// 2. Filters out hidden remotes when developer mode is inactive
    /// 3. Parses proper remote types for provider icons
    ///
    /// Use this function instead of manually loading/filtering remotes to ensure consistency.
    static func loadFilteredRemotesForDisplay() -> [Remote] {
        let isDeveloperModeActive = previewModeEnabled
        let hiddenRemotes = hiddenRemoteNames

        guard let config = try? DirectRcloneInterface.shared.loadConfig(),
              let remoteNames = try? DirectRcloneInterface.shared.getRemotes() else {
            return []
        }

        var filteredRemotes: [Remote] = []

        for name in remoteNames {
            // Filter out auto-created combine remotes used by serves
            if name.hasPrefix(".enter-space-serve-") { continue }

            // Filter out device-specific remotes that don't belong to this device
            if DeviceIdentifier.isDeviceSpecificRemote(name) {
                guard DeviceIdentifier.shared.belongsToThisDevice(name) else {
                    continue  // Skip remotes from other devices
                }
            }

            // Filter out hidden remotes unless developer mode is active
            if !isDeveloperModeActive && hiddenRemotes.contains(name) {
                continue
            }

            // Pickers and widgets show what is inside, so a locked remote is
            // left out of them. The storage list, which unlocks, is separate.
            #if !os(tvOS)
            if ESLockdown.isLocked(name) { continue }
            #endif

            let remoteType = parseRemoteType(from: config, remoteName: name) ?? "unknown"
            var remote = Remote(type: remoteType)
            remote.name = name
            filteredRemotes.append(remote)
        }

        return filteredRemotes
    }

    /// Parse remote type from rclone config string
    static func parseRemoteType(from config: String, remoteName: String) -> String? {
        let lines = config.components(separatedBy: "\n")
        var inRemoteSection = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let sectionName = String(trimmed.dropFirst().dropLast())
                inRemoteSection = (sectionName == remoteName)
                continue
            }

            if inRemoteSection && trimmed.hasPrefix("type") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    return parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    // MARK: - Google Own-Credentials Audit

    /// Result cache, refreshed asynchronously from rclone's DECRYPTED config
    /// (config/dump). The on-disk rclone.conf may be encrypted
    /// (RCLONE_ENCRYPT_V0), so parsing the file directly would silently find
    /// nothing — only rclone itself can read the values.
    nonisolated(unsafe) private static var googleCredAuditNames: Set<String> = []
    private static let googleCredAuditLock = NSLock()

    /// Posted after refreshGoogleCredentialAudit updates the cache, so rows
    /// showing the warning can re-render.
    static let googleCredAuditUpdated = Notification.Name("EnterSpace.googleCredAuditUpdated")

    /// Names of Google Drive / Google Photos remotes that still ride on
    /// rclone's shared default OAuth credentials (no client_id/client_secret
    /// of their own) OR that saved new credentials but haven't completed a
    /// fresh OAuth grant under them — storing keys is only half the
    /// migration; the token must be re-minted with the new client.
    /// Synchronous cached read — call refreshGoogleCredentialAudit() when
    /// remotes load or change.
    static func googleRemotesMissingOwnCredentials() -> Set<String> {
        googleCredAuditLock.lock()
        let names = googleCredAuditNames
        googleCredAuditLock.unlock()
        return names.union(googleReauthPendingRemotes())
    }

    /// Cached at each config audit — readable from extensions.
    static func supportsFileRequestsCached(remote: String) -> Bool {
        (defaultsGroup?.stringArray(forKey: "fileRequestCapableRemotes") ?? []).contains(remote)
    }

    // MARK: Google re-auth pending flags

    private static let googleReauthPendingKey = "googleReauthPendingRemotes"

    /// Remotes that saved new Google credentials but haven't yet completed
    /// the browser re-auth that mints a token under them.
    static func googleReauthPendingRemotes() -> Set<String> {
        Set(defaultsGroup?.stringArray(forKey: googleReauthPendingKey) ?? [])
    }

    static func setGoogleReauthPending(_ remoteName: String, _ pending: Bool) {
        var names = googleReauthPendingRemotes()
        if pending { names.insert(remoteName) } else { names.remove(remoteName) }
        defaultsGroup?.set(Array(names).sorted(), forKey: googleReauthPendingKey)
        defaultsGroup?.synchronize()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: googleCredAuditUpdated, object: nil)
        }
    }

    /// Refresh the audit from rclone's decrypted config (one RC round-trip).
    static func refreshGoogleCredentialAudit() {
        Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, error in
            guard error == nil,
                  let json = config,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
                return
            }
            var names: Set<String> = []
            var fileRequestCapable: [String] = []
            for (name, params) in dict {
                let type = ((params["type"] as? String) ?? "").lowercased()
                // Cache which remotes can host file-request links so the File
                // Provider extension can gate its "Request Files" action
                // without needing the (possibly encrypted) config itself.
                // Every remote qualifies now: backends without a native
                // upload API use the P2P (WebRTC direct-to-app) path.
                fileRequestCapable.append(name)
                guard ["drive", "google photos", "googlephotos"].contains(type) else { continue }
                let clientId = ((params["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                let clientSecret = ((params["client_secret"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if clientId.isEmpty || clientSecret.isEmpty {
                    names.insert(name)
                }
            }
            defaultsGroup?.set(fileRequestCapable.sorted(), forKey: "fileRequestCapableRemotes")
            googleCredAuditLock.lock()
            let changed = names != googleCredAuditNames
            googleCredAuditNames = names
            googleCredAuditLock.unlock()
            if changed {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: googleCredAuditUpdated, object: nil)
                }
            }
        }
    }

    // MARK: - Local Bookmark Remote Detection

    /// Names of remotes whose alias/crypt chain bottoms out at a local
    /// filesystem path, refreshed asynchronously from rclone's DECRYPTED
    /// config (config/dump). The on-disk rclone.conf may be encrypted
    /// (RCLONE_ENCRYPT_V0), so parsing the file directly would silently find
    /// nothing and every remote would look non-local — wrongly allowing FPE
    /// for local-bookmark remotes. Keyed by the conf file's modification date
    /// so external config rewrites (sync, edits) invalidate the cache.
    nonisolated(unsafe) private static var localPathRemoteNames: Set<String> = []
    nonisolated(unsafe) private static var localPathAuditConfMtime: Date?
    nonisolated(unsafe) private static var localPathAuditPopulated = false
    nonisolated(unsafe) private static var localPathAuditInFlight = false
    private static let localPathAuditLock = NSLock()

    /// Posted after refreshLocalPathAudit updates the cache, so FPE toggles
    /// gated on remotePointsToLocalPath can re-render.
    static let localPathAuditUpdated = Notification.Name("EnterSpace.localPathAuditUpdated")

    /// The RC server's config copy — the file whose contents config/dump
    /// reflects (encrypted when conf-encryption is on).
    private static var rcServerConfPath: String? {
        #if DEBUG
        if let testRcServerConfURL { return testRcServerConfURL.path }
        #endif
        #if os(tvOS)
        return TVStorage.cachesDirectory.appendingPathComponent("rclone.conf").path
        #else
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Documents/rclone.conf").path
        #endif
    }

    #if DEBUG
    /// Unit tests only: the file standing in for `<group>/Documents/rclone.conf`.
    nonisolated(unsafe) static var testRcServerConfURL: URL?

    /// Unit tests only: forget what the two config audits cached. Both caches are
    /// process-wide, and both announce only a CHANGE, so a test that waits for the
    /// announcement hangs when an earlier test (a hosted view, say) already cached
    /// the same answer.
    static func resetAuditCachesForTesting() {
        localPathAuditLock.lock()
        localPathRemoteNames = []
        localPathAuditConfMtime = nil
        localPathAuditPopulated = false
        localPathAuditLock.unlock()
        googleCredAuditLock.lock()
        googleCredAuditNames = []
        googleCredAuditLock.unlock()
    }
    #endif

    /// On iOS the File Provider extension serves remotes that are, or wrap, a folder on this
    /// device (a linked local folder or a USB drive): it resolves the app's saved folder
    /// bookmarks itself. Verified on device with a crypt over a local folder (300 MB video
    /// and photos). Elsewhere (macOS) local folders go through the FSKit volume instead.
    static var fileProviderServesLocalFolders: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    private static func rcServerConfMtime() -> Date? {
        guard let path = rcServerConfPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// Checks if a remote ultimately points to a local filesystem path (via alias/crypt chain)
    /// This is used to prevent enabling FPE for remotes that rely on security-scoped bookmarks
    /// which the FPE cannot access.
    /// Returns true if the remote chains down to a local path, false otherwise.
    /// Synchronous cached read; kicks off an async refresh when the cache is
    /// cold or the conf file changed underneath it.
    static func remotePointsToLocalPath(_ remoteName: String) -> Bool {
        let mtime = rcServerConfMtime()

        localPathAuditLock.lock()
        let cacheValid = localPathAuditPopulated && localPathAuditConfMtime == mtime
        let cached = localPathRemoteNames
        localPathAuditLock.unlock()

        if cacheValid {
            return cached.contains(remoteName)
        }

        refreshLocalPathAudit()

        // Until the refresh lands, a plaintext conf can still be parsed
        // directly (the pre-cache behavior). An encrypted conf can't be read
        // here — serve the last cached result (empty on a cold start) and let
        // localPathAuditUpdated re-render call sites with the real answer.
        guard let configPath = rcServerConfPath,
              let configContent = try? String(contentsOfFile: configPath, encoding: .utf8),
              !RcloneConfCrypto.isEncrypted(configContent) else {
            return cached.contains(remoteName)
        }
        return remoteChainsToLocalPath(remoteName, in: parseRemoteSections(configContent))
    }

    /// Refresh the audit from rclone's decrypted config (one RC round-trip).
    static func refreshLocalPathAudit() {
        // Capture the mtime BEFORE the dump: if the conf is rewritten while
        // the request is in flight, the stored key won't match and the next
        // read re-triggers a refresh.
        let mtime = rcServerConfMtime()

        localPathAuditLock.lock()
        if localPathAuditInFlight {
            localPathAuditLock.unlock()
            return
        }
        localPathAuditInFlight = true
        localPathAuditLock.unlock()

        Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, error in
            let parsed = error == nil ? parseConfigDump(config) : nil

            guard let remotes = parsed else {
                localPathAuditLock.lock()
                localPathAuditInFlight = false
                localPathAuditLock.unlock()
                return
            }

            var names: Set<String> = []
            for name in remotes.keys where remoteChainsToLocalPath(name, in: remotes) {
                names.insert(name)
            }

            localPathAuditLock.lock()
            localPathAuditInFlight = false
            let changed = names != localPathRemoteNames
            localPathRemoteNames = names
            localPathAuditConfMtime = mtime
            localPathAuditPopulated = true
            localPathAuditLock.unlock()

            if changed {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: localPathAuditUpdated, object: nil)
                }
            }
        }
    }

    /// Parse a `config/dump` reply (remote name → parameters JSON) into
    /// string parameters. nil when the reply is missing or malformed.
    static func parseConfigDump(_ json: String?) -> [String: [String: String]]? {
        guard let json,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            return nil
        }
        var remotes: [String: [String: String]] = [:]
        for (name, params) in dict {
            remotes[name] = params.compactMapValues { $0 as? String }
        }
        return remotes
    }

    /// rclone's DECRYPTED view of every remote, from the RC server. Unlike
    /// the on-disk conf this is readable when conf encryption is on. nil when
    /// the server is not up or the reply could not be parsed.
    static func decryptedRemoteSections(timeout: TimeInterval = 30) async -> [String: [String: String]]? {
        await withCheckedContinuation { continuation in
            Rclone.getInstance().request(queryString: "config/dump", timeout: timeout) { config, error in
                continuation.resume(returning: error == nil ? parseConfigDump(config) : nil)
            }
        }
    }

    /// Walk a remote's alias/crypt chain the same way `remoteChainsToLocalPath`
    /// does, returning every remote passed through (itself first) and — when
    /// the chain bottoms out on this device — that local path.
    ///
    /// A crypt over a Local Folder is `crypt → __device_<id>__Folder (alias) →
    /// /path`: the folder's security-scoped bookmark belongs to the ALIAS, two
    /// hops below the remote the user switched on, so anything that has to
    /// open that bookmark first has to find it.
    static func localChain(of remoteName: String,
                           in remotes: [String: [String: String]]) -> (remotes: [String], localPath: String?) {
        var chain: [String] = []
        var currentName = remoteName
        for _ in 0..<10 {
            guard !chain.contains(currentName), let config = remotes[currentName] else { break }
            chain.append(currentName)
            guard let remoteType = config["type"], remoteType == "alias" || remoteType == "crypt",
                  let remotePath = config["remote"] else { break }
            let cleanPath = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard let colon = cleanPath.firstIndex(of: ":"), !cleanPath.hasPrefix("/") else {
                // Same rule as remoteChainsToLocalPath: no remote prefix ⇒ a path.
                return (chain, cleanPath)
            }
            currentName = String(cleanPath[..<colon])
        }
        return (chain, nil)
    }

    /// Parse INI-style rclone config text into remote name → parameters.
    static func parseRemoteSections(_ configContent: String) -> [String: [String: String]] {
        var remotes: [String: [String: String]] = [:]
        var currentRemote: String?

        for line in configContent.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Section header [RemoteName]
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                currentRemote = String(trimmed.dropFirst().dropLast())
                remotes[currentRemote!] = [:]
            }
            // Key=value pair
            else if let equalsIndex = trimmed.firstIndex(of: "="), let remote = currentRemote {
                let key = String(trimmed[..<equalsIndex]).trimmingCharacters(in: .whitespaces)
                let value = String(trimmed[trimmed.index(after: equalsIndex)...]).trimmingCharacters(in: .whitespaces)
                remotes[remote]?[key] = value
            }
        }

        return remotes
    }

    /// Trace a remote's alias/crypt chain to see whether it bottoms out at a
    /// local filesystem path.
    static func remoteChainsToLocalPath(_ remoteName: String, in remotes: [String: [String: String]]) -> Bool {
        // Trace the remote chain (max 10 hops to prevent infinite loops)
        var currentName = remoteName
        for _ in 0..<10 {
            guard let config = remotes[currentName] else {
                // Remote not found - silently return false
                return false
            }

            guard let remoteType = config["type"] else {
                // No type specified - silently return false
                return false
            }

            // If this remote doesn't have a 'remote' parameter, it's a cloud remote
            guard let remotePath = config["remote"] else {
                // Cloud remote (no chaining) - silently return false
                return false
            }

            // Clean the remote path (remove triple quotes used for paths with spaces)
            let cleanPath = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "\""))

            if remoteType == "alias" {
                // Check if this is a local path (starts with /)
                if cleanPath.hasPrefix("/") {
                    // Found local path - silently return true
                    return true
                }
                // Otherwise it's a remote reference - follow it
                if let colonIndex = cleanPath.firstIndex(of: ":") {
                    currentName = String(cleanPath[..<colonIndex])
                } else {
                    currentName = cleanPath
                }
            } else if remoteType == "crypt" {
                // Crypt remotes wrap another remote - extract the remote name
                if cleanPath.hasPrefix("/") || !cleanPath.contains(":") {
                    // Crypt wraps a bare local path (no remote prefix)
                    return true
                }
                currentName = String(cleanPath[..<cleanPath.firstIndex(of: ":")!])
            } else {
                // Other remote types (webdav, s3, sftp, etc.) - not local paths
                return false
            }
        }

        // Max hops reached - log warning only in this edge case
        print("⚠️ [LocalPathCheck] Max hops reached tracing remote '\(remoteName)'")
        return false
    }

    // MARK: - Platform Integration (macOS only)

    #if os(macOS)
    /// The macOS Platform Integration mode (Finder FPE, NFS mount, or both).
    static var platformIntegrationMode: PlatformIntegrationMode {
        get {
            if let raw = defaultsGroup?.string(forKey: "platformIntegrationMode"),
               let mode = PlatformIntegrationMode(rawValue: raw) {
                return mode
            }
            return .finder
        } set {
            defaultsGroup?.set(newValue.rawValue, forKey: "platformIntegrationMode")
            defaultsGroup?.synchronize()
        }
    }
    #endif

    // MARK: - Scheduled Sync Network Policy

    /// Skip scheduled syncs when the current network is expensive (cellular, personal hotspot)
    /// or constrained (Low Data Mode enabled). Manual syncs always run regardless.
    static var skipScheduledSyncsOnExpensiveNetwork: Bool {
        get {
            defaultsGroup?.bool(forKey: "skipScheduledSyncsOnExpensiveNetwork") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "skipScheduledSyncsOnExpensiveNetwork")
            defaultsGroup?.synchronize()
        }
    }

    /// Skip scheduled syncs when the device is running on battery power (not plugged in).
    /// Manual syncs always run regardless.
    static var skipScheduledSyncsOnBatteryPower: Bool {
        get {
            defaultsGroup?.bool(forKey: "skipScheduledSyncsOnBatteryPower") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "skipScheduledSyncsOnBatteryPower")
            defaultsGroup?.synchronize()
        }
    }

    /// Optional hosted uploader page for S3 file-request links (the upload
    /// permission travels in the link's #fragment; the page is static).
    static var fileRequestUploaderPageURL: String? {
        get {
            let value = defaultsGroup?.string(forKey: "fileRequestUploaderPageURL")
            return (value?.isEmpty ?? true) ? nil : value
        } set {
            defaultsGroup?.set(newValue ?? "", forKey: "fileRequestUploaderPageURL")
            defaultsGroup?.synchronize()
        }
    }

    /// Reduce CPU usage by limiting Go runtime cores (GOMAXPROCS), lowering transfer/checker
    /// concurrency, and setting the process QoS to .utility.
    static var reduceCPUUsage: Bool {
        get {
            defaultsGroup?.bool(forKey: "reduceCPUUsage") ?? false
        } set {
            defaultsGroup?.set(newValue, forKey: "reduceCPUUsage")
            defaultsGroup?.synchronize()
        }
    }

    // MARK: - Bandwidth Cap

    /// Daily data cap as an rclone size string (e.g. "50G", "500M"). Empty = disabled.
    static var bandwidthDailyCap: String {
        get { defaultsGroup?.string(forKey: "bandwidthDailyCap") ?? "" }
        set { defaultsGroup?.set(newValue, forKey: "bandwidthDailyCap"); defaultsGroup?.synchronize() }
    }

    /// Monthly data cap as an rclone size string (e.g. "500G", "1T"). Empty = disabled.
    static var bandwidthMonthlyCap: String {
        get { defaultsGroup?.string(forKey: "bandwidthMonthlyCap") ?? "" }
        set { defaultsGroup?.set(newValue, forKey: "bandwidthMonthlyCap"); defaultsGroup?.synchronize() }
    }

    /// Whether to show the data usage chart on the home tab. Default: true.
    static var showDataUsageChart: Bool {
        get { defaultsGroup?.object(forKey: "showDataUsageChart") as? Bool ?? true }
        set { defaultsGroup?.set(newValue, forKey: "showDataUsageChart"); defaultsGroup?.synchronize() }
    }

    /// User-assigned name for this Apple TV, shown in the per-device unlock UI.
    /// Falls back to UIDevice.current.name ("Apple TV") when unset.
    static var tvDeviceName: String? {
        get { defaultsGroup?.string(forKey: "tvDeviceName") }
        set { defaultsGroup?.set(newValue, forKey: "tvDeviceName"); defaultsGroup?.synchronize() }
    }

    /// Parse a cap string (e.g. "50G") to bytes. Returns nil if empty or unparseable.
    /// Self-contained parser — no dependency on RcloneValuePicker types so this compiles
    /// in all targets (including EnterSpaceFiles).
    static func parseCap(_ cap: String) -> Int64? {
        guard !cap.isEmpty else { return nil }
        let trimmed = cap.trimmingCharacters(in: .whitespaces)
        // Match pattern: number + optional unit suffix (B/K/M/G/T/P)
        let pattern = "^([0-9]+(\\.[0-9]+)?)([BKMGTP])?$"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let numRange = Range(match.range(at: 1), in: trimmed),
              let num = Double(trimmed[numRange]), num > 0 else { return nil }
        let unitMultiplier: Int64
        if let unitRange = Range(match.range(at: 3), in: trimmed) {
            switch trimmed[unitRange] {
            case "B": unitMultiplier = 1
            case "K": unitMultiplier = 1024
            case "M": unitMultiplier = 1024 * 1024
            case "G": unitMultiplier = 1024 * 1024 * 1024
            case "T": unitMultiplier = 1024 * 1024 * 1024 * 1024
            case "P": unitMultiplier = 1024 * 1024 * 1024 * 1024 * 1024
            default:  unitMultiplier = 1
            }
        } else {
            unitMultiplier = 1 // bare number = bytes
        }
        return Int64(num * Double(unitMultiplier))
    }

    /// Migrate old separate-bool cap settings to new string format (one-time).
    static func migrateBandwidthCaps() {
        // Only migrate if old keys exist and new ones are empty
        if bandwidthDailyCap.isEmpty,
           defaultsGroup?.bool(forKey: "bandwidthDailyCapEnabled") == true {
            let gb = defaultsGroup?.double(forKey: "bandwidthDailyCapGB") ?? 0
            if gb > 0 { bandwidthDailyCap = "\(Int(gb))G" }
        }
        if bandwidthMonthlyCap.isEmpty,
           defaultsGroup?.bool(forKey: "bandwidthMonthlyCapEnabled") == true {
            let gb = defaultsGroup?.double(forKey: "bandwidthMonthlyCapGB") ?? 0
            if gb > 0 { bandwidthMonthlyCap = "\(Int(gb))G" }
        }
        // Clean up old keys
        defaultsGroup?.removeObject(forKey: "bandwidthDailyCapEnabled")
        defaultsGroup?.removeObject(forKey: "bandwidthDailyCapGB")
        defaultsGroup?.removeObject(forKey: "bandwidthMonthlyCapEnabled")
        defaultsGroup?.removeObject(forKey: "bandwidthMonthlyCapGB")
        defaultsGroup?.synchronize()
    }

    // Legacy computed properties for backward compatibility during migration
    static var bandwidthDailyCapEnabled: Bool {
        get { !bandwidthDailyCap.isEmpty }
        set {
            if !newValue { bandwidthDailyCap = "" }
        }
    }

    static var bandwidthDailyCapGB: Double {
        get {
            guard let bytes = parseCap(bandwidthDailyCap) else { return 0 }
            return Double(bytes) / (1024 * 1024 * 1024)
        }
        set {
            if newValue > 0 {
                bandwidthDailyCap = "\(Int(newValue))G"
            } else {
                bandwidthDailyCap = ""
            }
        }
    }

    static var bandwidthMonthlyCapEnabled: Bool {
        get { !bandwidthMonthlyCap.isEmpty }
        set {
            if !newValue { bandwidthMonthlyCap = "" }
        }
    }

    static var bandwidthMonthlyCapGB: Double {
        get {
            guard let bytes = parseCap(bandwidthMonthlyCap) else { return 0 }
            return Double(bytes) / (1024 * 1024 * 1024)
        }
        set {
            if newValue > 0 {
                bandwidthMonthlyCap = "\(Int(newValue))G"
            } else {
                bandwidthMonthlyCap = ""
            }
        }
    }
}

public extension UserDefaults {
    static let appGroup = UserDefaults(suiteName: ESAppGroup.id)!
}

// MARK: - Screenshot automation (moved here so the EnterSpace iOS/macOS target
// reliably compiles it; the EnterSpaceShared synchronized group did not surface
// the standalone file to the EnterSpace target).

// MARK: - UI-test mode (DEBUG builds only)

/// Deterministic mode for the XCUITest suites (`-UITestMode`).
///
/// It rides on the screenshot/demo mode below — fictional remotes, demo file
/// trees, RC-call interception, refused config writes, suppressed StoreKit and
/// no CloudKit/push/services — and adds the few things a test (rather than a
/// screenshot) needs: no iCloud KVS, no restored share/deep-link, a fresh
/// defaults domain, animations off, a forced paywall or biometric lock on
/// request, and `-UITestScene` as an alias for the screenshot scene.
///
/// Everything here compiles away in Release: `isActive` is the constant
/// `false` and none of the launch-argument strings exist in the binary, so a
/// shipping build cannot be put into this mode.
nonisolated enum ESUITestMode {
    #if DEBUG
    static let isActive: Bool = ProcessInfo.processInfo.arguments.contains("-UITestMode")

    /// A boolean launch flag that only means something in UI-test mode.
    static func flag(_ name: String) -> Bool {
        isActive && ProcessInfo.processInfo.arguments.contains(name)
    }

    /// `-UITestScene <scene>` (alias of `-EnterSpaceScreenshotScene`).
    static var scene: String? {
        guard isActive else { return nil }
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-UITestScene"), i + 1 < a.count { return a[i + 1] }
        return nil
    }

    /// Force the subscription gate to show the paywall (`-UITestShowPaywall`).
    static var showsPaywall: Bool { flag("-UITestShowPaywall") }
    /// Biometric lock switched on (`-UITestBiometricEnabled`): the app starts
    /// unlocked, as in production, and locks when sent to the background.
    static var biometricEnabled: Bool { flag("-UITestBiometricEnabled") }
    #else
    static let isActive = false
    static func flag(_ name: String) -> Bool { false }
    static var scene: String? { nil }
    static var showsPaywall: Bool { false }
    static var biometricEnabled: Bool { false }
    #endif
}

#if DEBUG
extension ESUITestMode {
    /// Called first thing from the app's `init` (DEBUG builds only). Gives each
    /// UI-test launch a clean, deterministic start:
    /// - the app's standard defaults domain and the App Group defaults are
    ///   emptied, so a toggle flipped by one test never leaks into the next
    ///   launch — but ONLY where they are throwaway ones:
    ///   a simulator, or an isolated macOS test identity
    ///   (`.uitest` / `.fskittest` built with ES_FSKIT_TEST). Never under the
    ///   production identity;
    /// - UIKit animations are off (SwiftUI transitions finish immediately);
    /// - the first-run Welcome cover is marked seen (scene `welcome` still
    ///   presents it explicitly).
    @MainActor static func prepareLaunch() {
        guard isActive else { return }
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        // Only ever wipe a throwaway identity's defaults: a DEBUG build of the
        // production identity launched with -UITestMode on a real Mac must not
        // erase the owner's real preferences.
        if !bundleID.isEmpty, isThrowawayGroup(bundleID: bundleID) {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        if isThrowawayGroup(bundleID: bundleID), let group = UserDefaults(suiteName: ESAppGroup.id) {
            for key in group.dictionaryRepresentation().keys { group.removeObject(forKey: key) }
        }
        UserDefaults.standard.set(true, forKey: "HasSeenWelcomeGuide")
        #if canImport(UIKit)
        UIView.setAnimationsEnabled(false)
        #endif
        seedAppDocuments()
    }


    /// The App Group is disposable only on a simulator or under an isolated
    /// macOS test identity.
    static func isThrowawayGroup(bundleID: String) -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        // The Mac UI suite builds as com.blainemiller.ReSpace.uitest with
        // ES_FSKIT_TEST (so ESAppGroup.id is the …fskittest group); the FSKit
        // test variant itself is com.blainemiller.ReSpace.fskittest.
        return ESAppGroup.id.hasSuffix(".fskittest")
            && (bundleID.hasSuffix(".uitest") || bundleID.hasSuffix(".fskittest"))
        #endif
    }

    /// Deterministic "App Documents" contents: one recognisable sample plus a
    /// long listing of space-named files and folders (the scroll/menu
    /// stability regression needs more than a screenful). iOS simulator only.
    static func seedAppDocuments() {
        // iOS only. Not on macOS: the Mac suite does not browse App Documents,
        // the …fskittest group container is shared with the FSKit test
        // variant, and an unsandboxed build's Documents fallback would be the
        // user's real ~/Documents. tvOS has no App Documents browser.
        #if os(iOS)
        guard isThrowawayGroup(bundleID: Bundle.main.bundleIdentifier ?? "") else { return }
        // Exactly the folder the App Documents browser lists (LocalFilesView):
        // the App Group's Documents, or — when the group container is not
        // available, e.g. an unsigned simulator build — the app's own
        // sandboxed Documents.
        let docs = appGroupUrl ?? documentsUrl
        let fm = FileManager.default
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let sample = docs.appendingPathComponent("UITest Sample.txt")
        if !fm.fileExists(atPath: sample.path) {
            try? Data("Enter Space UI-test fixture\n".utf8).write(to: sample)
        }
        for i in 1...12 {
            let dir = docs.appendingPathComponent(String(format: "Folder With Spaces %02d", i), isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for i in 1...40 {
            let f = docs.appendingPathComponent(String(format: "File With Spaces %02d.txt", i))
            if !fm.fileExists(atPath: f.path) {
                try? Data(String(repeating: "x", count: i * 10).utf8).write(to: f)
            }
        }
        #endif
    }
}
#endif

nonisolated enum EnterSpaceScreenshotMode {
    static let isActive: Bool =
        ProcessInfo.processInfo.arguments.contains("-EnterSpaceScreenshotMode")
        || UserDefaults.standard.bool(forKey: "EnterSpaceScreenshotMode")
        || ESUITestMode.isActive

    static var scene: String {
        if let s = ESUITestMode.scene { return s }
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-EnterSpaceScreenshotScene"), i + 1 < a.count { return a[i + 1] }
        return UserDefaults.standard.string(forKey: "EnterSpaceScreenshotScene") ?? "home"
    }

    /// macOS only: the Storage-list scenes that render in the REAL menu-bar
    /// NSPopover (the hero shot — per-location color-coded usage bars). EVERY
    /// other macOS scene is a WINDOW capture instead (the owner's directive:
    /// "only the storage tab needs to be rendered in the menu bar — all others
    /// can just be window captures"). Doppel / Space Inspector / Time Portal
    /// open the Remote Files window and auto-present OVER it as sheets; gallery
    /// opens the Media Gallery window; codeeditor opens the Text Editor window;
    /// syncs opens the Scheduled Syncs window.
    static var isMacStoragePopoverScene: Bool {
        switch scene {
        case "home", "storage", "remotes": return true
        default: return false
        }
    }

    // MARK: - Fictional remotes (config/dump shape: { "<name>": { "type": ... } })

    /// (displayName, rclone type)
    static let remotes: [(String, String)] = [
        ("Home NAS", "smb"),
        ("My Cloud", "drive"),
        ("Media Library", "webdav"),
        ("Family Photos", "crypt"),
        ("Backups", "s3"),
    ]

    // MARK: - Fictional file listings, keyed by the listed path ("" = remote root)

    /// (name, isDir, sizeBytes, mimeType). Media files use image/* so the
    /// galleries treat them as artwork and call loadThumbnail (overridden).
    /// Photo files → 1:1 with the 12 bundled demo images (in order).
    /// photoTitles[i] -> demoNames[i] so the filename matches the image content.
    /// 1:1 with demoNames (same index): photoTitles[i] is the human name for
    /// demoNames[i], and that name describes what the image actually shows.
    ///   0 Lone Tree (bare tree in a park)   1 Morning Meadow (grass + hazy sun)
    ///   2 Rainy Window (face behind wet glass) 3 Orbital Aurora (ISS over aurora)
    ///   4 Curved Span (concrete bridge)      5 Sea Stack (beach rock + reflection)
    ///   6 Wildflower Hill (meadow + tree)    7 Desk Moment (hand holding a phone)
    ///   8 Wild Cat (lioness portrait)        9 Quiet Bench (person on a bench)
    ///  10 Desk Setup (keyboard flat-lay)    11 Sea View (coin binoculars at sea)
    static let photoTitles = ["Lone Tree", "Morning Meadow", "Rainy Window", "Orbital Aurora",
        "Curved Span", "Sea Stack", "Wildflower Hill", "Desk Moment", "Wild Cat",
        "Quiet Bench", "Desk Setup", "Sea View"]
    /// Fictional movie titles (no real trademarks). Movies use a +6 image
    /// rotation so movie[i] -> demoNames[(i+6)%12], which always differs from
    /// photo[i] (demoNames[i]). Each cinematic title describes the SAME subject
    /// as the image it now shows:
    ///   0 -> img6  Wildflower Hill (meadow)  -> "Golden Fields"
    ///   1 -> img7  Desk Moment (phone/desk)  -> "The Message"
    ///   2 -> img8  Wild Cat (lioness)        -> "Predator (2024)"
    ///   3 -> img9  Quiet Bench (bench/dunes) -> "The Long Wait"
    ///   4 -> img10 Desk Setup (workspace)    -> "Deadline (2023)"
    ///   5 -> img11 Sea View (binoculars)     -> "Horizon Watch"
    ///   6 -> img0  Lone Tree (tree in park)  -> "The Last Tree"
    ///   7 -> img1  Morning Meadow (sunrise)  -> "First Light"
    ///   8 -> img2  Rainy Window (rain/face)  -> "Rainfall (2023)"
    ///   9 -> img3  Orbital Aurora (ISS)      -> "Orbit (2025)"
    ///  10 -> img4  Curved Span (bridge)      -> "The Crossing"
    ///  11 -> img5  Sea Stack (beach rock)    -> "Tidewater (2021)"
    static let movieTitles = ["Golden Fields", "The Message", "Predator (2024)",
        "The Long Wait", "Deadline (2023)", "Horizon Watch", "The Last Tree",
        "First Light", "Rainfall (2023)", "Orbit (2025)", "The Crossing",
        "Tidewater (2021)"]

    /// Fictional "Favorites" media for the tvOS home (PII-free). Paths map onto
    /// the demo art via `demoImage(forPath:)`.
    static func demoFavorites() -> [FavoriteItem] {
        // Titles drawn from photoTitles / movieTitles so demoImage(forPath:)
        // resolves real posters (no purple placeholders). Each name's art:
        //   Predator (2024) → wild cat · Orbit (2025) → orbital aurora ·
        //   Sea Stack → beach rock · Wildflower Hill → meadow ·
        //   Tidewater (2021) → sea stack.
        [
            FavoriteItem(remoteName: "Home NAS", path: "/Movies/Predator (2024).mp4", name: "Predator (2024)", type: .mediaFile, mimeType: "video/mp4"),
            FavoriteItem(remoteName: "Media Library", path: "/Movies/Orbit (2025).mkv", name: "Orbit (2025)", type: .mediaFile, mimeType: "video/x-matroska"),
            FavoriteItem(remoteName: "Family Photos", path: "/Photos/Sea Stack.jpg", name: "Sea Stack", type: .mediaFile, mimeType: "image/jpeg"),
            FavoriteItem(remoteName: "Home NAS", path: "/Photos/Wildflower Hill.jpg", name: "Wildflower Hill", type: .mediaFile, mimeType: "image/jpeg"),
            FavoriteItem(remoteName: "Media Library", path: "/Movies/Tidewater (2021).mp4", name: "Tidewater (2021)", type: .mediaFile, mimeType: "video/mp4"),
        ]
    }

    /// Fictional "Recently Played" items for the tvOS home (PII-free). `position`
    /// is the saved playback offset in seconds.
    static func demoRecentlyPlayed() -> [RecentlyPlayedItem] {
        let now = Date()
        // Movie titles from movieTitles so the posters resolve. Art:
        //   First Light → morning meadow · The Message → desk/phone ·
        //   The Crossing → curved bridge · The Long Wait → bench.
        let rows: [(String, String, Double, TimeInterval)] = [
            ("Home NAS",      "Movies/First Light.mkv",   1820, -2 * 3600),
            ("Media Library", "Movies/The Message.mp4",    540, -26 * 3600),
            ("Home NAS",      "Movies/The Crossing.mkv",  3320, -3 * 86400),
            ("Media Library", "Movies/The Long Wait.mp4",  905, -5 * 86400),
        ]
        return rows.map { (remote, path, pos, off) in
            RecentlyPlayedItem(id: "\(remote):\(path)", remote: remote, path: path,
                               position: pos, lastPlayedDate: now.addingTimeInterval(off))
        }
    }

    static func files(forRemote remote: String, path: String) -> [(String, Bool, Int64, String)] {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switch clean {
        case "":
            return [
                ("Movies", true, -1, "inode/directory"),
                ("TV Shows", true, -1, "inode/directory"),
                ("Photos", true, -1, "inode/directory"),
                ("Music", true, -1, "inode/directory"),
                ("Documents", true, -1, "inode/directory"),
                ("Downloads", true, -1, "inode/directory"),
            ]
        case "Movies":
            // Real movie files: video, believable multi-GB sizes (~1.4–7.5 GB).
            return movieTitles.enumerated().map { (i, t) in
                let ext = i % 2 == 0 ? "mkv" : "mp4"
                let mime = ext == "mkv" ? "video/x-matroska" : "video/mp4"
                return ("\(t).\(ext)", false, 1_400_000_000 + Int64(i) * 560_000_000, mime)
            }
        case "Photos":
            // Photos: JPEG, believable MB sizes (~2.3–11 MB).
            return photoTitles.enumerated().map { (i, t) in
                ("\(t).jpg", false, 2_300_000 + Int64(i) * 790_000, "image/jpeg")
            }
        case "TV Shows":
            return [
                ("Northpoint S01E01.mkv", false, 1_180_000_000, "video/x-matroska"),
                ("Northpoint S01E02.mkv", false, 1_240_000_000, "video/x-matroska"),
                ("Northpoint S01E03.mkv", false, 1_090_000_000, "video/x-matroska"),
                ("Harbor Lights S02E04.mp4", false, 842_000_000, "video/mp4"),
                ("Harbor Lights S02E05.mp4", false, 905_000_000, "video/mp4"),
            ]
        case "Music":
            return [
                ("Aurora — Single.m4a", false, 9_400_000, "audio/mp4"),
                ("Night Drive.flac", false, 47_800_000, "audio/flac"),
                ("Open Road.mp3", false, 7_200_000, "audio/mpeg"),
                ("Horizon.m4a", false, 11_600_000, "audio/mp4"),
                ("Tidelines.flac", false, 52_300_000, "audio/flac"),
            ]
        case "Documents":
            return [
                ("Project Plan.pdf", false, 2_400_000, "application/pdf"),
                ("Budget.xlsx", false, 88_000, "application/vnd.ms-excel"),
                ("Notes.txt", false, 12_000, "text/plain"),
                ("Meeting Recording.m4a", false, 18_500_000, "audio/mp4"),
                ("Roadmap.pdf", false, 1_900_000, "application/pdf"),
            ]
        case "Downloads":
            return [
                ("EnterSpace-Installer.dmg", false, 142_000_000, "application/x-apple-diskimage"),
                ("project-export.zip", false, 64_300_000, "application/zip"),
                ("invoice-2026.pdf", false, 320_000, "application/pdf"),
                ("wallpaper.heic", false, 8_400_000, "image/heic"),
            ]
        default:
            // Terminal (no subfolders) so recursive scans — Space Inspector,
            // Doppel, Time Portal — converge instead of recursing forever.
            return [
                ("readme.txt", false, 3_400, "text/plain"),
                ("notes.md", false, 8_200, "text/markdown"),
            ]
        }
    }

    /// Flatten the demo tree under `basePath` into rclone-style relative
    /// paths (so recursive `operations/list` returns every nested entry).
    /// Bounded depth (the demo tree is shallow) so it always terminates.
    static func recursiveFiles(forRemote remote: String, basePath: String, depth: Int = 0)
        -> [(path: String, isDir: Bool, size: Int64, mime: String)] {
        guard depth < 6 else { return [] }
        let base = basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var out: [(String, Bool, Int64, String)] = []
        for (name, isDir, size, mime) in files(forRemote: remote, path: base) {
            let rel = base.isEmpty ? name : "\(base)/\(name)"
            out.append((rel, isDir, size, mime))
            if isDir {
                out.append(contentsOf: recursiveFiles(forRemote: remote, basePath: rel, depth: depth + 1))
            }
        }
        return out
    }

    // MARK: - Demo JSON for the rclone RC interception

    /// Returns demo response bytes for a recognized queryString, else nil
    /// (caller falls through to the real network path, which returns nothing in
    /// screenshot mode). `jsonData` is the request body (carries the path for list).
    /// Believable per-remote capacity for the Storage list usage bars. Each
    /// remote gets a DIFFERENT used-fraction so the color-coded fills vary:
    /// Backups ~92% (red), Home NAS ~78% (orange), Family Photos ~63%,
    /// Media Library ~45%, My Cloud ~22% (green). (total, used) in bytes.
    private static let demoSpace: [String: (total: Int64, used: Int64)] = [
        "Backups":       (2_000_000_000_000, 1_840_000_000_000),  // ~92%
        "Home NAS":      (8_000_000_000_000, 6_240_000_000_000),  // ~78%
        "Family Photos": (1_000_000_000_000,   630_000_000_000),  // ~63%
        "Media Library": (4_000_000_000_000, 1_800_000_000_000),  // ~45%
        "My Cloud":      (2_000_000_000_000,   440_000_000_000),  // ~22%
    ]

    /// Resolve the `<name>:` form in an about request's `fs` back to a demo
    /// remote, then look up its synthetic quota.
    private static func demoSpace(forFS fs: String?) -> (total: Int64, used: Int64)? {
        guard let fs else { return nil }
        let name = fs.hasSuffix(":") ? String(fs.dropLast()) : fs
        return demoSpace[name]
    }

    static func demoJSONData(for queryString: String, jsonData: Data?) -> Data? {
        if queryString.hasPrefix("operations/about") {
            // RemoteSpaceStore.fetchViaAbout POSTs {"fs":"<remote>:"} and decodes
            // the reply as AboutResponse {total,used,free,trashed,other,objects}.
            // Synthesize believable quota so each Storage row shows a color-coded
            // usage bar of a DIFFERENT fill level (5.7.0 per-location bars).
            let fs = (try? JSONSerialization.jsonObject(with: jsonData ?? Data())
                as? [String: Any])?["fs"] as? String
            guard let space = demoSpace(forFS: fs) else { return nil }  // unknown → unsupported
            let free = space.total - space.used
            let obj: [String: Any] = [
                "total": space.total, "used": space.used, "free": free,
                "trashed": Int64(0), "other": Int64(space.used / 12),
                "objects": Int64(max(1, space.used / 4_000_000)),
            ]
            return try? JSONSerialization.data(withJSONObject: obj)
        }
        if queryString.hasPrefix("config/get") {
            // Edit Remote loads the remote's options. Fictional, PII-free.
            let name = (try? JSONSerialization.jsonObject(with: jsonData ?? Data())
                as? [String: Any])?["name"] as? String
            guard let type = remotes.first(where: { $0.0 == name })?.1 else { return nil }
            var cfg: [String: String] = ["type": type]
            switch type {
            case "smb": cfg["host"] = "nas.local"; cfg["user"] = "family"
            case "webdav": cfg["url"] = "https://media.example.com/dav"; cfg["vendor"] = "other"
            case "s3": cfg["provider"] = "AWS"; cfg["region"] = "us-west-2"
            case "crypt": cfg["remote"] = "My Cloud:Family"
            default: break
            }
            return try? JSONSerialization.data(withJSONObject: cfg)
        }
        if queryString.hasPrefix("config/dump") {
            var obj: [String: Any] = [:]
            for (name, type) in remotes { obj[name] = ["type": type] }
            return try? JSONSerialization.data(withJSONObject: obj)
        }
        if queryString.hasPrefix("operations/list") {
            var remote = ""; var path = ""; var recurse = false
            if let d = jsonData, let body = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                remote = (body["fs"] as? String)?.replacingOccurrences(of: ":", with: "") ?? ""
                path = body["remote"] as? String ?? ""
                if let opt = body["opt"] as? [String: Any] { recurse = (opt["recurse"] as? Bool) ?? false }
            }
            func entry(_ p: String, _ name: String, _ isDir: Bool, _ size: Int64, _ mime: String) -> [String: Any] {
                ["Path": p, "Name": name, "Size": size, "MimeType": mime, "IsDir": isDir,
                 "ModTime": "2026-05-20T14:08:00.000Z"]
            }
            var list: [[String: Any]]
            if recurse {
                // Flatten the demo tree so recursive consumers (search, scans)
                // get every nested file/folder in one response.
                list = recursiveFiles(forRemote: remote, basePath: path).map {
                    entry($0.path, ($0.path as NSString).lastPathComponent, $0.isDir, $0.size, $0.mime)
                }
            } else {
                list = files(forRemote: remote, path: path).map { (name, isDir, size, mime) in
                    entry(path.isEmpty ? name : "\(path)/\(name)", name, isDir, size, mime)
                }
            }
            return try? JSONSerialization.data(withJSONObject: ["list": list])
        }
        if queryString.hasPrefix("config/providers") {
            // The full list of supported backends (drives the Add-Remote picker).
            let provs: [(String, String, String)] = [
                ("Amazon S3", "s3", "Amazon S3 Compliant Storage Providers including AWS, Cloudflare R2, Wasabi, MinIO"),
                ("Google Drive", "drive", "Google Drive"),
                ("Dropbox", "dropbox", "Dropbox"),
                ("Microsoft OneDrive", "onedrive", "Microsoft OneDrive"),
                ("Backblaze B2", "b2", "Backblaze B2"),
                ("WebDAV", "webdav", "WebDAV"),
                ("SFTP", "sftp", "SSH/SFTP"),
                ("SMB", "smb", "SMB / CIFS"),
                ("Box", "box", "Box"),
                ("pCloud", "pcloud", "pCloud"),
                ("Mega", "mega", "Mega"),
                ("Google Photos", "googlephotos", "Google Photos"),
                ("FTP", "ftp", "FTP"),
                ("OpenStack Swift", "swift", "OpenStack Swift (Rackspace Cloud Files, Memset Memstore, OVH)"),
                ("Microsoft Azure Blob Storage", "azureblob", "Microsoft Azure Blob Storage"),
                ("Encrypt/Decrypt a remote", "crypt", "Encrypt/Decrypt a remote"),
            ]
            // A few representative option sets so the provider form after
            // "Next" has fields (the picker itself shows only names).
            func opt(_ name: String, _ help: String, required: Bool = false, password: Bool = false,
                     advanced: Bool = false, type: String = "string", def: String = "",
                     examples: [(String, String)] = []) -> [String: Any] {
                var o: [String: Any] = ["Name": name, "Help": help, "Required": required, "IsPassword": password,
                                        "Advanced": advanced, "Type": type, "DefaultStr": def]
                if !examples.isEmpty { o["Examples"] = examples.map { ["Value": $0.0, "Help": $0.1] } }
                return o
            }
            let options: [String: [[String: Any]]] = [
                "smb": [
                    opt("host", "SMB server hostname to connect to.", required: true),
                    opt("user", "SMB username.", def: "family"),
                    opt("port", "SMB port number.", type: "int", def: "445"),
                    opt("pass", "SMB password.", password: true),
                    opt("domain", "Domain name for NTLM authentication.", advanced: true, def: "WORKGROUP"),
                ],
                "webdav": [
                    opt("url", "URL of http host to connect to.", required: true),
                    opt("vendor", "Name of the WebDAV site/service/software you are using.",
                        examples: [("nextcloud", "Nextcloud"), ("owncloud", "Owncloud"), ("other", "Other site/service or software")]),
                    opt("user", "User name."),
                    opt("pass", "Password.", password: true),
                ],
                "sftp": [
                    opt("host", "SSH host to connect to.", required: true),
                    opt("user", "SSH username."),
                    opt("port", "SSH port number.", type: "int", def: "22"),
                    opt("pass", "SSH password, leave blank to use ssh-agent.", password: true),
                    opt("disable_hashcheck", "Disable the execution of SSH commands to determine if remote file hashing is available.",
                        advanced: true, type: "bool", def: "false"),
                ],
                "s3": [
                    opt("provider", "Choose your S3 provider.", examples: [("AWS", "Amazon Web Services (AWS) S3"), ("Cloudflare", "Cloudflare R2 Storage"), ("Wasabi", "Wasabi Object Storage")]),
                    opt("access_key_id", "AWS Access Key ID."),
                    opt("secret_access_key", "AWS Secret Access Key (password).", password: true),
                    opt("region", "Region to connect to.", def: "us-east-1"),
                    opt("endpoint", "Endpoint for S3 API.", advanced: true),
                ],
            ]
            let arr = provs.map { (name, prefix, desc) -> [String: Any] in
                ["Name": name, "Prefix": prefix, "Description": desc, "Options": options[prefix] ?? [Any]()]
            }
            return try? JSONSerialization.data(withJSONObject: ["providers": arr])
        }
        // Recognized-but-empty endpoints so callers don't error mid-screenshot.
        if queryString.hasPrefix("config/listremotes") {
            return try? JSONSerialization.data(withJSONObject: ["remotes": remotes.map { $0.0 }])
        }
        return nil
    }

    // MARK: - Demo artwork (bundled DemoMedia/, deterministic by path)

    private static let demoNames = ["01-lone-tree", "02-morning-meadow", "03-rainy-window",
        "04-orbital-aurora", "05-curved-span", "06-sea-stack", "07-wildflower-hill",
        "08-desk-moment", "09-wild-cat", "10-quiet-bench", "11-desk-setup", "12-sea-view"]

    /// Populate in-memory managers with demo content for feature-window scenes.
    /// Most feature scenes seed themselves where their data is read (the
    /// rclone RC interception above feeds Storage / file browser / Space
    /// Inspector / Doppel; ScheduledSyncManager.demoSyncs() seeds Scheduled
    /// Syncs; DoppelViewState.loadDemoGroupsIfScreenshot() seeds Doppel;
    /// DirectRcloneInterface.listBackupSnapshots() seeds Time Portal). This
    /// hook stays available for any manager that must be primed up front.
    static func injectDemoData() {
        // No eager seeding required — every feature scene pulls its demo data
        // lazily at the point of use (see comment above). The Keystone editor
        // pulls codeEditorDemoFile() directly in CodeEditorView.loadFile().
    }

    /// The demo file the Keystone code-editor scene opens (App Store
    /// `codeeditor` shot). A small, self-contained Swift sample so the editor
    /// shows real syntax highlighting (keywords, strings, comments) with a
    /// believable filename. PII-free and fictional.
    static let codeEditorDemoPath = "/Documents/UsageBar.swift"

    /// Real text content for `codeEditorDemoPath`, returned in screenshot mode
    /// instead of fetching bytes off a (stubbed) remote. Indentation + comments
    /// are intentional so the highlighter has plenty to color.
    static let codeEditorDemoContent = """
    //
    //  UsageBar.swift
    //  Enter Space
    //
    //  Color-coded per-location storage usage bar.
    //

    import SwiftUI

    /// A horizontal capacity bar that turns from green to red as a remote
    /// fills up. Used by the Storage list to show each location at a glance.
    struct UsageBar: View {
        let used: Int64
        let total: Int64

        /// Fraction of capacity in use, clamped to 0...1.
        private var fraction: Double {
            guard total > 0 else { return 0 }
            return min(1, max(0, Double(used) / Double(total)))
        }

        /// Green under 60%, amber under 85%, red above — a quick visual cue.
        private var tint: Color {
            switch fraction {
            case ..<0.60: return .green
            case ..<0.85: return .orange
            default:      return .red
            }
        }

        var body: some View {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(tint)
                        .frame(width: geo.size.width * fraction)
                        .animation(.easeInOut(duration: 0.35), value: fraction)
                }
            }
            .frame(height: 6)
            .accessibilityLabel("Storage \\(Int(fraction * 100)) percent full")
        }
    }
    """

    // MARK: - Screenshot media dir (host-path assets — SIMULATOR runs only)
    //
    // Poster/photo art for the Theater + Photos scenes lives in
    // Tools/screenshot-media/ (public-domain film posters from Wikimedia
    // Commons + Lorem Picsum photos — see SOURCES.md there). It is NEVER
    // bundled into any target; the capture script passes the host path via
    // `-EnterSpaceScreenshotMediaDir` and the simulator reads it directly.
    static var mediaDir: String? {
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-EnterSpaceScreenshotMediaDir"), i + 1 < a.count { return a[i + 1] }
        return UserDefaults.standard.string(forKey: "EnterSpaceScreenshotMediaDir")
    }

    static func demoMediaImage(_ relativePath: String) -> ScreenshotImage? {
        guard let dir = mediaDir else { return nil }
        let path = (dir as NSString).appendingPathComponent(relativePath)
        #if canImport(UIKit)
        return UIImage(contentsOfFile: path)
        #elseif canImport(AppKit)
        return NSImage(contentsOfFile: path)
        #endif
    }

    /// "demo:<slug>" sentinel poster paths → posters/<slug>.jpg.
    static func demoPosterImage(forDemoPath path: String) -> ScreenshotImage? {
        guard path.hasPrefix("demo:") else { return nil }
        return demoMediaImage("posters/\(path.dropFirst(5)).jpg")
    }

    /// Photos-timeline demo art, cycled by stable index (photos/p1…p60.jpg).
    static func demoPhotoImage(index: Int) -> ScreenshotImage? {
        demoMediaImage("photos/p\((abs(index) % 60) + 1).jpg")
    }

    /// Public-domain classics for the Theater demo library — real films with
    /// real (PD) poster art so the shelves read as a genuine collection.
    static let theaterMovies: [(slug: String, title: String, year: Int)] = [
        ("metropolis", "Metropolis", 1927),
        ("nosferatu", "Nosferatu", 1922),
        ("the-general", "The General", 1926),
        ("caligari", "The Cabinet of Dr. Caligari", 1920),
        ("night-living-dead", "Night of the Living Dead", 1968),
        ("his-girl-friday", "His Girl Friday", 1940),
        ("charade", "Charade", 1963),
        ("detour", "Detour", 1945),
        ("carnival-of-souls", "Carnival of Souls", 1962),
        ("house-haunted-hill", "House on Haunted Hill", 1959),
        ("plan-9", "Plan 9 from Outer Space", 1957),
        ("the-stranger", "The Stranger", 1946),
        ("scarlet-street", "Scarlet Street", 1945),
        ("gullivers-travels", "Gulliver's Travels", 1939),
        ("phantom-opera", "The Phantom of the Opera", 1925),
    ]
    static let theaterShows: [(slug: String, title: String, year: Int)] = [
        ("sherlock-holmes-tv", "Sherlock Holmes", 1954),
        ("lone-ranger", "The Lone Ranger", 1949),
        ("dragnet", "Dragnet", 1951),
        ("one-step-beyond", "One Step Beyond", 1959),
        ("flash-gordon-tv", "Flash Gordon", 1954),
        ("cisco-kid", "The Cisco Kid", 1950),
    ]

    static func demoImage(forPath path: String) -> ScreenshotImage? {
        guard !demoNames.isEmpty else { return nil }
        // Map by the file's POSITION within its media group so a single folder
        // never repeats an image (hashValue % n collides → visible duplicates).
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let idx: Int
        if let i = photoTitles.firstIndex(of: stem) { idx = i }
        // Movies use a +6 rotation so the Movies folder never shows the same
        // image as the Photos folder for the same row index.
        else if let i = movieTitles.firstIndex(of: stem) { idx = i + 6 }
        else { idx = abs(stem.hashValue) }
        let name = demoNames[idx % demoNames.count]
        if let url = Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "DemoMedia")
            ?? Bundle.main.url(forResource: name, withExtension: "jpg") {
            #if canImport(UIKit)
            return UIImage(contentsOfFile: url.path)
            #elseif canImport(AppKit)
            return NSImage(contentsOf: url)
            #endif
        }
        return nil
    }
}
