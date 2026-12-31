//
//  DirectRcloneInterface.swift
//  EnterSpaceShared
//
//  Created by Claude on 8/24/25.
//  Interface for direct rclone operations without server dependency
//

import Foundation
import CryptoKit
import os
#if canImport(FileProvider)
import FileProvider
#endif
import Rclone

private func setConfigPath(_ path: String) throws {
    // Relative client-certificate paths in the config resolve against this
    // process's working directory (see Rclone.activateClientCertificateRoot).
    Rclone.activateClientCertificateRoot()
    var err: NSError?
    RcloneSetConfigPath(path, &err)
    if let err = err {
        throw err
    }
}
private func rcloneLoadConfigNative(_ configPath: String, _ tempDir: String,
                                    customEnvVars: String = KeychainManager.shared.getRcloneEnvironmentVariablesJSON(),
                                    confPassword: String? = RcloneConfPasswordManager.password) throws {
    var err: NSError?
    // RCLONE_CONFIG_PASS must travel in THIS JSON dictionary. The Go side reads
    // its environment from this third argument — a Swift `setenv` does not
    // reach it. `Rclone.swift` already does exactly this for the File Provider
    // extension (search RCLONE_CONFIG_PASS there); the direct path passed only
    // the user's custom variables and so handed rclone an encrypted config with
    // no way to open it. rclone then falls back to its INTERACTIVE password
    // prompt, which in a GUI process has no stdin to answer it — hence a
    // listing that never returns, while the RC-server path (which inherits the
    // FPE-style injection) lists the same folders instantly.
    //
    // User-supplied variables win: if someone has deliberately pinned
    // RCLONE_CONFIG_PASS themselves, do not overwrite it.
    var envVars = customEnvVars
    if let confPassword, !confPassword.isEmpty {
        var dict: [String: String] = [:]
        if !envVars.isEmpty,
           let data = envVars.data(using: .utf8),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            dict = existing
        }
        if dict["RCLONE_CONFIG_PASS"] == nil {
            dict["RCLONE_CONFIG_PASS"] = confPassword
            if let data = try? JSONSerialization.data(withJSONObject: dict),
               let json = String(data: data, encoding: .utf8) {
                envVars = json
            }
        }
    }
    Rclone.activateClientCertificateRoot()
    RcloneLoadConfig(configPath, tempDir, envVars, &err)
    if let err = err {
        throw err
    }
}
/// The free plan's limits for in-process calls, which all go through the
/// wrappers below. Apple TV keeps them on its own free home.
private func requireFreeAccess(_ paths: String...) throws {
    #if !os(tvOS)
    for path in paths { try FreeAccess.requireLocation(path) }
    #endif
}
private func requireFreeTransfer(_ source: String, _ destination: String) throws {
    #if !os(tvOS)
    // One file written from this device is a save (editor, Files, Finder,
    // file requests). Upload jobs are refused where they start.
    if FreeAccess.isLocalPath(source) {
        try FreeAccess.requireLocation(destination)
    } else {
        try FreeAccess.requireTransfer(from: source, to: destination)
    }
    #endif
}
private func listPaginated(_ remotePath: String, _ maxItems: Int) throws -> String {
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneListPaginated(remotePath, maxItems, &err)
    if let err = err {
        throw err
    }
    return result
}
private func listPaginatedToFile(_ remotePath: String) throws -> String {
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneListPaginatedToFile(remotePath, &err)
    if let err = err {
        throw err
    }
    return result
}
private func readFileStream(_ remotePath: String, _ destPath: String, _ progressPath: String) throws {
    try requireFreeAccess(remotePath)
    var err: NSError?
    RcloneReadFileStream(remotePath, destPath, progressPath, &err)
    if let err = err {
        throw err
    }
}
private func writeFileStream(_ sourcePath: String, _ remotePath: String, _ progressPath: String) throws {
    try requireFreeAccess(remotePath)
    var err: NSError?
    RcloneWriteFileStream(sourcePath, remotePath, progressPath, &err)
    if let err = err {
        throw err
    }
}
private func writeFileStreamWithBackup(_ sourcePath: String, _ remotePath: String, _ backupDir: String, _ progressPath: String) throws {
    try requireFreeAccess(remotePath, backupDir)
    var err: NSError?
    RcloneWriteFileStreamWithBackup(sourcePath, remotePath, backupDir, progressPath, &err)
    if let err = err {
        throw err
    }
}
private func deleteFileWithBackup(_ remotePath: String, _ backupDir: String, _ isDir: Bool) throws {
    try requireFreeAccess(remotePath, backupDir)
    var err: NSError?
    RcloneDeleteFileWithBackup(remotePath, backupDir, isDir, &err)
    if let err = err {
        throw err
    }
}
private func renameFile(_ src: String, _ dst: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneRenameFile(src, dst, &err)
    if let err = err {
        throw err
    }
}
private func renameFileWithBackup(_ src: String, _ dst: String, _ backupDir: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneRenameFileWithBackup(src, dst, backupDir, &err)
    if let err = err {
        throw err
    }
}
private func deleteFile(_ path: String, _ isDir: Bool) throws {
    try requireFreeAccess(path)
    var err: NSError?
    RcloneDeleteFile(path, isDir, &err)
    if let err = err {
        throw err
    }
}
private func mkDir(_ path: String) throws {
    try requireFreeAccess(path)
    var err: NSError?
    RcloneMkDir(path, &err)
    if let err = err {
        throw err
    }
}
private func generatePublicLink(_ remotePath: String, _ expire: String, _ unlink: Bool) throws -> String {
    #if !os(tvOS)
    // Making a link is a tool; removing one is not.
    if !unlink && !FreeAccess.allows(tool: .publicLink) { throw FreeAccess.Refusal(feature: .tools) }
    #endif
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneGeneratePublicLink(remotePath, expire, unlink, &err)
    if let err = err {
        throw err
    }
    return result
}
private func supportsPublicLink(_ remoteName: String) -> Bool {
    return RcloneSupportsPublicLink(remoteName)
}
private func initScryptCache(_ cacheDir: String, _ encryptionPassword: String) {
    RcloneInitScryptCache(cacheDir, encryptionPassword)
}
// Time Portal functions
private func rclone_listBackupSnapshots(_ remotePath: String, _ dateFormat: String) throws -> String {
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneListBackupSnapshots(remotePath, dateFormat, &err)
    if let err = err {
        throw err
    }
    return result
}
private func rclone_copyWithBackup(_ src: String, _ dst: String, _ backupDir: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneCopyWithBackup(src, dst, backupDir, &err)
    if let err = err {
        throw err
    }
}
private func rclone_restoreVersion(_ backupPath: String, _ originalPath: String, _ safetyBackupDir: String) throws {
    try requireFreeAccess(backupPath, originalPath)
    var err: NSError?
    RcloneRestoreVersion(backupPath, originalPath, safetyBackupDir, &err)
    if let err = err {
        throw err
    }
}
private func rclone_listBackupContents(_ snapshotPath: String) throws -> String {
    try requireFreeAccess(snapshotPath)
    var err: NSError?
    let result = RcloneListBackupContents(snapshotPath, &err)
    if let err = err {
        throw err
    }
    return result
}
private func rclone_listBackupContentsChecked(_ snapshotPath: String, _ maxEntries: Int, _ timeoutSeconds: Int) throws -> String {
    try requireFreeAccess(snapshotPath)
    var err: NSError?
    let result = RcloneListBackupContentsChecked(snapshotPath, maxEntries, timeoutSeconds, &err)
    if let err = err {
        throw err
    }
    return result
}
private func rclone_getFileInfo(_ remotePath: String) throws -> String {
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneGetFileInfo(remotePath, &err)
    if let err = err {
        throw err
    }
    return result
}
private func rclone_rangeFileSize(_ remotePath: String) throws -> Int64 {
    try requireFreeAccess(remotePath)
    var size: Int64 = -1
    var err: NSError?
    _ = RcloneRangeFileSize(remotePath, &size, &err)
    if let err = err {
        throw err
    }
    return size
}
private func rclone_readRange(_ remotePath: String, _ offset: Int64, _ length: Int64) throws -> Data {
    try requireFreeAccess(remotePath)
    var err: NSError?
    let result = RcloneReadRangeOnce(remotePath, offset, length, &err)
    if let err = err {
        throw err
    }
    return result ?? Data()
}
private func rclone_copyFile(_ src: String, _ dst: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneCopyFile(src, dst, &err)
    if let err = err {
        throw err
    }
}
private func rclone_copyTo(_ src: String, _ dst: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneCopyTo(src, dst, &err)
    if let err = err {
        throw err
    }
}
private func rclone_copyToWithBackup(_ src: String, _ dst: String, _ backupDir: String) throws {
    try requireFreeTransfer(src, dst)
    var err: NSError?
    RcloneCopyFileWithBackup(src, dst, backupDir, &err)
    if let err = err {
        throw err
    }
}

/// Direct interface to rclone operations without requiring server-side components
/// This implementation aims to remove the dependency on Mac-based servers for iOS File Provider
class DirectRcloneInterface: @unchecked Sendable {

    static let shared = DirectRcloneInterface()

    private var isInitialized = false
    private let configPath: URL
    private let tempDirectory: URL

    /// What a NON-shared instance reads in place of the keychain master, the
    /// keychain-held secrets and the App Group scrypt cache. `nil` for
    /// `shared` — production behaviour is unchanged. It exists so the unit
    /// tests can drive the real Go entry points against a throwaway config in
    /// a temp directory: the shared instance's working copy is the user's
    /// own `<group>/rclone.conf`, which a test must never rewrite.
    struct Sources {
        var config: () -> String
        var customEnvVarsJSON: String = ""
        var confPassword: String? = nil
        var scryptCacheSecret: String = ""
        var scryptCacheDirectory: String
    }
    private let sources: Sources?

    /// Serial queue for Go library operations to prevent concurrent access issues
    private let goOperationsQueue = DispatchQueue(label: "com.blainemiller.respace.go-operations", qos: .userInitiated)

    // MARK: - Who is holding the shared serial queue
    //
    // Every Go call in the app funnels through `goOperationsQueue`, so ONE
    // long operation — a backup run enumerating a whole destination tree, say
    // — makes every other caller wait, with no way to tell waiting apart from
    // being ignored. A caller that puts a deadline on its own `await` is then
    // measuring QUEUE WAIT and reporting it as if the remote never answered:
    // a false accusation against a destination that was never even asked.
    //
    // These two facts fix that. `beginGoOperation`/`endGoOperation` record
    // what is running and since when, so a waiting caller can say truthfully
    // what it is waiting for; and the `onStart` hook on `listFiles` fires the
    // moment that call's turn actually begins, which is the only honest
    // instant from which to time the remote.
    struct GoQueueOccupant: Sendable {
        /// `remote:path` of the operation currently on the queue.
        public let label: String
        public let startedAt: Date
        public var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }
    }
    private let goQueueLock = NSLock()
    private var goQueueCurrent: GoQueueOccupant?

    /// What is running on the shared Go queue right now, if anything.
    ///
    /// Only the tree-reading entry points report themselves — those are the
    /// ones long enough to matter, and a nil answer means "nothing long is
    /// running", not "the queue is idle".
    var goQueueOccupant: GoQueueOccupant? {
        goQueueLock.lock()
        defer { goQueueLock.unlock() }
        return goQueueCurrent
    }

    // MARK: - A concurrent lane for small independent operations
    //
    // `goOperationsQueue` is serial, which is right for anything that touches
    // global rclone state (config loads, mounts, server lifecycle) but is
    // pure cost for N independent file moves: each waits for the last, so a
    // folder of 40,000 files is 40,000 sequential round trips at roughly one
    // per second — the ~1 KB/s the repair was managing.
    //
    // rclone itself moves files concurrently as a matter of course (that is
    // what `--transfers` is), and this process already runs the RC server
    // issuing operations in parallel against the same library. So the
    // serialisation was never a property of the Go side; it was a property of
    // this queue. Small, independent, read-modify-nothing operations get their
    // own lane, bounded so a provider is not hammered.
    private let goConcurrentQueue = DispatchQueue(
        label: "com.blainemiller.respace.go-concurrent", qos: .userInitiated, attributes: .concurrent)
    /// Ceiling on simultaneous provider calls.
    ///
    /// This work is LATENCY-bound, not bandwidth-bound: a server-side move on
    /// an object store is two API round trips and no bytes through this Mac,
    /// so throughput is (files ÷ latency) × concurrency. Measured on a real
    /// destination at 8: 779 KB/s on ~146 KB files — about five files a
    /// second, i.e. ~1.5s of pure round trip each. Nothing about that improves
    /// by waiting harder; it improves by having more in flight.
    ///
    /// 40 rather than 8, with the callers bounded below it so no thread ever
    /// sits blocked on this semaphore (GCD's pool is 64 wide and exhausting it
    /// stalls far more than this feature). If a provider starts answering 429,
    /// the per-file retry backs off exponentially, which throttles naturally —
    /// and this is the number to turn down if that is not enough.
    private let goConcurrentLimit = DispatchSemaphore(value: 40)

    /// Whole-tree reads — the backup recorder's destination enumerations —
    /// have their own lane and their own small budget.
    ///
    /// These are the operations that hold something for MINUTES to HOURS. On
    /// the serial queue they blocked every other rclone call in the app, which
    /// is what repeatedly froze the repair mid-step and the merge check before
    /// it started. Sharing the interactive lane instead would only move the
    /// problem: two of them would eat a quarter of its budget for an hour.
    private let goBulkQueue = DispatchQueue(
        label: "com.blainemiller.respace.go-bulk", qos: .utility, attributes: .concurrent)
    private let goBulkLimit = DispatchSemaphore(value: 2)

    // EVERY `remote:path` STRING BUILT IN THIS FILE IS NFC.
    //
    // macOS hands out DECOMPOSED (NFD) filenames: "Università" arrives as
    // "Universita" + U+0300, not the single precomposed à that whatever wrote
    // the file to the remote almost certainly used. Swift's own `==` and its
    // Dictionary keys compare by canonical equivalence, so the two forms are
    // interchangeable in Swift code and the difference never shows up — until
    // the string crosses into rclone, which is Go and compares BYTES. There an
    // NFD path simply does not match the NFC name on the remote, and the item
    // reads as missing rather than as an error.
    //
    // `RemoteFiles` has normalised at this boundary since it was written (14
    // call sites). This file did not, at 24 — which is why an accented folder
    // could list in the app, whose browsing goes through RemoteFiles, and not
    // through the File Provider paths that come here. Reported against 6.4.2
    // (1067) on macOS 26.6.2 with an accented folder on internxt.
    //
    // Normalising the whole composed string is deliberate and equivalent:
    // remote names are ASCII, so NFC of "remote:path" is "remote:" + NFC(path).

    private func beginGoOperation(_ label: String) {
        goQueueLock.lock()
        goQueueCurrent = GoQueueOccupant(label: label, startedAt: Date())
        goQueueLock.unlock()
    }

    private func endGoOperation() {
        goQueueLock.lock()
        goQueueCurrent = nil
        goQueueLock.unlock()
    }

    // MARK: - ensureConfigLoaded idempotence gate ([ConfSync])
    //
    // ensureConfigLoaded used to run its FULL pipeline — master conf read,
    // 25 KB working-copy rewrite, Keychain password fetch, scrypt-cache
    // init, and a Go parse of the whole config — before EVERY Direct
    // operation. On Apple TV, the media-index pull / thumbnail-prefetch op
    // stream turned that into a sustained ~1 Hz churn cycle (5,802 in one
    // evening's device log) that drowned the UI. This gate caches what was
    // last loaded into the Go library and no-ops when nothing changed;
    // Rclone.updateConfig posts `EnterSpaceRcloneConfigDidChange` on any
    // REAL persisted change, which drops the cache immediately so a fresh
    // config is never served stale.
    private struct LoadedConfigState {
        var configHash: String
        var passwordHash: String
        var refreshedAt: Date
    }
    /// Freshness window for the zero-read fast path: within it a prior
    /// successful load is trusted outright (no master/Keychain re-read).
    /// Real config changes invalidate instantly via the change notification,
    /// so the TTL only bounds staleness for out-of-band writers (another
    /// process editing the Keychain master directly).
    private static let loadedConfigTTL: TimeInterval = 15
    private let loadedStateLock = NSLock()
    private var loadedState: LoadedConfigState?
    private var ensureSkips = 0
    private var ensureSkipSummaryAt = Date()
    private var ensureReloadLogAt = Date.distantPast
    private var configChangeObserver: NSObjectProtocol?

    /// Matches `Rclone.configDidChangeNotification` — string-matched here so
    /// this file has no compile-time dependency on Rclone.swift's membership
    /// in every target that includes this one.
    private static let configDidChangeName = Notification.Name("EnterSpaceRcloneConfigDidChange")

    #if DEBUG
    /// Test-only instance: its own working copy at `configPath`, its own temp
    /// directory, and every keychain/App Group read replaced by `sources`.
    init(configPath: URL, tempDirectory: URL, sources: Sources) {
        self.configPath = configPath
        self.tempDirectory = tempDirectory
        self.sources = sources
        createTempDirectoryIfNeeded()
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: Self.configDidChangeName,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.loadedStateLock.lock()
            self.loadedState = nil
            self.loadedStateLock.unlock()
        }
    }
    #endif

    private init() {
        self.sources = nil
        // Config-storage architecture (read before changing this path!):
        //
        //   • The MASTER copy of the config is the Keychain item
        //     `KeychainManager.rcloneConfigKey` (plaintext, ASCII, mirrored to
        //     iCloud KVS for cross-device sync). `Rclone.updateConfig` and
        //     `ensureConfigLoaded()` both treat it as the source of truth.
        //   • This native (Go-library) path writes a **plaintext** working copy
        //     re-materialized from the master on every load. Its location is
        //     resolved by `RcloneWorkingConfig` (iOS/macOS: `<group>/rclone.conf`;
        //     tvOS: `Caches/rclone-working/rclone.conf` in the app's own
        //     Caches, because the App Group container refuses new folders on
        //     real Apple TV hardware and writing there fails — which used to leave the Go library on a stale/
        //     absent config and break every remote op on TV). It MUST stay the
        //     same path `Rclone.updateConfig`/`materializeConfig…` write.
        //     The native loader injects only the user's custom env vars —
        //     NOT RCLONE_CONFIG_PASS — so it can only read a plaintext file.
        //   • The RC server uses a SEPARATE **encrypted** copy at
        //     `<group>/Documents/rclone.conf` (it has the conf-encryption
        //     password). That is deliberately a different file.
        //
        // Do NOT "unify" this to Documents/rclone.conf: that file is encrypted
        // when the user enables conf-encryption, and this loader has no password
        // to decrypt it — pointing here would break every native operation.
        if let confURL = RcloneWorkingConfig.confURL {
            self.configPath = confURL
            // Beside the conf: `<group>/temp` on iOS/macOS (unchanged),
            // `Caches/rclone-working/temp` on tvOS.
            self.tempDirectory = confURL.deletingLastPathComponent().appendingPathComponent("temp")
        } else {
            // Fallback to app documents
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.configPath = documentsURL.appendingPathComponent("rclone.conf")
            self.tempDirectory = documentsURL.appendingPathComponent("temp")
        }
        
        createTempDirectoryIfNeeded()

        // Drop the loaded-config cache the moment the sync layer persists a
        // real config change, so the next Direct op reloads immediately.
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: Self.configDidChangeName,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.loadedStateLock.lock()
            self.loadedState = nil
            self.loadedStateLock.unlock()
        }
    }

    // MARK: - Initialization
    
    func initialize() throws {
        guard !isInitialized else { return }

        #if os(tvOS)
        // The app's server owns the Go config here; do not repoint it.
        if sources == nil {
            isInitialized = true
            return
        }
        #endif

        // Set up rclone configuration path
        try setConfigPath(configPath.path)

        // Create config file if it doesn't exist (tvOS: the parent lives in
        // Library/Caches, which the system may purge — recreate it first)
        if !FileManager.default.fileExists(atPath: configPath.path) {
            try? FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: configPath.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        }

        isInitialized = true
    }
    
    private func createTempDirectoryIfNeeded() {
        if !FileManager.default.fileExists(atPath: tempDirectory.path) {
            try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true, attributes: nil)
        }
    }
    
    // MARK: - Configuration Management
    
    /// Load rclone configuration from app group storage
    func loadConfig() throws -> String {
        try initialize()
        
        if FileManager.default.fileExists(atPath: configPath.path) {
            return try String(contentsOf: configPath, encoding: .utf8)
        }
        
        return ""
    }
    
    /// Save rclone configuration to app group storage
    func saveConfig(_ config: String) throws {
        try initialize()
        try config.write(to: configPath, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
    }
    
    /// Get list of configured remotes by parsing the config file directly
    func getRemotes() throws -> [String] {
        let config = try loadConfig()
        let remotes = parseConfigForRemotes(config)
        return remotes
    }
    
    private func parseConfigForRemotes(_ config: String) -> [String] {
        var remotes: [String] = []
        let lines = config.components(separatedBy: .newlines)
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let remoteName = String(trimmed.dropFirst().dropLast())
                if !remoteName.isEmpty {
                    remotes.append(remoteName)
                }
            }
        }
        
        return remotes
    }
    
    // MARK: - Direct File Operations
    
    /// List files in a remote directory without using RC API
    func listFiles(remote: String, path: String, completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void) {
        listFiles(remote: remote, path: path, onStart: nil, completion: completion)
    }

    /// `listFiles`, plus a signal for when this call's turn on the shared
    /// serial queue actually BEGINS.
    ///
    /// The gap between enqueueing and starting is unbounded — it is however
    /// long every operation ahead of us takes — and it is not evidence about
    /// the remote. A caller that wants to time the remote must start its clock
    /// at `onStart`, not at the call. Delivered on the main queue, at most
    /// once, and never after the completion.
    func listFiles(remote: String,
                   path: String,
                   onStart: (() -> Void)?,
                   completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void) {
        // Screenshot automation: serve the fictional dataset (feeds Space
        // Inspector / Doppel / Time Portal scans) — never hit the real server.
        if EnterSpaceScreenshotMode.isActive {
            let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let demo = EnterSpaceScreenshotMode.files(forRemote: remote, path: clean).map { (name, isDir, size, mime) in
                DirectRemoteFile(path: clean.isEmpty ? name : "\(clean)/\(name)", name: name,
                                 size: max(0, size), modTime: "2026-05-20T14:08:00.000Z",
                                 isDirectory: isDir, mimeType: mime)
            }
            onStart?()
            completion(.success(demo))
            return
        }
        // Use serial queue to prevent concurrent Go library access issues
        goOperationsQueue.async {
            // Our turn started. Report it before any work — including the
            // config load, which is work this call is fairly timed on — so the
            // caller's clock covers everything it can hold this remote to.
            if let onStart {
                DispatchQueue.main.async { onStart() }
            }
            self.beginGoOperation("\(remote):\(path)")
            defer { self.endGoOperation() }
            do {
                try self.initialize()
                // Load the config, the way `listBackupContents` already does.
                // Without this the Go side has no remotes at all and a listing
                // fails with `didn't find section in config file ("Stronghold")`
                // — or worse, sits there. It only ever LOOKED reliable because
                // some other feature had usually loaded the config first, so
                // whichever caller ran earliest in a session paid for it. The
                // reshape probe hit this the moment it moved from
                // `listBackupContentsChecked` (which loads) to `listFiles`
                // (which did not), and reported a healthy remote as unreadable.
                try self.ensureConfigLoaded()

                let files = try self.performDirectListOperation(remote: remote, path: path)

                DispatchQueue.main.async {
                    completion(.success(files))
                }

            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    private func performDirectListOperation(remote: String, path: String) throws -> [DirectRemoteFile] {
        try ensureConfigLoaded()

        // Strip trailing colon from remote name if present (e.g., "Mega:" -> "Mega")
        let cleanRemote = remote.hasSuffix(":") ? String(remote.dropLast()) : remote

        // Build full remote path
        let fullPath = path.isEmpty ? "\(cleanRemote):" : "\(cleanRemote):\(path)"
        print("[DirectRclone] listFiles: \(fullPath)")

        // Use paginated listing - get up to 10000 items at once
        let jsonResult: String = try listPaginated(fullPath, 10000)

        // Parse JSON response
        guard let data = jsonResult.data(using: .utf8),
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            print("[DirectRclone] Failed to parse list response")
            #if os(tvOS)
            // An unreadable answer is not an empty folder.
            throw NSError(domain: "DirectRcloneInterface", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to parse list response"])
            #else
            return []
            #endif
        }

        // Convert to DirectRemoteFile objects
        var files: [DirectRemoteFile] = []
        for item in items {
            // Go library returns lowercase keys: name, isDir, size, modTime
            guard let name = item["name"] as? String else { continue }

            let isDir = (item["isDir"] as? Bool) ?? false
            let size = (item["size"] as? Int64) ?? 0
            let modTimeStr = item["modTime"] as? String ?? ""

            files.append(DirectRemoteFile(
                path: path.isEmpty ? name : "\(path)/\(name)",
                name: name,
                size: size,
                modTime: modTimeStr,
                isDirectory: isDir,
                mimeType: nil
            ))
        }

        print("[DirectRclone] Listed \(files.count) files")
        return files
    }
    
    /// Download file directly without RC server
    func downloadFile(remote: String, remotePath: String, localPath: URL, progress: Progress, completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                
                // Create temporary file for download
                let tempFile = self.tempDirectory.appendingPathComponent(UUID().uuidString)
                
                // Perform direct rclone copy operation
                try self.performDirectDownload(remote: remote, remotePath: remotePath, localFile: tempFile, progress: progress)
                
                // Move to final location
                if FileManager.default.fileExists(atPath: localPath.path) {
                    try FileManager.default.removeItem(at: localPath)
                }
                try FileManager.default.moveItem(at: tempFile, to: localPath)
                
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    private func performDirectDownload(remote: String, remotePath: String, localFile: URL, progress: Progress) throws {
        // Placeholder for direct rclone download operation
        // This would integrate with the rclone Go library to perform:
        // rclone copy remote:remotePath localFile
        
        throw NSError(domain: "DirectRcloneInterface", code: -1, userInfo: [NSLocalizedDescriptionKey: "Direct operations not yet implemented"])
    }
    
    /// Upload file directly without RC server
    func uploadFile(remote: String, remotePath: String, localFile: URL, progress: Progress, completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                
                // Perform direct rclone copy operation
                try self.performDirectUpload(remote: remote, remotePath: remotePath, localFile: localFile, progress: progress)
                
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    private func performDirectUpload(remote: String, remotePath: String, localFile: URL, progress: Progress) throws {
        // Placeholder for direct rclone upload operation
        // This would integrate with the rclone Go library to perform:
        // rclone copy localFile remote:remotePath
        
        throw NSError(domain: "DirectRcloneInterface", code: -1, userInfo: [NSLocalizedDescriptionKey: "Direct operations not yet implemented"])
    }
    
    /// Create directory directly without RC server
    func createDirectory(remote: String, path: String, completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                // The native entry points read a process-global config; without
                // this a first operation in a process (or after another
                // instance loaded a different config) fails with "didn't find
                // section in config file".
                try self.ensureConfigLoaded()
                try self.performDirectMkdir(remote: remote, path: path)
                
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    private func performDirectMkdir(remote: String, path: String) throws {
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath = String(cleanPath.dropFirst())
        }
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        print("[DirectRclone] mkdir: \(remotePath)")
        try mkDir(remotePath)
        // .dir placeholder upload is handled by RemoteFiles.mkdir via RC API
        // (operations/copyfile — local→remote, known-size single PUT).
        // writeFileStream always uses S3 streaming multipart which hangs.
    }
    
    /// Delete file/directory directly without RC server
    func delete(remote: String, path: String, isDirectory: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                try self.ensureConfigLoaded()

                if isDirectory {
                    try self.performDirectRmdir(remote: remote, path: path)
                } else {
                    try self.performDirectDeleteFile(remote: remote, path: path)
                }

                DispatchQueue.main.async {
                    completion(.success(()))
                }

            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Delete file/directory directly without RC server (async version)
    func delete(remote: String, path: String, isDirectory: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delete(remote: remote, path: path, isDirectory: isDirectory) { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    private func performDirectDeleteFile(remote: String, path: String) throws {
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath = String(cleanPath.dropFirst())
        }
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        print("[DirectRclone] Deleting file: \(remotePath)")
        try deleteFile(remotePath, false)
        print("[DirectRclone] File deleted successfully")
    }

    private func performDirectRmdir(remote: String, path: String) throws {
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath = String(cleanPath.dropFirst())
        }
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        print("[DirectRclone] Deleting directory: \(remotePath)")
        try deleteFile(remotePath, true)
        print("[DirectRclone] Directory deleted successfully")
    }

    // MARK: - Server-side move

    /// Move a file or a whole directory WITHIN one remote, without the bytes
    /// passing through this device.
    ///
    /// Wraps the existing `RcloneRenameFile` binding (already used by the file
    /// browser's rename), and exists so callers get the two things the raw
    /// binding does not give them:
    ///
    ///   • `ensureConfigLoaded()` first. The native Go entry points read a
    ///     process-global config; calling one before the config has been
    ///     materialised operates against an empty remote list.
    ///   • the `goOperationsQueue`. Every other Direct* operation is serialised
    ///     on it precisely because concurrent Go access is not safe, and a move
    ///     racing a listing is exactly the shape that corrupts.
    ///
    /// Server-side-ness is the BACKEND's property, not this call's: rclone uses
    /// `DirMove` when the backend has it, per-object `Move` when it does not,
    /// and falls back to copy+delete below that. Callers that care about the
    /// difference — because it decides whether a move is free or is a full
    /// re-write of the data — must classify the backend themselves BEFORE
    /// calling this. See `ICloudDestinationReshape.capability(forBackendType:)`.
    ///
    /// - Parameters:
    ///   - remote: remote name without the colon.
    ///   - sourcePath / targetPath: remote-relative, no leading slash.
    /// `createDirectory`, run on the concurrent lane.
    func createDirectoryConcurrent(remote: String, path: String,
                                   completion: @escaping (Result<Void, Error>) -> Void) {
        goConcurrentQueue.async {
            self.goConcurrentLimit.wait()
            defer { self.goConcurrentLimit.signal() }
            do {
                try self.initialize()
                try self.ensureConfigLoaded()
                try self.performDirectMkdir(remote: remote, path: path)
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// `delete`, run on the concurrent lane.
    func deleteConcurrent(remote: String, path: String, isDirectory: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            goConcurrentQueue.async {
                self.goConcurrentLimit.wait()
                defer { self.goConcurrentLimit.signal() }
                do {
                    try self.initialize()
                    try self.ensureConfigLoaded()
                    if isDirectory {
                        try self.performDirectRmdir(remote: remote, path: path)
                    } else {
                        try self.performDirectDeleteFile(remote: remote, path: path)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `listFiles`, run on the concurrent lane.
    ///
    /// A single directory listing reads one path and shares nothing, so there
    /// is no reason for it to queue behind a whole-tree enumeration — and that
    /// is exactly what kept happening: a backup run reading
    /// `PCloud Syncs:iCloud Drive` holds the serial queue for many minutes,
    /// and every interactive listing in the app waited it out. The merge check
    /// needs six of these to say anything at all.
    ///
    /// Same trade as `moveServerSideConcurrent`, and it comes with the same
    /// caveat: use it for reads that stand alone, not for anything that has to
    /// be ordered against another operation.
    func listFilesConcurrent(remote: String,
                             path: String,
                             onStart: (() -> Void)? = nil,
                             completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void) {
        if EnterSpaceScreenshotMode.isActive {
            listFiles(remote: remote, path: path, onStart: onStart, completion: completion)
            return
        }
        goConcurrentQueue.async {
            // Report the start AFTER the semaphore, not before: the lane is
            // bounded, so time spent waiting for a slot is still queue time and
            // must not be charged to the destination.
            self.goConcurrentLimit.wait()
            defer { self.goConcurrentLimit.signal() }
            if let onStart { DispatchQueue.main.async { onStart() } }
            do {
                try self.initialize()
                try self.ensureConfigLoaded()
                let files = try self.performDirectListOperation(remote: remote, path: path)
                DispatchQueue.main.async { completion(.success(files)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - Ranged reads (in-process media streaming)
    // See docs/DIRECT-STREAMING.md for the whole path (AVPlayer → MediaStream loader → here → Go ReadRange).

    /// Media reads get their OWN queue. They used to share `goConcurrentLimit` (40 slots) with listings,
    /// moves and deletes, so a busy backup or Photos scan could leave a track waiting minutes for a
    /// slot — playback "spinning forever". The bound on concurrent reads is `rangeReadLimiter`.
    private static let rangeReadQueue = DispatchQueue(
        label: "com.blainemiller.respace.go-range-read", qos: .userInitiated, attributes: .concurrent)

    /// How many ranged reads run at once SELF-TUNES from the link's measured speed (see
    /// `StreamConcurrencyTuner`): 1…6, starting at 1 (a slow shared uplink must not be flooded); the rest wait asynchronously.
    static let rangeReadLimiter = RangeReadLimiter(adaptiveStart: 1, min: 1, max: 6)

    /// Bytes `[offset, offset+length)` of `remote:path`, read in-process.
    ///
    /// This is what lets AVPlayer stream a remote file with NO localhost server:
    /// the MediaStream package's direct resource loader calls it for every
    /// range AVFoundation asks for, and — unlike the RC HTTPS server — nothing
    /// here is a listener socket that iOS reclaims when the app is suspended,
    /// so audio keeps playing in the background.
    ///
    /// Runs on the CONCURRENT lane, not `goOperationsQueue`: a player issues
    /// overlapping ranges (and seeks cancel and reissue them), and on the serial
    /// queue a slow remote read would stall every listing in the app behind it.
    /// A single ranged read shares no Go state and holds no app-group file lock
    /// (it touches only the remote and an in-memory buffer), so it is safe while
    /// the app is suspending. A short result means EOF; empty means at/after EOF.
    /// The Go read itself is not interruptible; callers keep ranges small so a cancelled one is cheap.
    func readRange(remote: String, path: String, offset: Int64, length: Int64) async throws -> Data {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        return try await withStreamRetry("readRange", remote: remote) {
            let (data, seconds) = try await self.rangeReadSlot {
                try self.initialize()
                try self.ensureConfigLoadedForStreaming()
                return try rclone_readRange(remotePath, offset, length)
            }
            await Self.rangeReadLimiter.reportSuccess(bytes: data.count, seconds: seconds)
            return data
        }
    }

    /// One bounded unit of Go work for media streaming: waits for a turn WITHOUT blocking a thread
    /// (unbounded callers used to pile up blocked threads whenever reads stalled until nothing in
    /// the app could load), runs on the dedicated media queue, and gives the slot back as soon as it
    /// returns — so a caller sleeping between retries holds nothing.
    private func rangeReadSlot<T>(_ work: @escaping () throws -> T) async throws -> (T, Double) {
        try await Self.rangeReadLimiter.acquire()
        defer { Task { await Self.rangeReadLimiter.release() } }
        // A request cancelled while it waited (a seek moved on) never touches the network.
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(T, Double), Error>) in
            Self.rangeReadQueue.async {
                let started = Date()
                do { continuation.resume(returning: (try work(), Date().timeIntervalSince(started))) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Retries a streaming operation: up to `StreamRetryPolicy.maxAttempts` tries with growing,
    /// jittered delays, but only for errors that can pass (timeouts, resets, a slow or briefly
    /// unavailable server) — not for a missing file or a refused login. After a couple of failures
    /// idle connections are dropped so the next try is on a fresh one. Cancellation ends it at once.
    private func withStreamRetry<T>(_ operation: String, remote: String, _ body: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await body()
            } catch {
                attempt += 1
                // A timeout or dead connection means we are asking too much of this link.
                if StreamRetryPolicy.isRetryable(error), !(error is CancellationError) {
                    await Self.rangeReadLimiter.reportFailure()
                }
                guard let delay = StreamRetryPolicy.delay(afterFailedAttempt: attempt, error: error) else {
                    recordStreamFailure("\(operation) (gave up after \(attempt))", remote: remote, error: error)
                    throw error
                }
                recordStreamFailure("\(operation) (attempt \(attempt), retrying in \(String(format: "%.1f", delay))s)", remote: remote, error: error)
                if attempt >= 2 { resetNetworkConnections() }
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// Drops idle pooled HTTP connections inside the Go library. Keep-alive connections die silently
    /// while the phone sleeps, and the next request on one hangs until its deadline — so the app calls
    /// this when it comes back to the foreground.
    func resetNetworkConnections() {
        Self.rangeReadQueue.async { RcloneResetNetworkConnections() }
    }

    func fileSize(remote: String, path: String) async throws -> Int64? {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        let size: Int64 = try await withStreamRetry("fileSize", remote: remote) {
            let (size, _) = try await self.rangeReadSlot {
                try self.initialize()
                try self.ensureConfigLoadedForStreaming()
                return try rclone_rangeFileSize(remotePath)
            }
            return size
        }
        return size >= 0 ? size : nil
    }


    /// `moveServerSide`, run on the concurrent lane so callers can have many
    /// in flight at once.
    ///
    /// Safe to parallelise because a single-object move touches only its own
    /// two paths: no shared cursor, no global state, nothing another move can
    /// interleave with. The config is loaded under its own lock and cached, so
    /// the first arrival pays for it and the rest do not.
    func moveServerSideConcurrent(remote: String, sourcePath: String, targetPath: String) async throws {
        let source = "\(remote):\(sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))".precomposedStringWithCanonicalMapping
        let target = "\(remote):\(targetPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))".precomposedStringWithCanonicalMapping
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.goConcurrentQueue.async {
                self.goConcurrentLimit.wait()
                defer { self.goConcurrentLimit.signal() }
                do {
                    try self.initialize()
                    try self.ensureConfigLoaded()
                    try renameFile(source, target)
                    continuation.resume()
                } catch {
                    print("[DirectRclone] concurrent move FAILED: \(source) -> \(target): \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func moveServerSide(remote: String, sourcePath: String, targetPath: String) async throws {
        let source = "\(remote):\(sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))".precomposedStringWithCanonicalMapping
        let target = "\(remote):\(targetPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))".precomposedStringWithCanonicalMapping
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.goOperationsQueue.async {
                do {
                    try self.initialize()
                    try self.ensureConfigLoaded()
                    print("[DirectRclone] move: \(source) -> \(target)")
                    try renameFile(source, target)
                    continuation.resume()
                } catch {
                    print("[DirectRclone] move FAILED: \(source) -> \(target): \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Public Link Operations

    /// Generate a public link for a file or directory (sync version for internal use)
    func createPublicLinkSync(remote: String, path: String, expire: String?, unlink: Bool) throws -> String {
        try ensureConfigLoaded()

        // Remove leading slash from path - B2/S3 expects paths without leading slash
        var cleanPath = path
        while cleanPath.hasPrefix("/") {
            cleanPath = String(cleanPath.dropFirst())
        }

        let remotePath = remote + ":" + cleanPath
        let expireStr = expire ?? ""

        print("[DirectRclone] Generating public link for: \(remotePath)")
        let url = try generatePublicLink(remotePath, expireStr, unlink)
        print("[DirectRclone] Generated link: \(url)")

        return url
    }

    /// Generate a public link for a file or directory
    /// - Parameters:
    ///   - remote: The remote name (e.g., "B2")
    ///   - path: The path to the file or directory
    ///   - expire: Optional expiration duration (e.g., "1h", "24h", "7d")
    ///   - unlink: If true, removes the public link instead of creating one
    /// - Returns: The public URL as a string
    func createPublicLink(remote: String, path: String, expire: String? = nil, unlink: Bool = false) async throws -> String {
        // Capture all values as simple types before any async work
        let r = remote
        let p = path
        let e: String? = expire
        let u = unlink

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            self.goOperationsQueue.async {
                do {
                    let url = try self.createPublicLinkSync(remote: r, path: p, expire: e, unlink: u)
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Time Portal Sync Operations (for FPUI)
    #if !os(tvOS)

    /// Date formats tried when parsing snapshot directory names, mirroring the Go
    /// ListBackupSnapshots fallback list (which this replaced).
    private static let snapshotDateFormats: [String] = [
        "yyyy-MM-dd_HH-mm-ss",     // underscore separator (app default)
        "yyyy-MM-dd'T'HH-mm-ss",   // T separator with dashes
        "yyyy-MM-dd'T'HH:mm:ss",   // ISO 8601 standard
        "yyyyMMdd'T'HHmmss",       // compact
        "yyyyMMddHHmmss",          // compact no T
        "yyyy-MM-dd",              // date only
        "yyyyMMdd",                // date only compact
        "MM-dd-yyyy",              // US format
        "MM-dd-yyyy_HH-mm-ss",     // US with time
        "dd-MM-yyyy",              // European format
        "dd-MM-yyyy_HH-mm-ss",     // European with time
    ]

    /// Parse a snapshot directory name into a timestamp, trying the configured
    /// format first, then the common fallbacks. UTC to match the Go code's
    /// time.Parse behavior (no zone in the names → UTC).
    private static func parseSnapshotTimestamp(_ name: String, preferredFormat: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.isLenient = false
        var formats = snapshotDateFormats
        if !preferredFormat.isEmpty {
            formats.insert(preferredFormat, at: 0)
        }
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: name) { return date }
        }
        return nil
    }

    /// Enumerate snapshot directories with a SINGLE listing of the backup dir.
    ///
    /// This replaces the Go ListBackupSnapshots binding, which additionally listed
    /// the contents of EVERY snapshot directory to pre-compute fileCount/totalSize —
    /// an N+1 pattern that took tens of seconds on remotes with many snapshots and,
    /// because all Go calls share goOperationsQueue, stalled every other rclone
    /// operation behind it. fileCount/totalSize are optional in the UI, so they're
    /// left nil here.
    ///
    /// Must be called with the config loaded (performDirectListOperation ensures it).
    private func listSnapshotDirectoriesSync(
        remote: String,
        backupBasePath: String,
        dateFormat: String,
        source: BackupSource
    ) throws -> [BackupSnapshot] {
        let entries: [DirectRemoteFile]
        do {
            entries = try performDirectListOperation(remote: remote, path: backupBasePath)
        } catch {
            // Backup dir may simply not exist yet — same contract as the Go code.
            if error.localizedDescription.localizedCaseInsensitiveContains("not found") {
                return []
            }
            throw error
        }

        var snapshots: [BackupSnapshot] = []
        for entry in entries where entry.isDirectory {
            let dirName = (entry.name as NSString).lastPathComponent
            guard let timestamp = Self.parseSnapshotTimestamp(dirName, preferredFormat: dateFormat) else {
                continue // Non-timestamp directory — not a snapshot
            }
            snapshots.append(BackupSnapshot(
                path: "\(backupBasePath)/\(dirName)",
                timestamp: timestamp,
                source: source,
                fileCount: nil,
                totalSize: nil
            ))
        }
        print("[DirectRclone] listSnapshotDirectories: \(snapshots.count) snapshot(s) in \(remote):\(backupBasePath)")
        return snapshots
    }

    /// Discover file versions synchronously (for use in File Provider UI extension)
    /// - Parameters:
    ///   - remote: The remote name
    ///   - filePath: The file path to find versions for
    /// - Returns: Array of FileVersion objects
    func discoverFileVersionsSync(remote: String, filePath: String) throws -> [FileVersion] {
        try ensureConfigLoaded()

        // Get versioning config for this remote
        guard let config = SharedData.versioningConfig(for: remote), config.enabled else {
            return [] // Versioning not enabled
        }

        // Split path into components
        let pathComponents = filePath.split(separator: "/")

        // Root-level files cannot have versions (need at least folder/file)
        guard pathComponents.count >= 2 else {
            print("[DirectRclone] Root-level file, versioning not supported")
            return []
        }

        // Use the TOP-LEVEL folder for versioning (same as backupBeforeModify)
        let topLevelFolder = String(pathComponents[0])
        let backupDirName = config.backupDirName(for: topLevelFolder)
        let backupBasePath = "\(topLevelFolder)/\(backupDirName)"

        // The relative path within backup is everything after the top-level folder
        let relativePathInBackup = pathComponents.dropFirst().joined(separator: "/")

        print("[DirectRclone] Looking for versions: topFolder=\(topLevelFolder), backupBase=\(backupBasePath), relativePath=\(relativePathInBackup)")

        print("[DirectRclone] Listing snapshots at: \(remote):\(backupBasePath) with format: \(config.dateFormat)")

        // List backup snapshots (single listing — no per-snapshot enumeration)
        var snapshots = try listSnapshotDirectoriesSync(
            remote: remote,
            backupBasePath: backupBasePath,
            dateFormat: config.dateFormat,
            source: .remoteVersioning(remoteName: remote)
        )
        print("[DirectRclone] Parsed \(snapshots.count) snapshots")

        // Fix snapshot paths if they're missing the top-level folder prefix
        // This handles cases where the Go code returns paths relative to the versioning dir
        snapshots = snapshots.map { snapshot in
            var correctedPath = snapshot.path
            if !correctedPath.hasPrefix(topLevelFolder + "/") && correctedPath.hasPrefix(backupDirName) {
                correctedPath = "\(topLevelFolder)/\(correctedPath)"
                print("[DirectRclone] Corrected snapshot path: \(snapshot.path) -> \(correctedPath)")
            }
            return BackupSnapshot(
                id: snapshot.id,
                path: correctedPath,
                timestamp: snapshot.timestamp,
                source: snapshot.source,
                fileCount: snapshot.fileCount,
                totalSize: snapshot.totalSize
            )
        }

        for snapshot in snapshots {
            print("[DirectRclone]   - Snapshot: \(snapshot.path) at \(snapshot.timestamp)")
        }

        // Find versions of this specific file
        var fileVersions: [FileVersion] = []
        for snapshot in snapshots {
            // Check if file exists in this snapshot (use relative path to preserve folder structure)
            let versionPath = "\(snapshot.path)/\(relativePathInBackup)"
            print("[DirectRclone] Checking for version at: \(versionPath)")
            do {
                let info = try getFileInfoSync(remote: remote, path: versionPath)
                // Check if file exists
                guard let exists = info["exists"] as? Bool, exists else {
                    print("[DirectRclone] File does not exist at: \(versionPath)")
                    continue
                }
                // Get size - use NSNumber for safe conversion from JSON numeric types
                let sizeVal: Int64
                if let sizeNumber = info["size"] as? NSNumber {
                    sizeVal = sizeNumber.int64Value
                } else {
                    print("[DirectRclone] Could not parse size for: \(versionPath)")
                    continue
                }
                let version = FileVersion(
                    originalPath: filePath,
                    backupPath: versionPath,
                    timestamp: snapshot.timestamp,
                    size: sizeVal,
                    source: .remoteVersioning(remoteName: remote)
                )
                fileVersions.append(version)
                print("[DirectRclone] Found version: \(versionPath) size=\(sizeVal)")
            } catch {
                // File doesn't exist in this snapshot, continue
                print("[DirectRclone] Error checking \(versionPath): \(error.localizedDescription)")
                continue
            }
        }

        return fileVersions.sorted { $0.timestamp > $1.timestamp }
    }

    /// Get file info synchronously (for FPUI extension)
    func getFileInfoSync(remote: String, path: String) throws -> [String: Any] {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping

        let jsonResult = try rclone_getFileInfo(remotePath)
        guard let data = jsonResult.data(using: .utf8),
              let info = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "DirectRclone", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid file info response"])
        }
        return info
    }

    /// Why `getFileInfoSync` said a file does not exist. The Go side answers
    /// `{"exists":false}` for EVERY failure, an unreachable service included,
    /// so "not there" and "could not ask" look the same. The size probe does
    /// tell them apart (it only swallows not-found). Returns normally when the
    /// file is really absent; throws when the service could not be asked.
    func confirmMissingSync(remote: String, path: String) throws {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let remotePath = "\(remote):\(cleanPath)".precomposedStringWithCanonicalMapping
        let size = try rclone_rangeFileSize(remotePath)
        if size >= 0 {
            // One call says absent, the other present: nothing can be concluded.
            throw NSError(domain: "DirectRclone", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "file info unavailable: connection reset"])
        }
    }

    /// Restore a file version synchronously (for use in File Provider UI extension)
    /// - Parameters:
    ///   - remote: The remote name
    ///   - backupPath: Path to the backup file
    ///   - originalPath: Original file path to restore to
    func restoreVersionSync(remote: String, backupPath: String, originalPath: String) throws {
        try ensureConfigLoaded()

        let backup = "\(remote):\(backupPath)".precomposedStringWithCanonicalMapping
        let original = "\(remote):\(originalPath)".precomposedStringWithCanonicalMapping

        // Create a safety backup directory
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let timestamp = formatter.string(from: Date())
        let parentPath = (originalPath as NSString).deletingLastPathComponent
        let safetyDir = parentPath.isEmpty ? ".restore-safety/\(timestamp)" : "\(parentPath)/.restore-safety/\(timestamp)"
        let safety = "\(remote):\(safetyDir)".precomposedStringWithCanonicalMapping

        try rclone_restoreVersion(backup, original, safety)
    }

    // MARK: - Native object versions (S3 and compatible, B2)

    private static var historySupportCache: [String: FileProviderVersioning.HistorySupport] = [:]
    private static let historySupportLock = NSLock()

    /// Whether the remote's backend keeps old object versions rclone can list.
    /// Memoised per remote: the answer comes from the config, which is read from
    /// the Keychain, and callers ask once per item.
    func historySupport(remote: String) -> FileProviderVersioning.HistorySupport {
        Self.historySupportLock.lock()
        if let cached = Self.historySupportCache[remote] { Self.historySupportLock.unlock(); return cached }
        Self.historySupportLock.unlock()
        let config = loadConfigFromAllSources()
        guard !config.isEmpty, let type = getRemoteType(from: config, remoteName: remote) else { return .none }
        let provider = FileProviderVersioning.configValue(config: config, section: remote, key: "provider")
        let support = FileProviderVersioning.historySupport(backendType: type, s3Provider: provider)
        Self.historySupportLock.lock()
        Self.historySupportCache[remote] = support
        Self.historySupportLock.unlock()
        return support
    }

    /// The live and old versions of one file, newest first. Only the current
    /// version comes back when the bucket has versioning off.
    func listObjectVersionsSync(remote: String, path: String) throws -> [FileProviderVersioning.ObjectVersion] {
        try ensureConfigLoaded()
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let dir = (clean as NSString).deletingLastPathComponent
        let name = (clean as NSString).lastPathComponent
        let fullPath = "\(FileProviderVersioning.versionsRemote(remote)):\(dir)".precomposedStringWithCanonicalMapping
        let json = try listPaginated(fullPath, 10000)
        guard let data = json.data(using: .utf8),
              let items = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        let listing = items.compactMap { item -> (name: String, isDir: Bool, size: Int64, modTime: String)? in
            guard let n = item["name"] as? String else { return nil }
            return (n, (item["isDir"] as? Bool) ?? false, (item["size"] as? NSNumber)?.int64Value ?? 0, item["modTime"] as? String ?? "")
        }
        return FileProviderVersioning.objectVersions(of: name, in: listing)
    }

    /// Makes an old version the live file again. The old version is copied over
    /// the live path, which writes a NEW version: nothing is lost, the version
    /// that was live stays in the history.
    func restoreObjectVersionSync(remote: String, path: String, version: FileProviderVersioning.ObjectVersion) throws {
        guard !version.isCurrent else { return }
        try ensureConfigLoaded()
        let clean = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let dir = (clean as NSString).deletingLastPathComponent
        let versionedPath = dir.isEmpty ? version.listedName : "\(dir)/\(version.listedName)"
        let src = "\(FileProviderVersioning.versionsRemote(remote)):\(versionedPath)".precomposedStringWithCanonicalMapping
        let dst = "\(remote):\(clean)".precomposedStringWithCanonicalMapping
        try rclone_copyTo(src, dst)
    }
    #endif // !os(tvOS)

    /// Ensure config is loaded from Keychain and available to Go library.
    ///
    /// IDEMPOTENT (see the [ConfSync] gate block above): this is called
    /// before EVERY Direct operation, so it must no-op fast when nothing
    /// changed — the pre-gate version re-ran the full write + Keychain +
    /// scrypt + Go-parse pipeline per op, the tvOS ~1 Hz churn loop.
    /// For media streaming: once the config has been loaded into the Go library in this process it
    /// stays valid until a real config change invalidates `loadedState`, so do NOT re-run the
    /// keychain → file → scrypt → Go pipeline every 15 s the way `ensureConfigLoaded` does. That
    /// reload reads the keychain, which is unavailable while the device is locked — so a track that
    /// kept playing for the first few seconds of a lock failed every range read after the TTL,
    /// stalling playback, the next track and the metadata with it.
    private func ensureConfigLoadedForStreaming() throws {
        loadedStateLock.lock()
        let alreadyLoaded = loadedState != nil
        loadedStateLock.unlock()
        if alreadyLoaded { return }
        try ensureConfigLoaded()
    }

    /// The last few streaming failures, kept in the app's own defaults so a bug report from a
    /// device can say WHY a range read failed (remote name and error text only — never paths).
    private func recordStreamFailure(_ operation: String, remote: String, error: Error) {
        var list = UserDefaults.standard.stringArray(forKey: "directStream.recentFailures") ?? []
        list.append("\(ISO8601DateFormatter().string(from: Date())) \(operation) [\(remote)] \(error.localizedDescription)")
        UserDefaults.standard.set(Array(list.suffix(8)), forKey: "directStream.recentFailures")
    }

    #if os(tvOS)
    /// Apple TV: direct calls share the running server's Go config. Make sure
    /// it is loaded from the server's own file (seeded from the reconciled
    /// copies); never write a config from the Keychain or move Go to another
    /// file.
    private func ensureServerConfigLoaded() throws {
        let rclone = Rclone.getInstance()
        rclone.tvSeedConfigFileIfNeeded()
        let content = (try? String(contentsOf: rclone.configPath, encoding: .utf8)) ?? ""
        if content.contains("RCLONE_ENCRYPT_V0:"),
           RcloneConfPasswordManager.password?.isEmpty != false {
            throw Self.unreadableEncryptedConfig
        }
        rclone.reloadConfigFromDisk()
        guard rclone.tvServerConfigIsUsable else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No rclone configuration found"])
        }
        loadedStateLock.lock()
        let loaded = loadedState != nil
        loadedStateLock.unlock()
        if loaded { return }
        // First call, or the config changed: load the server's own file with
        // the conf password and custom variables, which the server may not
        // have set up in this process yet.
        initScryptCache(scryptCacheDirectoryPath, scryptCacheSecret(createIfMissing: true))
        try rcloneLoadConfigNative(rclone.configPath.path, tempDirectory.path)
        loadedStateLock.lock()
        loadedState = LoadedConfigState(configHash: "", passwordHash: "", refreshedAt: Date())
        loadedStateLock.unlock()
    }
    #endif

    private static var unreadableEncryptedConfig: NSError {
        NSError(domain: "DirectRcloneInterface", code: -2, userInfo: [
            NSLocalizedDescriptionKey:
                "Your rclone configuration is encrypted and its password could not be read "
                + "from the keychain, so none of your remotes can be opened. This is not a "
                + "problem with the configuration itself — unlock the login keychain (or "
                + "allow Enter Space access when macOS asks) and try again."
        ])
    }

    private func ensureConfigLoaded() throws {
        #if os(tvOS)
        if sources == nil {
            try ensureServerConfigLoaded()
            return
        }
        #endif

        // FAST PATH 1 — a recent successful load is trusted outright: no
        // master read, no Keychain, no file write. Real config changes
        // invalidate `loadedState` via the change notification, so this only
        // ever skips truly redundant work.
        let now = Date()
        loadedStateLock.lock()
        if let state = loadedState,
           now.timeIntervalSince(state.refreshedAt) < Self.loadedConfigTTL,
           FileManager.default.fileExists(atPath: configPath.path) {
            ensureSkips += 1
            loadedStateLock.unlock()
            logEnsureSkipSummaryIfDue()
            return
        }
        loadedStateLock.unlock()

        // Load config from Keychain (master chain: Keychain → file → Documents)
        let config = loadConfigFromAllSources()

        if config.isEmpty {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No rclone configuration found"])
        }

        // AN ENCRYPTED CONFIG WITH NO PASSWORD IS UNREADABLE, NOT EMPTY.
        //
        // The working copy is stored in its `RCLONE_ENCRYPT_V0:` form when the
        // user has set a conf password. If that password cannot be read — the
        // keychain declining with -25308 is the case that happened — the Go
        // library loads a config it cannot decrypt and every remote simply is
        // not there. What the user sees is
        //
        //     didn't find section in config file ("Stronghold")
        //
        // which reads as "your remote is gone", and is nothing of the sort.
        //
        // Saying so plainly here costs one string comparison and turns a
        // frightening message into an actionable one.
        if config.hasPrefix("# Encrypted rclone configuration File")
            || config.contains("RCLONE_ENCRYPT_V0:") {
            let password = sources.map { $0.confPassword } ?? RcloneConfPasswordManager.password
            if password?.isEmpty != false {
                throw Self.unreadableEncryptedConfig
            }
        }

        // The scrypt key cache secret: stable, device-local, shared with the
        // extension (see `scryptCacheSecret` in Rclone.swift). Only the app
        // may mint it.
        #if FILE_PROVIDER_EXTENSION
        let encryptionPassword = sources?.scryptCacheSecret ?? scryptCacheSecret(createIfMissing: false)
        #else
        let encryptionPassword = sources?.scryptCacheSecret ?? scryptCacheSecret(createIfMissing: true)
        #endif
        let passwordSource = encryptionPassword.isEmpty ? "none" : "device-local secret"

        // FAST PATH 2 — same config bytes + same scrypt password as the last
        // full load into the Go library: refresh the TTL and skip the file
        // write, the scrypt init, and the Go re-parse entirely.
        let configHash = Self.sha256Hex(config)
        let passwordHash = Self.sha256Hex(encryptionPassword)
        loadedStateLock.lock()
        if let state = loadedState,
           state.configHash == configHash,
           state.passwordHash == passwordHash,
           FileManager.default.fileExists(atPath: configPath.path) {
            loadedState?.refreshedAt = now
            ensureSkips += 1
            loadedStateLock.unlock()
            logEnsureSkipSummaryIfDue()
            return
        }
        // Something changed (or first load this process) — drop the cache
        // now so a failure below forces a clean retry on the next operation.
        loadedState = nil
        loadedStateLock.unlock()

        // FULL (RE)LOAD.
        // Write config to the file path so Go library can read it — but only
        // when the bytes actually differ (tvOS: parent dir is purgeable
        // Library/Caches — recreate it first).
        try? FileManager.default.createDirectory(at: configPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? String(contentsOf: configPath, encoding: .utf8)) != config {
            try config.write(to: configPath, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath.path)
            print("[DirectRclone] Wrote config (\(config.count) chars)")
        }

        // Same directory as every other scrypt-cache init in either process —
        // the Go cache dir is a process global, so a second location makes
        // keys vanish depending on which init ran last.
        let cacheDir = sources?.scryptCacheDirectory ?? scryptCacheDirectoryPath

        // Initialize scrypt cache BEFORE loading config (required for encrypted remotes)
        print("[DirectRclone] Initializing scrypt cache (password source: \(passwordSource))")
        initScryptCache(cacheDir, encryptionPassword)

        // Initialize the Go library with the config path
        try setConfigPath(configPath.path)

        // Load the config into the Go library
        if let sources {
            try rcloneLoadConfigNative(configPath.path, tempDirectory.path,
                                       customEnvVars: sources.customEnvVarsJSON,
                                       confPassword: sources.confPassword)
        } else {
            try rcloneLoadConfigNative(configPath.path, tempDirectory.path)
        }
        print("[DirectRclone] Config loaded into Go library")

        loadedStateLock.lock()
        loadedState = LoadedConfigState(configHash: configHash,
                                        passwordHash: passwordHash,
                                        refreshedAt: Date())
        loadedStateLock.unlock()
        logEnsureReload()
    }

    // MARK: - [ConfSync] gate logging

    /// One rate-limited proof line per ACTUAL Go-library (re)load.
    private func logEnsureReload() {
        let now = Date()
        loadedStateLock.lock()
        let allowed = now.timeIntervalSince(ensureReloadLogAt) >= 1
        if allowed { ensureReloadLogAt = now }
        loadedStateLock.unlock()
        guard allowed else { return }
        let line = "[ConfSync] reload reason=direct-op (config bytes or scrypt password changed, or first load this process)"
        print(line)
        os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").notice("\(LogRedaction.text(line), privacy: .public)")
    }

    /// Periodic summary of gated-out redundant loads, so the device log
    /// PROVES the churn loop is dead (skips happening, reloads rare).
    private func logEnsureSkipSummaryIfDue() {
        loadedStateLock.lock()
        var line: String?
        let elapsed = Date().timeIntervalSince(ensureSkipSummaryAt)
        if ensureSkips >= 1000 || (ensureSkips >= 10 && elapsed >= 300) {
            line = "[ConfSync] direct-op gate: skipped \(ensureSkips) redundant config load(s) in \(Int(elapsed))s"
            ensureSkips = 0
            ensureSkipSummaryAt = Date()
        }
        loadedStateLock.unlock()
        if let line {
            print(line)
            os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ConfSync").notice("\(LogRedaction.text(line), privacy: .public)")
        }
    }

    private static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Check if a remote supports public link generation
    /// - Parameter remote: The remote name (e.g., "B2")
    /// - Returns: True if the remote supports public links
    func checkSupportsPublicLink(remote: String) -> Bool {
        print("checkSupportsPublicLink called for remote: '\(remote)'")

        // Try to get config from multiple sources
        let config = loadConfigFromAllSources()
        print("Loaded config length: \(config.count) chars")

        if config.isEmpty {
            print("No config found - cannot determine remote type")
            return false
        }

        // Parse config to find the remote's type
        guard let remoteType = getRemoteType(from: config, remoteName: remote) else {
            print("Could not find type for remote '\(remote)' in config")
            return false
        }

        print("Found remote type: '\(remoteType)' for remote '\(remote)'")

        // List of remote types that support public links (LinkSharing feature)
        let supportedTypes: Set<String> = [
            "b2", "s3", "dropbox", "drive", "onedrive", "box", "pcloud",
            "mega", "storj", "sharepoint", "yandex", "koofr", "linkbox",
            "seafile", "fichier", "putio"
        ]

        let isSupported = supportedTypes.contains(remoteType.lowercased())
        print("Remote type '\(remoteType)' supports public links: \(isSupported)")
        return isSupported
    }

    /// Load config from multiple possible sources
    /// Public so view code can introspect alias remotes without each
    /// caller re-implementing the file/RC fallback chain.
    public func loadConfigFromAllSources() -> String {
        if let sources { return sources.config() }
        // Source 1: Try Keychain (where the actual config is stored)
        if let keychainConfig = KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey), !keychainConfig.isEmpty {
            return keychainConfig
        }
        print("📋 [ConfigLoad] Keychain returned empty/nil")

        // Source 2: Try the file at configPath
        if let fileConfig = try? String(contentsOf: configPath, encoding: .utf8), !fileConfig.isEmpty {
            print("📋 [ConfigLoad] Loaded from file (\(fileConfig.count) chars)")
            return fileConfig
        }
        print("📋 [ConfigLoad] File not found or empty")

        // Source 3: Try Documents/rclone.conf in app group (never on tvOS,
        // where nothing can be written there)
        #if !os(tvOS)
        if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            let documentsConfig = appGroupURL.appendingPathComponent("Documents/rclone.conf")
            if let config = try? String(contentsOf: documentsConfig, encoding: .utf8), !config.isEmpty {
                print("📋 [ConfigLoad] Loaded from Documents (\(config.count) chars)")
                return config
            }
        }
        #endif

        print("⚠️ [ConfigLoad] No config found in any source (Keychain, file, Documents)")
        return ""
    }

    /// Remote types that are not supported in the File Provider Extension
    private static var unsupportedFPERemoteTypes: Set<String> {
        Provider.excludedProviderTypes
    }

    /// Check if a remote is or wraps an unsupported type for FPE
    /// - Parameter remoteName: The name of the remote to check
    /// - Returns: true if the remote is or wraps an unsupported remote type
    func isFilenOrWrapsFilenRemote(_ remoteName: String) -> Bool {
        return isUnsupportedFPERemote(remoteName)
    }

    /// Check if a remote is or wraps an unsupported type for FPE
    /// - Parameter remoteName: The name of the remote to check
    /// - Returns: true if the remote is or wraps an unsupported remote type
    func isUnsupportedFPERemote(_ remoteName: String) -> Bool {
        return unsupportedFPEReason(remoteName) != nil
    }

    /// Why the File Provider extension cannot serve a remote.
    enum UnsupportedFPEReason: Equatable {
        /// The remote is, or wraps, a path on this device's filesystem. The
        /// extension's sandbox cannot open the app's folder bookmarks — but
        /// the app's own in-process rclone (the FSKit volume) can.
        case localPath
        /// The remote is, or wraps, a provider type the extension cannot host.
        case providerType
    }

    /// Like `isUnsupportedFPERemote`, but says WHY, so callers can tell a
    /// local folder (which the FSKit volume can still serve) from a provider
    /// the extension cannot host. The first reason found along the wrap chain
    /// wins.
    func unsupportedFPEReason(_ remoteName: String) -> UnsupportedFPEReason? {
        let config = loadConfigFromAllSources()
        if config.isEmpty {
            print("📋 [FPE-FILTER] config is empty for remote '\(remoteName)' — passing through as supported")
            return nil
        }
        let result = unsupportedFPEReason(config: config, remoteName: remoteName, visited: [])
        if let result {
            let remoteType = getRemoteType(from: config, remoteName: remoteName) ?? "unknown"
            let remotePath = getRemotePath(from: config, remoteName: remoteName) ?? "nil"
            print("📋 [FPE-FILTER] remote '\(remoteName)' type=\(remoteType) path=\(remotePath) → UNSUPPORTED (\(result))")
        }
        return result
    }

    /// Recursively check if a remote is or wraps an unsupported type
    private func unsupportedFPEReason(config: String, remoteName: String, visited: Set<String>) -> UnsupportedFPEReason? {
        // Prevent infinite loops from circular references
        if visited.contains(remoteName) {
            return nil
        }
        var newVisited = visited
        newVisited.insert(remoteName)

        guard let remoteType = getRemoteType(from: config, remoteName: remoteName) else {
            return nil
        }

        // Check if this is a directly unsupported remote type
        if Self.unsupportedFPERemoteTypes.contains(remoteType.lowercased()) {
            return .providerType
        }
        
        // Checks if remote uses a local path if so FPE cannot access main app shared bookmarks...
        if !SharedData.fileProviderServesLocalFolders,
           let remotePath = getRemotePath(from: config, remoteName: remoteName), isRemotePathLocal(remotePath: remotePath) {
            return .localPath
        }

        // Check if this is a wrapper remote (alias, crypt, chunker, compress, combine, hasher, union)
        let wrapperTypes = ["alias", "crypt", "chunker", "compress", "combine", "hasher", "union"]
        if wrapperTypes.contains(remoteType.lowercased()) {
            // Get the wrapped remote(s) from the config
            let wrappedRemotes = getWrappedRemotes(from: config, remoteName: remoteName, remoteType: remoteType)
            for wrappedRemote in wrappedRemotes {
                if let reason = unsupportedFPEReason(config: config, remoteName: wrappedRemote, visited: newVisited) {
                    return reason
                }
            }
        }

        return nil
    }

    /// Get the remote(s) that a wrapper remote wraps
    private func getWrappedRemotes(from config: String, remoteName: String, remoteType: String) -> [String] {
        let lines = config.components(separatedBy: .newlines)
        var inTargetSection = false
        var wrappedRemotes: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Check for section header
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let sectionName = String(trimmed.dropFirst().dropLast())
                inTargetSection = (sectionName == remoteName)
                continue
            }

            // If we're in the target section, look for remote references
            if inTargetSection {
                // Different wrapper types use different config keys
                // alias: remote = remotename:path
                // crypt: remote = remotename:path
                // chunker: remote = remotename:path
                // compress: remote = remotename:path
                // hasher: remote = remotename:path
                // union: upstreams = remote1:path remote2:path ...
                // combine: upstreams = dir1=remote1:path dir2=remote2:path ...

                if trimmed.hasPrefix("remote") && trimmed.contains("=") {
                    let parts = trimmed.split(separator: "=", maxSplits: 1)
                    if parts.count == 2 {
                        let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                        // Extract remote name (before the colon)
                        if let colonIndex = value.firstIndex(of: ":") {
                            let wrappedName = String(value[..<colonIndex])
                            if !wrappedName.isEmpty {
                                wrappedRemotes.append(wrappedName)
                            }
                        }
                    }
                } else if trimmed.hasPrefix("upstreams") && trimmed.contains("=") {
                    let parts = trimmed.split(separator: "=", maxSplits: 1)
                    if parts.count == 2 {
                        let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                        // upstreams can be space-separated and may have dir= prefix
                        let upstreamParts = value.split(separator: " ")
                        for part in upstreamParts {
                            var remotePart = String(part)
                            // Handle combine format: dir=remote:path
                            if remotePart.contains("=") {
                                let eqParts = remotePart.split(separator: "=", maxSplits: 1)
                                if eqParts.count == 2 {
                                    remotePart = String(eqParts[1])
                                }
                            }
                            // Extract remote name (before the colon)
                            if let colonIndex = remotePart.firstIndex(of: ":") {
                                let wrappedName = String(remotePart[..<colonIndex])
                                if !wrappedName.isEmpty {
                                    wrappedRemotes.append(wrappedName)
                                }
                            }
                        }
                    }
                }
            }

            // If we hit another section, stop looking
            if inTargetSection && trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                break
            }
        }

        return wrappedRemotes
    }

    /// Extract the type of a remote from the config string
    private func getRemoteType(from config: String, remoteName: String) -> String? {
        let lines = config.components(separatedBy: .newlines)
        var inTargetSection = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Check for section header
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let sectionName = String(trimmed.dropFirst().dropLast())
                inTargetSection = (sectionName == remoteName)
                continue
            }

            // If we're in the target section, look for the type line
            if inTargetSection && trimmed.hasPrefix("type") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    return String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }

            // If we hit another section, stop looking
            if inTargetSection && trimmed.hasPrefix("[") {
                break
            }
        }

        return nil
    }
    
    private func isRemotePathLocal(remotePath: String) -> Bool {
        return remotePath.contains(":") == false
    }

    /// If `remoteName` is an `alias` backend whose `remote` field is a plain
    /// local filesystem path (no `:` and no other backend prefix), return the
    /// resolved local path. Otherwise nil.
    ///
    /// Used by the in-app code editor: when the user edits a file under a
    /// "local alias" remote, we want to treat it as a real local file so Git
    /// operations and the no-mirror-needed fast path light up automatically,
    /// instead of falsely offering to set up rclone mirroring for a folder
    /// that already lives on disk.
    public func localPathForAliasRemote(_ remoteName: String) -> String? {
        let config = loadConfigFromAllSources()
        guard let type = getRemoteType(from: config, remoteName: remoteName),
              type.lowercased() == "alias" else {
            return nil
        }
        // Walk the section for this remote, find the `remote = ...` line.
        let lines = config.components(separatedBy: .newlines)
        var inSection = false
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let name = String(trimmed.dropFirst().dropLast())
                if inSection { break }       // moved past target section
                inSection = (name == remoteName)
                continue
            }
            guard inSection else { continue }
            if trimmed.hasPrefix("remote") && trimmed.contains("=") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                var value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                // Strip ALL surrounding quote layers — the in-app rclone
                // config writer triple-quotes paths (`remote="""/path/"""`)
                // to disambiguate paths that contain quotes themselves.
                // Stripping a single pair would leave `""…""` and the
                // resulting path is non-existent → git panel hides on
                // every open. Loop until the outer layer isn't a quote.
                while value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
                    value = String(value.dropFirst().dropLast())
                }
                // Local path = no backend-prefix colon. ('/' as first char OR no ':' anywhere
                // OR Windows-style drive letter — we only really ship Apple but keep it lenient.)
                if !value.isEmpty && !value.contains(":") {
                    // Expand ~ to home. `homeDirectoryForCurrentUser` is
                    // macOS-only; on iOS we fall back to NSHomeDirectory()
                    // which returns the app's container root — the only
                    // sensible "home" inside the sandbox.
                    if value.hasPrefix("~/") {
                        let home: String
                        #if os(macOS)
                        home = FileManager.default.homeDirectoryForCurrentUser.path
                        #else
                        home = NSHomeDirectory()
                        #endif
                        value = home + String(value.dropFirst(1))
                    }
                    return value
                }
                return nil
            }
        }
        return nil
    }

    /// Extract the path of a remote from the config string
    private func getRemotePath(from config: String, remoteName: String) -> String? {
        let lines = config.components(separatedBy: .newlines)
        var inTargetSection = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Check for section header
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let sectionName = String(trimmed.dropFirst().dropLast())
                inTargetSection = (sectionName == remoteName)
                continue
            }

            // If we're in the target section, look for the type line
            if inTargetSection && trimmed.hasPrefix("remote") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    var v = String(parts[1]).trimmingCharacters(in: .whitespaces)
                    // Strip nested quote-wrapping the same way
                    // localPathForAliasRemote does — same on-disk format.
                    while v.count >= 2 && v.hasPrefix("\"") && v.hasSuffix("\"") {
                        v = String(v.dropFirst().dropLast())
                    }
                    return v
                }
            }

            // If we hit another section, stop looking
            if inTargetSection && trimmed.hasPrefix("[") {
                break
            }
        }

        return nil
    }

    // MARK: - Time Portal / Versioning Operations
    #if !os(tvOS)

    /// List all backup snapshots in a backup directory
    /// - Parameters:
    ///   - remote: The remote name (e.g., "B2")
    ///   - backupBasePath: Path to backup directory (e.g., "folder/.folder-versioning")
    ///   - dateFormat: Date format used in snapshot directory names (e.g., "yyyy-MM-dd_HH-mm-ss")
    /// - Returns: Array of BackupSnapshot objects
    func listBackupSnapshots(remote: String, backupBasePath: String, dateFormat: String) async throws -> [BackupSnapshot] {
        // Screenshot automation: fictional version history for Time Portal.
        if EnterSpaceScreenshotMode.isActive {
            let now = Date()
            let snaps: [(TimeInterval, String, Int, Int64)] = [
                (-2 * 3600,    "2026-05-20_14-08-00", 128, 4_820_000_000),
                (-26 * 3600,   "2026-05-19_02-00-00", 124, 4_660_000_000),
                (-3 * 86400,   "2026-05-17_02-00-00", 119, 4_410_000_000),
                (-7 * 86400,   "2026-05-13_02-00-00", 112, 4_080_000_000),
                (-30 * 86400,  "2026-04-20_02-00-00",  98, 3_590_000_000),
            ]
            return snaps.map { (off, name, fc, sz) in
                BackupSnapshot(path: "\(backupBasePath)/\(name)",
                               timestamp: now.addingTimeInterval(off),
                               source: .remoteVersioning(remoteName: remote),
                               fileCount: fc, totalSize: sz)
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    // Single listing of the backup dir; no per-snapshot enumeration.
                    let snapshots = try self.listSnapshotDirectoriesSync(
                        remote: remote,
                        backupBasePath: backupBasePath,
                        dateFormat: dateFormat,
                        source: .remoteVersioning(remoteName: remote)
                    )
                    continuation.resume(returning: snapshots)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Copy a file with backup of existing destination
    /// - Parameters:
    ///   - remote: The remote name
    ///   - sourcePath: Source file path
    ///   - destinationPath: Destination file path
    ///   - backupDir: Directory for backup of existing file
    func copyWithBackup(remote: String, sourcePath: String, destinationPath: String, backupDir: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    let src = "\(remote):\(sourcePath)".precomposedStringWithCanonicalMapping
                    let dst = "\(remote):\(destinationPath)".precomposedStringWithCanonicalMapping
                    let backup = "\(remote):\(backupDir)".precomposedStringWithCanonicalMapping

                    try rclone_copyWithBackup(src, dst, backup)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Restore a file from backup to original location
    /// - Parameters:
    ///   - remote: The remote name
    ///   - backupPath: Path to the backup file
    ///   - originalPath: Original file path to restore to
    ///   - safetyBackupDir: Directory for safety backup of current file
    func restoreVersion(remote: String, backupPath: String, originalPath: String, safetyBackupDir: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    let backup = "\(remote):\(backupPath)".precomposedStringWithCanonicalMapping
                    let original = "\(remote):\(originalPath)".precomposedStringWithCanonicalMapping
                    let safety = "\(remote):\(safetyBackupDir)".precomposedStringWithCanonicalMapping

                    try rclone_restoreVersion(backup, original, safety)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    #endif // !os(tvOS) - versioning operations

    /// Download a file from remote to local filesystem (async version)
    /// - Parameters:
    ///   - remote: The remote name
    ///   - remotePath: Path to the file on the remote
    ///   - localPath: Local filesystem path to save to
    func downloadFile(remote: String, remotePath: String, localPath: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    let src = "\(remote):\(remotePath)".precomposedStringWithCanonicalMapping
                    let localURL = URL(fileURLWithPath: localPath)

                    // Create parent directory if needed
                    let parentDir = localURL.deletingLastPathComponent()
                    try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

                    // Use rclone copyto for single file download
                    try rclone_copyTo(src, localPath)

                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Upload a file from local filesystem to remote (async version)
    /// - Parameters:
    ///   - localPath: Local filesystem path to upload from
    ///   - remote: The remote name
    ///   - remotePath: Path on the remote to save to
    func uploadFile(localPath: String, remote: String, remotePath: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    let dst = "\(remote):\(remotePath)".precomposedStringWithCanonicalMapping

                    // Use rclone copyto for single file upload
                    try rclone_copyTo(localPath, dst)

                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Copy one file via the IN-PROCESS rclone RPC (RcloneRPC) with
    /// IgnoreChecksum set for this call only. Needed for S3 providers whose
    /// ETags aren't content md5s (iDrive E2, some B2): the plain copyTo/copyfile
    /// binding checksum-verifies and aborts with "corrupted on transfer" even
    /// though the bytes are fine. Uses RcloneRPC (not the HTTP RC endpoint,
    /// which requires the rcd server to be up).
    /// - Parameters mirror operations/copyfile: fs+remote for src and dst.
    func copyFileIgnoreChecksum(srcFs: String, srcRemote: String,
                                dstFs: String, dstRemote: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()
                    try requireFreeTransfer(srcFs, dstFs)
                    let params: [String: Any] = [
                        "srcFs": srcFs, "srcRemote": srcRemote,
                        "dstFs": dstFs, "dstRemote": dstRemote,
                        "_config": ["IgnoreChecksum": true],
                    ]
                    let input = String(data: try JSONSerialization.data(withJSONObject: params), encoding: .utf8) ?? "{}"
                    guard let result = RcloneRPC("operations/copyfile", input) else {
                        throw NSError(domain: "Rclone", code: -1, userInfo: [NSLocalizedDescriptionKey: "RcloneRPC returned nil"])
                    }
                    // status 200 = OK; anything else carries an error in output.
                    if result.status != 200 {
                        throw NSError(domain: "Rclone", code: Int(result.status),
                                      userInfo: [NSLocalizedDescriptionKey: "copyfile failed: \(result.output)"])
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Copy a file between two different remotes
    /// - Parameters:
    ///   - sourceRemote: Source remote name
    ///   - sourcePath: Path on source remote
    ///   - destRemote: Destination remote name
    ///   - destPath: Path on destination remote
    func copyBetweenRemotes(sourceRemote: String, sourcePath: String, destRemote: String, destPath: String) async throws {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    // NFC like every other remote:path built in this file (see the
                    // note above): restores hand in paths built from local, NFD
                    // names, and a byte-exact remote holds the NFC spelling.
                    let src = "\(sourceRemote):\(sourcePath)".precomposedStringWithCanonicalMapping
                    let dst = "\(destRemote):\(destPath)".precomposedStringWithCanonicalMapping

                    // Use rclone copyto for cross-remote copy
                    try rclone_copyTo(src, dst)

                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    #if !os(tvOS)
    /// Backup a file before modification if versioning is enabled
    /// - Parameters:
    ///   - remote: The remote name
    ///   - path: Path to the file being modified (relative to remote root)
    /// - Returns: true if backup was created, false if versioning not enabled or file doesn't exist
    func backupBeforeModify(remote: String, path: String) async throws -> Bool {
        print("[DirectRclone] backupBeforeModify called: remote=\(remote), path=\(path)")

        // Debug: Show all versioning configs
        let allConfigs = SharedData.remoteVersioningConfigs
        print("[DirectRclone] All versioning configs (\(allConfigs.count) total):")
        for cfg in allConfigs {
            print("[DirectRclone]   - \(cfg.remoteName): enabled=\(cfg.enabled)")
        }

        // Check if versioning is enabled for this remote
        guard SharedData.isVersioningEnabled(for: remote),
              let config = SharedData.versioningConfig(for: remote) else {
            print("[DirectRclone] Versioning not enabled for '\(remote)'")
            return false
        }
        print("[DirectRclone] Found versioning config for '\(remote)': enabled=\(config.enabled)")

        // Get the folder name (first path component)
        let pathComponents = path.split(separator: "/")
        guard pathComponents.count >= 2 else {
            // File is at root level or directly in root folder - can't version
            print("[DirectRclone] File at root level (pathComponents=\(pathComponents.count)), skipping backup")
            return false
        }

        let folderName = String(pathComponents[0])
        print("[DirectRclone] Folder name: \(folderName)")

        // Check if the file exists on remote before trying to backup
        let fileInfo = try? await getFileInfo(remote: remote, path: path)
        guard fileInfo != nil else {
            // File doesn't exist yet - no need to backup
            print("[DirectRclone] File doesn't exist yet, no backup needed")
            return false
        }

        // Generate backup path with timestamp
        let backupDir = config.fullBackupPath(for: folderName)
        print("[DirectRclone] Backup dir: \(backupDir)")

        // The file path within the backup dir should preserve the structure
        let relativePath: String
        if pathComponents.count > 1 {
            relativePath = pathComponents.dropFirst().joined(separator: "/")
        } else {
            relativePath = String(pathComponents[0])
        }

        let fullBackupPath = "\(backupDir)/\(relativePath)"
        print("[DirectRclone] Full backup path: \(fullBackupPath)")

        // Copy the existing file to backup location
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    // Use rclone copy to backup the file
                    let src = "\(remote):\(path)".precomposedStringWithCanonicalMapping
                    let dst = "\(remote):\((fullBackupPath as NSString).deletingLastPathComponent)".precomposedStringWithCanonicalMapping
                    print("[DirectRclone] Copying \(src) -> \(dst)")

                    // Copy the file to backup directory
                    try rclone_copyFile(src, dst)
                    print("[DirectRclone] ✅ Backup copy successful")
                    continuation.resume()
                } catch {
                    // Don't fail the overall operation if backup fails - just log it
                    print("⚠️ [DirectRclone] Failed to backup file before modify: \(error)")
                    continuation.resume()
                }
            }
        }

        return true
    }

    /// List all files in a backup snapshot
    /// - Parameters:
    ///   - remote: The remote name
    ///   - snapshotPath: Path to the snapshot directory
    /// - Returns: Array of typed `BackupContentItem` (was `[[String: Any]]`
    ///   — switching to a struct cuts ~5× off the per-item memory cost
    ///   on large snapshots, matching the conversion done in
    ///   VirtualFolderView for its own listing pipeline.)
    func listBackupContents(remote: String, snapshotPath: String) async throws -> [BackupContentItem] {
        return try await withCheckedThrowingContinuation { continuation in
            // Use serial queue to prevent concurrent Go library access issues
            self.goOperationsQueue.async {
                // A whole-tree read: minutes on a large destination, and the
                // most common reason another caller is kept waiting.
                // Clear the occupant BEFORE resuming the caller: the `defer`
                // below runs after `resume`, so a caller that checks the queue the
                // instant its await returns could still see this finished walk.
                self.beginGoOperation("\(remote):\(snapshotPath)")
                defer { self.endGoOperation() }
                do {
                    print("[DirectRclone] listBackupContents START: \(remote):\(snapshotPath)")
                    try self.ensureConfigLoaded()

                    let fullPath = "\(remote):\(snapshotPath)".precomposedStringWithCanonicalMapping
                    let jsonResult = try rclone_listBackupContents(fullPath)
                    print("[DirectRclone] listBackupContents got result: \(jsonResult.prefix(200))...")

                    let contents = try self.parseBackupContents(json: jsonResult)
                    print("[DirectRclone] listBackupContents parsed \(contents.count) items")
                    self.endGoOperation()
                    continuation.resume(returning: contents)
                } catch {
                    print("[DirectRclone] listBackupContents ERROR: \(error)")
                    self.endGoOperation()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The result of `listBackupContentsChecked`.
    struct CheckedBackupContents: Sendable {
        let items: [BackupContentItem]
        /// False when any part of the tree was skipped — an unlistable
        /// subdirectory, or `maxEntries` reached. Callers that treat the
        /// listing as a record of what existed MUST NOT read absence as proof
        /// of deletion when this is false.
        let complete: Bool
    }

    /// `listBackupContents` with an explicit completeness flag and an entry cap.
    ///
    /// The plain call returns a bare array, so a listing cut short by an
    /// unreadable subdirectory looks exactly like a small snapshot. Anything
    /// building a durable record of what a backup contained needs to tell those
    /// two apart, and needs the walk bounded so a huge destination cannot
    /// balloon into memory.
    ///
    /// - Parameter maxEntries: stop after this many entries; <= 0 means no cap.
    /// `timeoutSeconds` > 0 bounds the walk: whatever was listed by the deadline
    /// comes back with `complete == false` instead of an error. The Go walk
    /// cannot be cancelled from here once started, so the deadline is the only
    /// thing that keeps a slow destination from holding its caller open for as
    /// long as it likes.
    func listBackupContentsChecked(
        remote: String,
        snapshotPath: String,
        maxEntries: Int,
        timeoutSeconds: Int = 0
    ) async throws -> CheckedBackupContents {
        return try await withCheckedThrowingContinuation { continuation in
            // Use serial queue to prevent concurrent Go library access issues
            self.goBulkQueue.async {
                self.goBulkLimit.wait()
                defer { self.goBulkLimit.signal() }
                // Clear the occupant BEFORE resuming the caller: the `defer`
                // below runs after `resume`, so a caller that checks the queue the
                // instant its await returns could still see this finished walk.
                self.beginGoOperation("\(remote):\(snapshotPath)")
                defer { self.endGoOperation() }
                do {
                    try self.ensureConfigLoaded()

                    let fullPath = "\(remote):\(snapshotPath)".precomposedStringWithCanonicalMapping
                    let jsonResult = try rclone_listBackupContentsChecked(fullPath, maxEntries, timeoutSeconds)
                    let parsed = try self.parseCheckedBackupContents(json: jsonResult)
                    print("[DirectRclone] listBackupContentsChecked parsed \(parsed.items.count) items, complete=\(parsed.complete)")
                    self.endGoOperation()
                    continuation.resume(returning: parsed)
                } catch {
                    print("[DirectRclone] listBackupContentsChecked ERROR: \(error)")
                    self.endGoOperation()
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    #endif // !os(tvOS) - backupBeforeModify / listBackupContents

    /// Get file info for a single file
    /// - Parameters:
    ///   - remote: The remote name
    ///   - path: Path to the file
    /// - Returns: Dictionary with file info or nil if not found
    func getFileInfo(remote: String, path: String) async throws -> [String: Any]? {
        return try await withCheckedThrowingContinuation { continuation in
            self.goOperationsQueue.async {
                do {
                    try self.ensureConfigLoaded()

                    let fullPath = "\(remote):\(path)".precomposedStringWithCanonicalMapping
                    let jsonResult = try rclone_getFileInfo(fullPath)

                    let info = try self.parseFileInfo(json: jsonResult)
                    continuation.resume(returning: info)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Time Portal Parsing Helpers
    #if !os(tvOS)

    /// Convert Swift date format to Go date format
    private func swiftToGoDateFormat(_ swiftFormat: String) -> String {
        // Go uses reference time: Mon Jan 2 15:04:05 MST 2006
        var goFormat = swiftFormat
        goFormat = goFormat.replacingOccurrences(of: "yyyy", with: "2006")
        goFormat = goFormat.replacingOccurrences(of: "MM", with: "01")
        goFormat = goFormat.replacingOccurrences(of: "dd", with: "02")
        goFormat = goFormat.replacingOccurrences(of: "HH", with: "15")
        goFormat = goFormat.replacingOccurrences(of: "mm", with: "04")
        goFormat = goFormat.replacingOccurrences(of: "ss", with: "05")
        return goFormat
    }

    /// Parse backup snapshots JSON
    private func parseBackupSnapshots(json: String, source: BackupSource) throws -> [BackupSnapshot] {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON string"])
        }

        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Expected JSON array"])
        }

        let dateFormatter = ISO8601DateFormatter()
        // Support both Z and timezone offset formats
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return array.compactMap { dict -> BackupSnapshot? in
            guard let path = dict["path"] as? String,
                  let timestampStr = dict["timestamp"] as? String else {
                print("[DirectRclone] parseBackupSnapshots: missing path or timestamp in dict: \(dict)")
                return nil
            }

            // Try parsing with fractional seconds first, then without
            var timestamp = dateFormatter.date(from: timestampStr)
            if timestamp == nil {
                dateFormatter.formatOptions = [.withInternetDateTime]
                timestamp = dateFormatter.date(from: timestampStr)
            }

            guard let parsedTimestamp = timestamp else {
                print("[DirectRclone] parseBackupSnapshots: could not parse timestamp '\(timestampStr)'")
                return nil
            }

            let fileCount = dict["fileCount"] as? Int
            // Use NSNumber for safe conversion
            let totalSize: Int64?
            if let sizeNum = dict["totalSize"] as? NSNumber {
                totalSize = sizeNum.int64Value
            } else {
                totalSize = nil
            }

            return BackupSnapshot(
                path: path,
                timestamp: parsedTimestamp,
                source: source,
                fileCount: fileCount,
                totalSize: totalSize
            )
        }
    }

    /// Parse backup contents JSON into typed structs. The dict form was
    /// being held for the whole consumer scope (potentially many minutes
    /// for large restore-plan workflows) — converting at the parse
    /// boundary means callers never see the heavyweight dict.
    private func parseBackupContents(json: String) throws -> [BackupContentItem] {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON string"])
        }

        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Expected JSON array"])
        }

        return backupItems(from: array)
    }

    /// Parse the `{"complete":…,"items":[…]}` envelope from
    /// `ListBackupContentsChecked`.
    private func parseCheckedBackupContents(json: String) throws -> CheckedBackupContents {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON string"])
        }

        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let array = object["items"] as? [[String: Any]] else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Expected JSON object with items"])
        }

        // A missing flag reads as INCOMPLETE, not complete. The pessimistic
        // default is the safe one: it costs a re-listing, where the optimistic
        // default would let a truncated tree be recorded as the whole truth.
        let complete = (object["complete"] as? Bool) ?? false
        return CheckedBackupContents(items: backupItems(from: array), complete: complete)
    }

    private func backupItems(from array: [[String: Any]]) -> [BackupContentItem] {
        var out: [BackupContentItem] = []
        out.reserveCapacity(array.count)
        for dict in array {
            // path is required; everything else has reasonable defaults.
            guard let path = dict["path"] as? String else { continue }
            let name = (dict["name"] as? String) ?? (path as NSString).lastPathComponent
            let isDir = (dict["isDir"] as? Bool) ?? false
            let size: Int64 = {
                if let n = dict["size"] as? Int64 { return n }
                if let n = dict["size"] as? NSNumber { return n.int64Value }
                return 0
            }()
            let modTime = (dict["modTime"] as? String) ?? ""
            // Empty string means "this backend does not publish one", which is
            // not the same as a hash of "" — normalise it to nil so every
            // downstream `if let hash` reads correctly.
            let hash = (dict["hash"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let hashKind = (dict["hashKind"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            out.append(BackupContentItem(
                path: path,
                name: name,
                isDir: isDir,
                size: size,
                modTime: modTime,
                hash: hash,
                hashKind: hashKind
            ))
        }
        return out
    }
    #endif // !os(tvOS) - Time Portal parsing helpers

    /// Parse file info JSON
    private func parseFileInfo(json: String) throws -> [String: Any]? {
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid JSON string"])
        }

        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "DirectRcloneInterface", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Expected JSON object"])
        }

        // Return nil if file doesn't exist
        if let exists = dict["exists"] as? Bool, !exists {
            return nil
        }

        return dict
    }

    // MARK: - Remote Management

    /// Add a new remote configuration directly
    func addRemote(name: String, type: String, config: [String: String], completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                
                var currentConfig = try self.loadConfig()
                
                // Add new remote section to config
                currentConfig += "\n[\(name)]\n"
                currentConfig += "type = \(type)\n"
                
                for (key, value) in config {
                    currentConfig += "\(key) = \(value)\n"
                }
                
                try self.saveConfig(currentConfig)
                
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    /// Remove a remote configuration directly
    func removeRemote(name: String, completion: @escaping (Result<Void, Error>) -> Void) {
        self.goOperationsQueue.async {
            do {
                try self.initialize()
                
                let currentConfig = try self.loadConfig()
                let updatedConfig = try self.removeRemoteFromConfig(config: currentConfig, remoteName: name)
                try self.saveConfig(updatedConfig)
                
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
    
    private func removeRemoteFromConfig(config: String, remoteName: String) throws -> String {
        let lines = config.components(separatedBy: .newlines)
        var result: [String] = []
        var skipSection = false
        
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            
            if trimmed == "[\(remoteName)]" {
                skipSection = true
                continue
            } else if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                skipSection = false
            }
            
            if !skipSection {
                result.append(line)
            }
        }
        
        return result.joined(separator: "\n")
    }
}

// MARK: - Data Structures

struct DirectRemoteFile {
    let path: String
    let name: String
    let size: Int64
    let modTime: String
    let isDirectory: Bool
    let mimeType: String?
}

/// A single entry from `listBackupContents` — replaces the previous
/// `[String: Any]` payload. Compact (~40 bytes vs ~200 bytes for a
/// 5-key dict) so a million-item snapshot listing drops from
/// ~200 MB transient to ~40 MB.
public struct BackupContentItem: Sendable {
    public let path: String
    public let name: String
    public let isDir: Bool
    public let size: Int64
    public let modTime: String
    /// Checksum the BACKEND reported in its listing, when it reports one.
    ///
    /// Empty for backends that would have to read the file back to compute it —
    /// see the cost note in `listBackupContentsInternal`. This is what lets a
    /// restore drill prove the BYTES came back rather than just the length; it
    /// was absent end to end, which is why every real report read "size only".
    public let hash: String?
    public let hashKind: String?

    public init(path: String, name: String, isDir: Bool, size: Int64, modTime: String,
                hash: String? = nil, hashKind: String? = nil) {
        self.path = path
        self.name = name
        self.isDir = isDir
        self.size = size
        self.modTime = modTime
        self.hash = hash
        self.hashKind = hashKind
    }
}

// MARK: - Integration Extensions
// Only available in main app - not needed for FPE or FileProviderUI
#if !FILE_PROVIDER_EXTENSION
extension DirectRcloneInterface {

    /// Convert DirectRemoteFile to RemoteFile for compatibility
    func convertToRemoteFile(_ directFile: DirectRemoteFile) -> RemoteFile {
        return RemoteFile(
            path: directFile.path,
            name: directFile.name,
            size: directFile.size,
            mimeType: directFile.mimeType ?? "",
            modTime: directFile.modTime,
            isDir: directFile.isDirectory
        )
    }

    /// Integration method for existing RemoteFiles.load functionality
    func loadCompatible(remote: String, path: URL?, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        let pathString = path?.path ?? "/"

        listFiles(remote: remote, path: pathString) { result in
            switch result {
            case .success(let directFiles):
                let remoteFiles = directFiles.map { self.convertToRemoteFile($0) }
                completion(nil, remoteFiles)
            case .failure(let error):
                completion(error, [])
            }
        }
    }
}
#endif

/// Decides how many streaming reads may run at once, from what the link is actually doing. A fixed number
/// is wrong both ways: too many floods a slow uplink (a church NAS) until everything times out, too few
/// wastes a fast one. Vegas-style: remember the best seconds-per-MiB seen, compare the smoothed current
/// value to it, and add one slot at a time while reads are as quick as ever, shed slots when they slow
/// down (the connections are sharing a saturated link), and halve on a failure. Pure, so it is testable.
nonisolated struct StreamConcurrencyTuner {
    let minLimit: Double
    let maxLimit: Double
    private(set) var limit: Double
    private var smoothed: Double?      // seconds per MiB, exponentially smoothed
    private var best: Double?          // lowest seconds per MiB seen; drifts up slowly so it re-learns

    /// Reads smaller than this say more about latency than bandwidth; they do not steer the limit.
    static let minSampleBytes = 128 * 1024

    init(initial: Double, minLimit: Double, maxLimit: Double) {
        self.minLimit = minLimit
        self.maxLimit = maxLimit
        self.limit = min(max(initial, minLimit), maxLimit)
    }

    /// The whole number of concurrent reads currently allowed.
    var allowed: Int { max(Int(minLimit), Int(limit.rounded(.down))) }

    mutating func recordSuccess(bytes: Int, seconds: Double) {
        guard bytes >= Self.minSampleBytes, seconds > 0 else { return }
        let secondsPerMiB = seconds / (Double(bytes) / 1_048_576)
        smoothed = smoothed.map { 0.7 * $0 + 0.3 * secondsPerMiB } ?? secondsPerMiB
        best = min(best.map { $0 * 1.02 } ?? secondsPerMiB, secondsPerMiB)
        guard let smoothed, let best, best > 0 else { return }
        let ratio = smoothed / best
        if ratio <= 1.25 {
            limit = min(maxLimit, limit + 1 / max(limit, 1))   // headroom: grow by about one slot per `limit` good reads
        } else if ratio >= 2.0 {
            limit = max(minLimit, limit * 0.75)                // reads share a saturated link: back off
        }
    }

    /// A timeout or dead connection: halve, and forget what "fast" looked like (the network may have changed).
    mutating func recordFailure() {
        limit = max(minLimit, limit * 0.5)
        smoothed = nil
        best = nil
    }
}

/// A counting semaphore for async code whose capacity follows `StreamConcurrencyTuner`: waiters suspend
/// instead of blocking a thread, and waking is FIFO.
actor RangeReadLimiter {
    private var tuner: StreamConcurrencyTuner
    private var inUse = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    /// Fixed capacity (used by tests).
    init(limit: Int) {
        tuner = StreamConcurrencyTuner(initial: Double(limit), minLimit: Double(limit), maxLimit: Double(limit))
    }

    /// Self-tuning capacity for media streaming.
    init(adaptiveStart: Double = 2, min: Double = 1, max: Double = 6) {
        tuner = StreamConcurrencyTuner(initial: adaptiveStart, minLimit: min, maxLimit: max)
    }

    /// Suspends until a slot is free. Throws `CancellationError` (without taking a slot) when the
    /// calling task is cancelled while waiting.
    func acquire() async throws {
        try Task.checkCancellation()
        if inUse < tuner.allowed && waiters.isEmpty { inUse += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    func release() {
        inUse = max(0, inUse - 1)
        wakeWaiters()
    }

    /// A read finished: feed the tuner and let more waiters in if the limit grew.
    func reportSuccess(bytes: Int, seconds: Double) {
        tuner.recordSuccess(bytes: bytes, seconds: seconds)
        wakeWaiters()
    }

    func reportFailure() {
        tuner.recordFailure()
    }

    private func wakeWaiters() {
        while inUse < tuner.allowed, !waiters.isEmpty {
            inUse += 1
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    var activeCount: Int { inUse }
    var waitingCount: Int { waiters.count }
    var currentLimit: Int { tuner.allowed }
}

/// When and how long to wait before retrying a failed streaming read. Pure, so it is unit-testable.
nonisolated enum StreamRetryPolicy {
    static let maxAttempts = 5
    /// Delay before retry N (1-based): 1 s, 2 s, 4 s, 8 s.
    static let baseDelays: [TimeInterval] = [1, 2, 4, 8]

    /// nil = give up (out of attempts, cancelled, or a failure retrying cannot fix).
    static func delay(afterFailedAttempt attempt: Int, error: Error, jitter: Double = Double.random(in: 0.85...1.15)) -> TimeInterval? {
        if error is CancellationError || (error as NSError).code == NSURLErrorCancelled { return nil }
        guard attempt < maxAttempts, isRetryable(error) else { return nil }
        return baseDelays[min(attempt - 1, baseDelays.count - 1)] * jitter
    }

    /// Errors a retry cannot fix: the file or folder is not there, access was refused, or the remote
    /// is not configured. Everything else — timeouts, resets, a server that is slow or briefly down —
    /// can pass.
    static func isRetryable(_ error: Error) -> Bool {
        // Quoted text is a URL or file name, which can contain any word ("…/not found.mp3", "20260401"):
        // judge the message around it.
        let text = error.localizedDescription.lowercased()
            .replacingOccurrences(of: "\"[^\"]*\"", with: "", options: .regularExpression)
        for permanent in ["object not found", "directory not found", "permission denied", "unauthorized",
                          "forbidden", "didn't find section", "no rclone configuration",
                          "invalid offset", "is a directory"] where text.contains(permanent) {
            return false
        }
        return true
    }
}
