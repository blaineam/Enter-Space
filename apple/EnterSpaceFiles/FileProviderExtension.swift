//
//  FileProviderExtension.swift
//  Enter SpaceFiles
//
//  Created by Blaine Miller on 5/21/25.
//

@preconcurrency import FileProvider
import CoreSpotlight
import os.log
import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Typealias to avoid conflict with custom Logger struct in shared module
private typealias OSLogger = os.Logger

/// Passes the first result of a fetchContents to the system and drops the
/// rest: a download must never answer twice.
private final class OnceCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((URL?, NSFileProviderItem?, Error?) -> Void)?

    init(_ handler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) {
        self.handler = handler
    }

    func call(_ url: URL?, _ item: NSFileProviderItem?, _ error: Error?) {
        lock.lock()
        let pending = handler
        handler = nil
        lock.unlock()
        pending?(url, item, error)
    }
}

/// One attempt shared by everyone who asks for it: the first caller runs it,
/// later callers wait for that run and get its result.
private final class SharedAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?

    func run(_ operation: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let result { return result }
        let outcome = operation()
        result = outcome
        return outcome
    }
}

class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderCustomAction {
    let domain: NSFileProviderDomain

    /// Main FPE logger with public privacy for debugging
    private static let logger = OSLogger(subsystem: "com.blainemiller.ReSpace.FPE", category: "FileProvider")

    // Security-scoped URLs that we've started accessing
    // We keep these active for the lifetime of the FPE to allow access to local folder bookmarks
    private var activeSecurityScopedURLs: [URL] = []

    // Config loading state (atomic for thread safety)
    private var _isConfigLoaded = false
    private var isConfigLoaded: Bool {
        get { objc_sync_enter(self); defer { objc_sync_exit(self) }; return _isConfigLoaded }
        set { objc_sync_enter(self); defer { objc_sync_exit(self) }; _isConfigLoaded = newValue }
    }

    /// Track files we have locks on (for cleanup on evict)
    private var lockedFileIdentifiers: Set<String> = []
    private let lockedFilesLock = NSLock()

    // MARK: - Item Cache for fast item(for:) lookups
    // Prevents "Resource deadlock avoided" errors when terminal tools like `ls`
    // trigger many simultaneous item(for:) calls that would each make a network request.
    // Items are cached during enumeration and looked up in item(for:) without network calls.
    private static var _itemCache = FileProviderLogic.ItemCache()
    private static let itemCacheLock = NSLock()

    // MARK: - In-flight directory fetch deduplication
    // When Terminal's `ls` triggers many item(for:) calls for files in the same directory,
    // we coalesce them into a single RemoteFiles.load call to prevent deadlock.
    private static var _inflightFetches: [String: [(String, @Sendable (FileProviderItem?) -> Void)]] = [:]
    private static let inflightLock = NSLock()

    /// Thread-safe: register a waiter for a parent directory fetch. Returns true if this is the first waiter (caller should trigger the fetch).
    static func registerInflightWaiter(parentKey: String, fileName: String, callback: @escaping @Sendable (FileProviderItem?) -> Void) -> Bool {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        let isFirst = _inflightFetches[parentKey] == nil
        _inflightFetches[parentKey, default: []].append((fileName, callback))
        return isFirst
    }

    /// Thread-safe: take all waiters for a parent directory fetch.
    static func takeInflightWaiters(parentKey: String) -> [(String, @Sendable (FileProviderItem?) -> Void)] {
        inflightLock.lock()
        defer { inflightLock.unlock() }
        return _inflightFetches.removeValue(forKey: parentKey) ?? []
    }

    static func cacheItem(identifier: String, isDir: Bool, modTime: String, size: Int64) {
        itemCacheLock.withLock {
            _itemCache.put(identifier, .init(isDir: isDir, modTime: modTime, size: size), now: Date().timeIntervalSince1970)
        }
    }

    static func getCachedItem(identifier: String) -> (isDir: Bool, modTime: String, size: Int64)? {
        itemCacheLock.withLock {
            _itemCache.get(identifier, now: Date().timeIntervalSince1970).map { ($0.isDir, $0.modTime, $0.size) }
        }
    }

    /// Returns the most recent server modtime from cached items belonging to a remote.
    /// Falls back to a stable static date if no items are cached for this remote.
    static func getLatestCachedModTime(forRemote remote: String) -> String {
        itemCacheLock.withLock {
            _itemCache.latestModTime(remote: remote, now: Date().timeIntervalSince1970)
        }
    }

    // MARK: - Rename Tracking Cache (Minimal Memory Footprint)
    // Track renamed/moved items so we can redirect old identifiers to new ones
    // This prevents the "ghost cloud" sync state when macOS asks for an old identifier
    // Uses a fixed-size circular buffer to stay under FPE memory limits (<20MB)
    private static var _renamedItems = FileProviderLogic.RenameRedirects()
    private static let renamedItemsLock = NSLock()

    // The file's own modification date, per identifier, and the version it goes
    // with. modifyItem only gets the fields it was told changed (a rename's
    // template has no date and no size), and a download reports the service's
    // date, which is rounded (pCloud: whole seconds); handing that back makes the
    // system rewrite the date on a file an app has open. So the date the system
    // last gave us is remembered here and echoed for as long as the version is
    // unchanged. Kept in the app group: the system ends idle extension processes,
    // and a document can stay open across that.
    private static let localDatesURL = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
        .appendingPathComponent("fpe_local_dates.json")
    private static var _localDates: FileProviderLogic.LocalDates?
    private static let localDatesLock = NSLock()

    private static func loadedLocalDates() -> FileProviderLogic.LocalDates {
        if let dates = _localDates { return dates }
        let dates = localDatesURL
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(FileProviderLogic.LocalDates.self, from: $0) } ?? FileProviderLogic.LocalDates()
        _localDates = dates
        return dates
    }

    static func rememberLocalDate(_ date: Date?, for identifier: String, version: String) {
        localDatesLock.lock()
        defer { localDatesLock.unlock() }
        var dates = loadedLocalDates()
        guard dates.remember(date, for: identifier, version: version) else { return }
        _localDates = dates
        if let url = localDatesURL, let data = try? JSONEncoder().encode(dates) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// What is known on disk about an item the in-memory cache has forgotten
    /// (it forgets after five minutes, and the system ends idle extension
    /// processes): the version of the last upload this extension made of it,
    /// else its row in the last listing of its folder. nil when neither exists.
    static func lastKnownItem(identifier: String) -> (isDir: Bool, modTime: String, size: Int64)? {
        let listed: FolderChangeLogic.Entry? = FileProviderLogic.parentIdentifier(of: identifier).flatMap {
            FolderChangeTracker.shared.snapshot($0)?[(identifier as NSString).lastPathComponent]
        }
        let uploaded = localDatesLock.withLock { loadedLocalDates().entries[identifier]?.version }
        return FileProviderLogic.lastKnownItem(uploadedVersion: uploaded, listed: listed, isPackage: FileProviderItem.isPackageName(identifier))
    }

    /// The remembered date, only while the item is still at `version`.
    static func localDate(for identifier: String, version: String?) -> Date? {
        localDatesLock.withLock { loadedLocalDates().date(for: identifier, version: version) }
    }

    /// Services round modification times (pCloud: to the second), so two saves in
    /// one second get the same server modTime and so the same version. The system
    /// reads "new content, same version" as a change on the service and downloads
    /// the file again over the open document. When that would happen, upload a
    /// clone stamped one second after the version we already have.
    static func uploadSource(for contents: URL, after baseModTime: String?) -> (url: URL, isCopy: Bool) {
        let staged = (try? contents.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let stamp = FileProviderLogic.stampedUploadDate(staged: staged, base: baseModTime?.parseRcloneModTime()),
              let tmp = getWritableTempDirectory() else { return (contents, false) }
        let copy = tmp.appendingPathComponent("stamped-\(UUID().uuidString)-\(contents.lastPathComponent)")
        do {
            try FileManager.default.copyItem(at: contents, to: copy)
            if isDirectory(copy) {
                for relative in (try? FileManager.default.subpathsOfDirectory(atPath: copy.path)) ?? [] {
                    try? FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: copy.appendingPathComponent(relative).path)
                }
            }
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: copy.path)
            logger.info("⏱️ [upload] \(LogRedaction.name(contents.lastPathComponent), privacy: .public) saved within a second of version \(LogRedaction.text(baseModTime ?? ""), privacy: .public); uploading it stamped \(LogRedaction.text(stamp.timeIntervalSince1970), privacy: .public)")
            return (copy, true)
        } catch {
            try? FileManager.default.removeItem(at: copy)
            return (contents, false)
        }
    }

    /// For a create that may already exist: the item as the service has it, unless
    /// the local file is clearly a newer edit (then nil, and it gets uploaded).
    static func existingItemToKeep(remote: String, path: String, identifier: NSFileProviderItemIdentifier, localContents: URL) async -> FileProviderItem? {
        if isDirectory(localContents) {
            // A package: keep whatever the service has.
            guard let version = await packageVersion(remote: remote, path: path) else { return nil }
            return FileProviderItem(identifier: identifier, isDirectory: true, modificationDate: version, size: getCachedItem(identifier: identifier.rawValue)?.size ?? 0)
        }
        guard let state = fileState(remote: remote, path: path) else { return nil }
        let values = try? localContents.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        if FileProviderLogic.localFileIsNewerEdit(localDate: values?.contentModificationDate, localSize: values?.fileSize.map(Int64.init),
                                                  serverModTime: state.modTime, serverSize: state.size) {
            return nil
        }
        cacheItem(identifier: identifier.rawValue, isDir: false, modTime: state.modTime, size: state.size)
        return FileProviderItem(identifier: identifier, isDirectory: false, modificationDate: state.modTime, size: state.size)
    }

    /// The server's modTime and size for a path: the version the next listing reports.
    static func serverState(remote: String, path: String) async -> (modTime: String, size: Int64)? {
        // A .pages/.key/.numbers can be a folder or a single file.
        if isPackageName(path), let version = await packageVersion(remote: remote, path: path) {
            return (version, getCachedItem(identifier: "\(remote)/\(path)")?.size ?? 0)
        }
        return fileState(remote: remote, path: path)
    }

    private static func isPackageName(_ path: String) -> Bool { FileProviderItem.isPackageName(path) }

    private static func fileState(remote: String, path: String) -> (modTime: String, size: Int64)? {
        guard let info = try? DirectRcloneInterface.shared.getFileInfoSync(remote: remote, path: path),
              (info["exists"] as? Bool) == true,
              let modTime = info["modTime"] as? String else { return nil }
        return (modTime, (info["size"] as? NSNumber)?.int64Value ?? 0)
    }

    // Items to report through the working set. Identifiers are paths, so a renamed
    // or moved folder's contents all get new identifiers; the system drops the old
    // ones (deleting their local copies) and only learns the new ones from a
    // listing, which it doesn't ask for on a folder it thinks it already has. The
    // working set's changes are always processed, so the contents go there.
    private static var pendingWorkingSetItems: [FileProviderItem] = []
    private static let pendingWorkingSetLock = NSLock()

    static func takePendingWorkingSetItems() -> [FileProviderItem] {
        pendingWorkingSetLock.lock()
        defer { pendingWorkingSetLock.unlock() }
        let items = pendingWorkingSetItems
        pendingWorkingSetItems.removeAll()
        return items
    }

    static var hasPendingWorkingSetItems: Bool {
        pendingWorkingSetLock.lock()
        defer { pendingWorkingSetLock.unlock() }
        return !pendingWorkingSetItems.isEmpty
    }

    /// Lists a renamed/moved folder and hands its contents to the working set.
    static func announceMovedFolder(_ folder: NSFileProviderItemIdentifier, remote: String, path: String, domain: NSFileProviderDomain) async {
        guard let entries = try? await listTree(remote: remote, path: path, limit: 5_000) else { return }
        logger.info("📡 [moved folder] \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public) lists \(LogRedaction.text(entries.map { "\($0.relative)\($0.isDir ? "/" : "")" }.joined(separator: ", ")), privacy: .public)")
        let items = entries.map { entry -> FileProviderItem in
            let identifier = NSFileProviderItemIdentifier("\(folder.rawValue)/\(entry.relative)")
            cacheItem(identifier: identifier.rawValue, isDir: entry.isDir, modTime: entry.modTime, size: entry.size)
            return FileProviderItem(identifier: identifier, isDirectory: entry.isDir, modificationDate: entry.modTime, size: entry.size)
        }
        guard !items.isEmpty else { return }
        pendingWorkingSetLock.withLock { pendingWorkingSetItems.append(contentsOf: items) }
        bumpWorkingSetGeneration()
        logger.info("📡 [moved folder] \(LogRedaction.text(folder.rawValue), privacy: .public): announcing \(LogRedaction.text(items.count), privacy: .public) items through the working set")
        try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
    }

    static let workingSetGenerationKey = "fpeWorkingSetGeneration"

    /// A new working-set anchor: the system has changes to take.
    static func bumpWorkingSetGeneration() {
        SharedData.defaultsGroup?.set((SharedData.defaultsGroup?.integer(forKey: workingSetGenerationKey) ?? 0) + 1, forKey: workingSetGenerationKey)
    }

    private static let reimportMkdirQueue = DispatchQueue(label: "com.blainemiller.ReSpace.FPE.reimport-mkdir", qos: .utility)

    static func trackRename(from oldIdentifier: String, to newIdentifier: String) {
        renamedItemsLock.withLock {
            _renamedItems.track(from: oldIdentifier, to: newIdentifier, now: Date().timeIntervalSince1970)
        }
    }

    /// The identifier a recently renamed item (or anything below a renamed folder) now has.
    static func getNewIdentifier(for oldIdentifier: String) -> String? {
        renamedItemsLock.withLock {
            _renamedItems.newIdentifier(for: oldIdentifier, now: Date().timeIntervalSince1970)
        }
    }

    /// The folder a Refresh re-lists: the item itself when it's a folder,
    /// otherwise the folder holding it.
    private static func refreshFolder(for identifier: NSFileProviderItemIdentifier) -> NSFileProviderItemIdentifier {
        let raw = identifier.rawValue
        // Files answer a stat; folders don't.
        let itself = FileProviderLogic.refreshRelistsItself(
            identifier: raw,
            isTracked: raw.contains("/") && FolderChangeTracker.shared.isTracked(raw),
            cachedIsDirectory: getCachedItem(identifier: raw)?.isDir,
            statsAsFile: { raw.remote.map { fileState(remote: $0, path: raw.path) != nil } ?? false })
        return itself ? identifier : FileProviderItem(identifier: identifier, isDirectory: true).parentItemIdentifier
    }

    /// Once per process: check tracked folders for changes on the service while
    /// the extension runs. The app nudges the working set too, which relaunches
    /// an extension the system has stopped.
    private static let folderPollingStarted = NSLock()
    private static var isFolderPolling = false
    private func startFolderChangePolling() {
        let start = Self.folderPollingStarted.withLock { () -> Bool in
            defer { Self.isFolderPolling = true }
            return !Self.isFolderPolling
        }
        guard start else { return }
        let domain = self.domain
        Task.detached(priority: .utility) {
            _ = OfflineServing.NetworkPath.shared   // start watching the network path
            OfflineChangeRecorder.loadWaitingRemotes()
            await FolderChangeTracker.shared.seedListedFolders(domain: domain)
            await FolderChangeTracker.shared.adoptMaterializedFolders(domain: domain)
            // The system just started this process (Files opened, or the app
            // asked): check recently used folders now rather than waiting for
            // their idle schedule. Without a server to push changes, the first
            // moments of a running extension are the best chance to catch them.
            FolderChangeTracker.shared.requestRefreshAll()
            while !Task.isCancelled {
                if FolderChangeTracker.shared.hasDueFolders {
                    try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    // Custom refresh action method
    func performRefreshAction(completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        print("Performing refresh action")
        SharedData.shouldRefresh = true
        completionHandler(nil)
        return Progress()
    }

    private static let lockdownLogger = os.Logger(subsystem: "com.blainemiller.ReSpace.FPE", category: "Lockdown")

    /// The refusal for listing or downloading from a locked remote. On iOS,
    /// someone doing so is offered the way into the app to unlock it.
    static func lockedReadError(identifier: String, askedBySystem: Bool, askedByFileViewer: Bool) -> Error {
        #if os(iOS)
        let canPrompt = true
        #else
        let canPrompt = false
        #endif
        let code = FileProviderLogic.lockedReadErrorCode(askedBySystem: askedBySystem, canPrompt: canPrompt)
        // no names: only who asked and what they were told
        lockdownLogger.notice("locked read refused (system: \(askedBySystem, privacy: .public), file viewer: \(askedByFileViewer, privacy: .public)) with \(code.rawValue, privacy: .public)")
        guard code == .notAuthenticated else { return NSFileProviderError(code) }
        // where the app goes when it is opened from here, and why
        SharedData.pendingCrashedPath = identifier
        SharedData.pendingAuthReason = .lockdown
        return FPEDomainHealth.make(code, "lockdown")
    }

    // NSFileProviderCustomAction protocol method
    /// The refusal for a change that touches a locked remote, or nil.
    ///
    /// "Unreachable" and never success: a disabled remote's changes are
    /// acknowledged and dropped, which here would silently lose an edit made
    /// just before the unlock ran out. The system keeps a change refused this
    /// way and tries it again.
    private static func lockdownRefusal(_ identifiers: [String]) -> Error? {
        let locked = identifiers.contains { identifier in
            let remote = FileProviderLogic.remoteComponent(of: identifier)
            return !remote.isEmpty && ESLockdown.isLocked(remote)
        }
        return locked ? NSFileProviderError(.serverUnreachable) : nil
    }

    func performAction(identifier actionIdentifier: NSFileProviderExtensionActionIdentifier, onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier], completionHandler: @escaping ((any Error)?) -> Void) -> Progress {
        if let refusal = Self.lockdownRefusal(itemIdentifiers.map(\.rawValue)) {
            completionHandler(refusal)
            return Progress()
        }
        print("Performing action: \(actionIdentifier)")
        if actionIdentifier.rawValue == FileProviderLogic.refreshActionID {
            print("🔄 Refresh action triggered for \(itemIdentifiers.count) items")

            // Clear crashed paths for refreshed items
            for itemIdentifier in itemIdentifiers {
                let path = itemIdentifier.rawValue
                if SharedData.isPathCrashed(path) {
                    SharedData.clearCrashedPath(path)
                    print("✅ Cleared crashed path due to refresh: \(path)")
                }
            }

            // Re-list the folder (or a file's folder) and report what changed
            // through the working set. This used to evict the items and
            // reimportItems(below:) the parent, which the system never followed
            // with a listing of an already-listed folder — and a re-import hands
            // back every local item as a creation, so files deleted on the
            // service were uploaded again.
            Task {
                guard let manager = NSFileProviderManager(for: self.domain) else {
                    completionHandler(NSFileProviderError(.providerNotFound))
                    return
                }
                await self.waitForConfigReady()
                let tracker = FolderChangeTracker.shared
                for itemIdentifier in itemIdentifiers {
                    SharedData.markForRefresh(itemIdentifier.rawValue)
                    let folder = Self.refreshFolder(for: itemIdentifier)
                    if folder == itemIdentifier, folder.rawValue.contains("/"), !tracker.hasSnapshot(folder.rawValue) {
                        // Listed by an earlier build: there's nothing to compare
                        // against, so let the system drop its copy of the listing.
                        // The next time the folder is opened it is listed afresh.
                        // (Not a whole remote: that would drop every download in it.)
                        do {
                            try await manager.evictItem(identifier: folder)
                            print("✅ Evicted folder listed by an earlier build: \(folder.rawValue)")
                        } catch {
                            print("⚠️ Could not evict \(folder.rawValue): \(error)")
                        }
                    }
                    tracker.requestRefresh(folder: folder.rawValue)
                    print("🔄 Refresh requested for folder: \(folder.rawValue)")
                }
                try? await manager.signalEnumerator(for: .workingSet)
                completionHandler(nil)
            }
        } else if let url = itemIdentifiers.first.flatMap({ FileProviderLogic.actionURL(actionID: actionIdentifier.rawValue, identifier: $0.rawValue) }) {
            // Code editor, Request Files, media gallery, Time Portal, public
            // link: the app does the work (credentials, sheets), opened through
            // its URL scheme. On iOS the extension UI handles these instead.
            print("➡️ Handing \(actionIdentifier.rawValue) to the app: \(url)")
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #endif
            completionHandler(nil)
        } else {
            // Unknown action, or no item selected.
            print("⚠️ Nothing to do for action \(actionIdentifier.rawValue) on \(itemIdentifiers.count) item(s)")
            completionHandler(nil)
        }
        return Progress()
    }

    required init(domain: NSFileProviderDomain) {
        // Ignore SIGPIPE before anything can touch a socket or pipe. The
        // embedded Go rclone runtime (and the loopback RC/bridge sockets) can
        // write to a peer that has gone away; an unhandled SIGPIPE kills the
        // process outright with no crash report. With SIG_IGN the write fails
        // with EPIPE instead, which every caller already handles.
        signal(SIGPIPE, SIG_IGN)
        #if ES_FSKIT_TEST
        FPECoverageFlush.start(appGroup: ESAppGroup.id)   // no-op unless built instrumented
        #endif
        self.domain = domain
        OfflineChangeRecorder.domain = domain
        RemoteFiles.preservesNameBytes = true
        super.init()

        // Log immediately on init to confirm extension is loading
        OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("🚀 [FPE] FileProviderExtension init called for domain: \(LogRedaction.text(domain.displayName), privacy: .public)")

        // Write to shared defaults so main app can verify FPE is alive
        let initDefaults = UserDefaults(suiteName: ESAppGroup.id)
        initDefaults?.set("FPE init at \(ISO8601DateFormatter().string(from: Date())) domain=\(domain.displayName)", forKey: "fpe_diag_init")
        initDefaults?.synchronize()

        // Self-heal on every extension launch: whatever the previous process left
        // standing, this one starts clean (throttle off, it is once per launch).
        FPEDomainHealth.markHealthy(domain: domain, minInterval: 0, op: "extensionLaunch")

        // Clear all crash detection state on initialization to prevent folders from being incorrectly cached as unavailable
        SharedData.clearAllCrashDetectionState()

        // Note: We intentionally do NOT call checkForPreviousCrash() here.
        // The FPE is spawned/terminated by the system frequently (especially after refresh actions),
        // so the "didShutdownProperly" mechanism doesn't apply. Calling it here would incorrectly
        // record "crashes" every time the system restarts the FPE, leading to false error dialogs.

        // Initialize rclone ASYNC — synchronous init exceeds the FPE framework's
        // timeout and causes the process to be killed in a restart loop.
        // configReadyGroup lets uploads and downloads wait for the config to load.
        configReadyGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("🚀 [FPE] Initializing Rclone using native methods (no RC server)...")
            let success = Rclone.getInstance().loadConfigNative()
            self.isConfigLoaded = success

            if success {
                OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("✅ [FPE] Rclone initialized successfully using native methods")
                self.startSecurityScopedAccessForAllBookmarks()
            } else {
                OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE").fault("❌ [FPE] Failed to initialize Rclone with native methods")
            }

            // Config is ready (or definitively failed) — release every waiter.
            self.configReadyGroup.leave()

            // Non-critical work after config is loaded
            self.ensureEnabledRemotesSyncPopulated()
            cleanupTempDirectory()
            if success { self.startFolderChangePolling() }
        }
    }

    /// Left once the async config load in init finishes. A group, not a
    /// semaphore: a semaphore signalled once released exactly ONE waiter, so
    /// every other upload sat out its full timeout.
    private let configReadyGroup = DispatchGroup()

    /// Wait for rclone config to be loaded (blocks up to 10 seconds). Uploads.
    func waitForConfig() {
        _ = configReadyGroup.wait(timeout: .now() + 10)
    }

    /// Once per process: tell the system any earlier domain error is resolved.
    ///
    /// The system keeps the domain "Paused" until someone says otherwise, and
    /// only a successful ENUMERATION did. A download that succeeds is just as
    /// good a proof, and doing it once avoids the UI error flashes that made
    /// this unsafe to call after every download.
    /// Kept under its old name for the call in `fetchContents`; now a throttled
    /// signal on every success instead of once per process.
    func clearPausedStateOnce() {
        FPEDomainHealth.markHealthy(domain: domain)
    }

    /// Non-blocking wait for the config (up to `timeout`). Downloads.
    ///
    /// A folder download is what LAUNCHES the extension, so its first few dozen
    /// fetches arrived while the config was still loading, and every one failed
    /// with `didn't find section in config file ("S3")`.
    func waitForConfigReady(timeout: TimeInterval = 30) async {
        // notify fires at once when the load has already finished.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = NSLock()
            var resumed = false
            func resume() {
                once.lock(); defer { once.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            configReadyGroup.notify(queue: .global()) { resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { resume() }
        }
    }

    private func initializeRcloneWithRetry() async {
        // Legacy async path — not used, init handles it via GCD
    }

    private func ensureEnabledRemotesPopulated() async {
        ensureEnabledRemotesSyncPopulated()
    }

    /// False for another device's device-scoped remote — it cannot resolve here.
    static func isUsableOnThisDevice(_ remoteName: String) -> Bool {
        guard DeviceIdentifier.isDeviceSpecificRemote(remoteName) else { return true }
        return DeviceIdentifier.shared.belongsToThisDevice(remoteName)
    }

    private func ensureEnabledRemotesSyncPopulated() {
        var currentEnabled = SharedData.enabledRemotes

        // Self-heal a list seeded before the filter above existed (a fresh
        // install enabled all 51 remotes here, most of them other devices').
        let usableEnabled = currentEnabled.filter { Self.isUsableOnThisDevice($0) }
        if usableEnabled.count != currentEnabled.count {
            SharedData.enabledRemotes = usableEnabled
            currentEnabled = usableEnabled
        }

        // Only auto-seed enabled remotes on the FIRST EVER run, before the user
        // (or main app) has ever set the list. After initialization, an empty
        // list is an INTENTIONAL "everything disabled" state — re-seeding it with
        // all remotes here is what made toggling a remote off appear to do
        // nothing (every FPE spawn clobbered the user's choice back to all-on,
        // and restarting the extension couldn't fix it).
        if currentEnabled.isEmpty && !SharedData.enabledRemotesInitialized {
            print("📋 [FPE] First run — seeding enabled remotes from config...")

            do {
                let rcloneInterface = DirectRcloneInterface.shared
                let allRemotes = try rcloneInterface.getRemotes()

                // Other devices' local folders (`__device_<their id>__…`) can never
                // resolve here: enabling them puts dead entries in the root whose
                // every listing fails ("The file doesn't exist"), which used to
                // report as "signed out" and pause the whole domain.
                let usable = allRemotes.filter { Self.isUsableOnThisDevice($0) }
                if !usable.isEmpty {
                    SharedData.enabledRemotes = usable   // setter marks initialized
                    print("✅ [FPE] Seeded \(usable.count) of \(allRemotes.count) remotes")
                } else {
                    print("⚠️ [FPE] No remotes found in config (leaving uninitialized)")
                }
            } catch {
                print("❌ [FPE] Failed to get remotes from config: \(error)")
            }
        } else {
            print("📋 [FPE] Using \(currentEnabled.count) configured enabled remotes (initialized=\(SharedData.enabledRemotesInitialized))")
        }

        // Signal root container to force re-enumeration
        // IMPORTANT: Only use signalEnumerator here, NOT reimportItems.
        // reimportItems drops the entire database and kills the FPE process,
        // which causes fileproviderd to restart it, calling this again = infinite loop.
        if let manager = NSFileProviderManager(for: self.domain) {
            let semaphore = DispatchSemaphore(value: 0)
            Task {
                do {
                    try await manager.signalEnumerator(for: .rootContainer)
                } catch {
                    print("⚠️ [FPE] Failed to signal root container: \(error)")
                }
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 5)
        }
    }

    /// Start security-scoped access for all stored local folder bookmarks.
    /// This allows rclone to access local folders that remotes may wrap (alias, crypt remotes).
    /// Without this, the FPE sandbox blocks access to local folders even if they're in rclone.conf.
    private func startSecurityScopedAccessForAllBookmarks() {
        print("🔐 [FPE] Starting security-scoped access for all bookmarks...")

        // Bookmark data structure matching the main app's LocalFolderBookmarks
        struct LocalBookmarkData: Codable {
            var id: UUID = UUID()
            var name: String
            var bookmarkData: Data
            var isStale: Bool = false
        }

        // Security-scoped bookmark options
        let securityScopeResolutionOption = URL.BookmarkResolutionOptions(rawValue: 1 << 10)

        // Force synchronize to get latest data from main app
        UserDefaults.appGroup.synchronize()

        guard let data = UserDefaults.appGroup.data(forKey: "LocalFolderBookmarks"),
              let bookmarks = try? JSONDecoder().decode([LocalBookmarkData].self, from: data) else {
            print("ℹ️ [FPE] No local folder bookmarks found")
            return
        }

        print("📚 [FPE] Found \(bookmarks.count) local folder bookmark(s)")

        for bookmark in bookmarks {
            do {
                var isStale = false

                // Try to resolve the bookmark - first with security scope, then without
                // Some bookmarks (external volumes) were created without security scope
                var url: URL?
                var resolveError: Error?

                #if os(macOS)
                // First try with security scope
                do {
                    url = try URL(
                        resolvingBookmarkData: bookmark.bookmarkData,
                        options: [.withSecurityScope],
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                } catch {
                    // Try without security scope (for external volumes)
                    do {
                        url = try URL(
                            resolvingBookmarkData: bookmark.bookmarkData,
                            options: [],
                            relativeTo: nil,
                            bookmarkDataIsStale: &isStale
                        )
                    } catch let fallbackError {
                        resolveError = fallbackError
                    }
                }
                #else
                // Always use security scope on iOS for document picker bookmarks
                let resolutionOptions: URL.BookmarkResolutionOptions = [securityScopeResolutionOption]
                do {
                    url = try URL(
                        resolvingBookmarkData: bookmark.bookmarkData,
                        options: resolutionOptions,
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                } catch {
                    resolveError = error
                }
                #endif

                guard let bookmarkURL = url else {
                    throw resolveError ?? NSError(domain: "BookmarkResolution", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Failed to resolve bookmark")])
                }

                if isStale {
                    print("⚠️ [FPE] Bookmark for '\(bookmark.name)' is stale")
                }

                // Start accessing the security-scoped resource
                let accessStarted = bookmarkURL.startAccessingSecurityScopedResource()

                if accessStarted {
                    activeSecurityScopedURLs.append(bookmarkURL)
                    print("✅ [FPE] Started security-scoped access for '\(bookmark.name)' at \(bookmarkURL.path)")
                } else {
                    // Even without security scope, we might still be able to access if it's a regular bookmark
                    print("ℹ️ [FPE] Security-scoped access not started for '\(bookmark.name)' (may be non-scoped bookmark)")

                    // Still test if we can access the directory - if we can, track it
                    if (try? FileManager.default.contentsOfDirectory(atPath: bookmarkURL.path)) != nil {
                        activeSecurityScopedURLs.append(bookmarkURL)
                    }
                }
            } catch {
                print("❌ [FPE] Failed to resolve bookmark for '\(bookmark.name)': \(error)")
            }
        }

        print("🔐 [FPE] Security-scoped access started for \(activeSecurityScopedURLs.count) bookmark(s)")
    }

    func invalidate() {
        // Stop accessing all security-scoped resources
        for url in activeSecurityScopedURLs {
            url.stopAccessingSecurityScopedResource()
            print("🔐 [FPE] Stopped security-scoped access for \(url.path)")
        }
        activeSecurityScopedURLs.removeAll()

        // Release all file locks we hold
        releaseAllLocks()

        // FPE uses native methods (no RC server), so nothing else to stop
        print("📋 FPE invalidated (no RC server to stop)")
    }
    
    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        var progress = Progress()
        getItem(for: identifier, progress: &progress, completionHandler: completionHandler)
        return progress
    }
    
    func getItem(for identifier: NSFileProviderItemIdentifier, progress: inout Progress, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) {
        if identifier == .rootContainer || identifier == .workingSet || identifier == .trashContainer || (identifier.rawValue.remote != nil && identifier.rawValue.path == "/") {
            completionHandler(FileProviderItem(identifier: identifier, isDirectory: true), nil)
            return
        }

        // A recently renamed identifier no longer names anything. Answering with the
        // renamed item is wrong: the system requires the identifier it asked for and
        // fails the lookup with itemMismatch (expected old, received new).
        if let newIdentifierString = FileProviderExtension.getNewIdentifier(for: identifier.rawValue) {
            print("📝 [RenameCache] \(identifier.rawValue) was renamed to \(newIdentifierString); reporting no such item")
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return
        }

        // Lock markers are never listed (see FileProviderItem.isInternalFile);
        // ones the system learned about from earlier builds are dropped here.
        if FileProviderItem.isInternalFile((identifier.rawValue as NSString).lastPathComponent) {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return
        }

        // Handle items from disabled, hidden, or unsupported (Filen) remotes
        let potentialRemote = FileProviderLogic.remoteComponent(of: identifier.rawValue)
        if !potentialRemote.isEmpty {
            let blocked = FileProviderLogic.blockedRemote(isEnabled: SharedData.enabledRemotes.contains(potentialRemote),
                                                          isHidden: SharedData.hiddenRemoteNames.contains(potentialRemote),
                                                          isUnsupported: DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(potentialRemote),
                                                          isLocked: ESLockdown.isLocked(potentialRemote))
            if let blocked {
                print("📄 Item '\(identifier.rawValue)' belongs to \(blocked.rawValue) remote '\(potentialRemote)' - evicting")
                if blocked == .unsupported {
                    print("⚠️ [FPE] Filen remotes are not supported in File Provider Extension. Access this remote from the Enter Space app instead.")
                }
                Task {
                    if let manager = NSFileProviderManager(for: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"), displayName: "Enter Space")) {
                        try? await manager.evictItem(identifier: identifier)
                    }
                }
                completionHandler(nil, NSFileProviderError(.noSuchItem))
                return
            }
        }

        // Check item cache first (populated during enumeration)
        // This prevents "Resource deadlock avoided" when terminal tools trigger many item(for:) calls
        if let cached = FileProviderExtension.getCachedItem(identifier: identifier.rawValue) {
            let item = FileProviderItem(
                identifier: identifier,
                isDirectory: cached.isDir,
                modificationDate: cached.modTime,
                size: cached.size
            )
            completionHandler(item, nil)
            return
        }

        // Fetch from parent directory
        guard let remote = identifier.rawValue.remote else {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return
        }

        let fullPath = identifier.rawValue.path

        // An item with a change waiting to upload: the version the system held
        // when the change was made is in the journal. The listing cache forgets
        // after five minutes, and the synthetic item below carries "now" as its
        // version; the system would take that as its base, and the replay would
        // then read the service's unchanged copy as someone else's edit.
        if let waiting = OfflineChangeRecorder.waitingBase(for: identifier.rawValue) {
            let item = FileProviderItem(identifier: identifier, isDirectory: waiting.isFolder,
                                        modificationDate: waiting.modTime, size: waiting.size ?? -1)
            completionHandler(item, nil)
            return
        }

        // What the extension last told the system about this item, kept on
        // disk: the version of its last upload, or its row in the last listing
        // of its folder. Either is the truth more often than "now".
        if let known = FileProviderExtension.lastKnownItem(identifier: identifier.rawValue) {
            FileProviderExtension.cacheItem(identifier: identifier.rawValue, isDir: known.isDir, modTime: known.modTime, size: max(known.size, 0))
            completionHandler(FileProviderItem(identifier: identifier, isDirectory: known.isDir, modificationDate: known.modTime, size: known.size), nil)
            return
        }

        // A file kept offline: its mirror knows its real size and version, with
        // or without a connection. Better than the synthetic item below, whose
        // version is "now".
        if let mirrored = OfflineServing.item(for: identifier, remote: remote, path: fullPath) {
            FileProviderExtension.cacheItem(identifier: identifier.rawValue, isDir: false,
                                            modTime: mirrored.rawModificationDate, size: mirrored.documentSize?.int64Value ?? 0)
            completionHandler(mirrored, nil)
            return
        }

        // Use string manipulation to avoid URL(fileURLWithPath:) resolving remote paths
        let (parentPath, fileName) = FileProviderLogic.parentAndLeaf(of: fullPath)

        // Return a synthetic item immediately to prevent Terminal deadlock (EDEADLK).
        // macOS expects item(for:) to respond near-instantly. Waiting for a network fetch
        // causes the VFS layer to time out. The synthetic item provides basic metadata;
        // the real metadata arrives when enumeration completes and signals a change.
        let syntheticIsDirectory = FileProviderLogic.syntheticIsDirectory(leaf: fileName)
        let syntheticItem = FileProviderItem(
            identifier: identifier,
            isDirectory: syntheticIsDirectory,
            modificationDate: Date().ISO8601Format(),
            size: 0
        )
        print("📄 Item not cached, returning synthetic for: \(remote):\(fullPath) (isDir: \(syntheticIsDirectory))")
        OfflineChangeRecorder.trace("item(for:) synthetic for \(identifier.rawValue)")
        completionHandler(syntheticItem, nil)

        // Trigger a background fetch of the parent directory to populate the cache.
        // Once enumeration completes, macOS will refresh the items with real metadata.
        let parentKey = "\(remote):\(parentPath)"
        let shouldFetch = FileProviderExtension.registerInflightWaiter(
            parentKey: parentKey,
            fileName: fileName,
            callback: { _ in } // Already responded with synthetic item
        )

        guard shouldFetch else { return }

        let domainForSignal = self.domain
        Task.detached(priority: .utility) {
            RemoteFiles.load(remote: remote, path: URL(string: parentPath.isEmpty ? "/" : parentPath)) { error, loadedFiles in
                if error == nil {
                    // A package's version is not its folder's modTime (see packageVersion).
                    for file in loadedFiles where !(file.isDir && FileProviderItem.isPackageName(file.name)) {
                        let fileIdentifier = parentPath.isEmpty ? "\(remote)/\(file.name)" : "\(remote)/\(parentPath)/\(file.name)"
                        FileProviderExtension.cacheItem(
                            identifier: fileIdentifier,
                            isDir: file.isDir,
                            modTime: file.modTime,
                            size: file.size
                        )
                    }
                    print("📄 Background cache populated for \(parentKey): \(loadedFiles.count) items")

                    // Signal macOS to re-enumerate so Terminal picks up the real metadata
                    if let manager = NSFileProviderManager(for: domainForSignal) {
                        manager.signalEnumerator(for: NSFileProviderItemIdentifier(rawValue: parentPath.isEmpty ? remote : "\(remote)/\(parentPath)")) { _ in }
                    }
                }
                // Clear inflight waiters
                _ = FileProviderExtension.takeInflightWaiters(parentKey: parentKey)
            }
        }
    }
    
    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?, request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        // A download that succeeded proves the domain is healthy: clear any
        // lingering system-side "Paused" once per process.
        let reportedHandler = completionHandler
        let completionHandler: (URL?, NSFileProviderItem?, Error?) -> Void = { [weak self] url, item, error in
            if error == nil { self?.clearPausedStateOnce() }
            reportedHandler(url, item, error)
        }
        // Handle items from disabled, hidden, or unsupported (Filen) remotes
        let potentialRemote = FileProviderLogic.remoteComponent(of: itemIdentifier.rawValue)
        if !potentialRemote.isEmpty {
            let blocked = FileProviderLogic.blockedRemote(isEnabled: SharedData.enabledRemotes.contains(potentialRemote),
                                                          isHidden: SharedData.hiddenRemoteNames.contains(potentialRemote),
                                                          isUnsupported: DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(potentialRemote),
                                                          isLocked: ESLockdown.isLocked(potentialRemote))
            if let blocked {
                print("📁 Item '\(itemIdentifier.rawValue)' belongs to \(blocked.rawValue) remote '\(potentialRemote)' - evicting")
                if blocked == .unsupported {
                    print("⚠️ [FPE] Filen remotes are not supported in File Provider Extension. Access this remote from the Enter Space app instead.")
                }
                Task {
                    if let manager = NSFileProviderManager(for: self.domain) {
                        try? await manager.evictItem(identifier: itemIdentifier)
                    }
                }
                // a locked file is still there: say how to get at it
                completionHandler(nil, nil, blocked == .locked
                    ? Self.lockedReadError(identifier: itemIdentifier.rawValue, askedBySystem: request.isSystemRequest,
                                           askedByFileViewer: request.isFileViewerRequest)
                    : NSFileProviderError(.noSuchItem))
                return Progress()
            }
        }

        // Skip lock files - they shouldn't be fetched
        let filename = (itemIdentifier.rawValue as NSString).lastPathComponent
        if FileProviderLogic.isInternalFile(filename) {
            Self.logger.info("🔒 [fetchContents] Skipping lock file: \(LogRedaction.name(filename), privacy: .public)")
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }

        // A path INSIDE a package (.pages, .key, …) can't be fetched on its own:
        // the package is transferred as one unit.
        if FileProviderLogic.isInsidePackage(itemIdentifier.rawValue) {
            Self.logger.warning("📦 [fetchContents] Path is INSIDE a bundle: \(LogRedaction.text(itemIdentifier.rawValue), privacy: .public)")
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }

        guard let remote = itemIdentifier.rawValue.remote else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        let path = itemIdentifier.rawValue.path

        // Create unique temp file with proper extension
        let pathURL = URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)!
        let fileName = pathURL.lastPathComponent
        let tempFileName = "\(UUID().uuidString)_\(fileName)"
        
        guard let tempURL: URL = getWritableTempDirectory()?.appendingPathComponent(tempFileName) else {
            print("Could not setup writable temp directory")
            completionHandler(nil, nil, FPEDomainHealth.make(.cannotSynchronize))
            return Progress()
        }
        
        print("📁 Fetching content for: \(fileName) (size estimation)")
        
        let progress = Progress(totalUnitCount: 100)
        progress.kind = .file
        progress.fileOperationKind = .downloading
        
        // No timeout of our own. The old one was the task group's body: a
        // 10-minute sleep nothing cancelled. A failed download sat unreported
        // until it ran out, a download still running at 10 minutes (a large
        // video) was failed, and one that had SUCCEEDED got a second
        // completion — serverUnreachable — ten minutes later. rclone's own
        // idle timeout already ends a read that stops moving.
        let completeOnce = OnceCompletion(completionHandler)
        Task.detached(priority: .userInitiated) {
            // Hand the system a file decrypted from its Keep Offline mirror.
            // False when the mirrors hold no copy of it.
            // Its own temp file: the remote download may still be writing the other.
            let mirrorURL = tempURL.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString)_m_\(fileName)")
            let mirrorAttempt = SharedAttempt()
            // Runs once however many times it is asked (the grace timer and a
            // failed download can both ask); every caller gets that one result.
            // A second run would rewrite a file the system is copying.
            @Sendable func serveFromMirror() -> Bool {
                mirrorAttempt.run {
                    guard let item = try? OfflineServing.fetch(identifier: itemIdentifier, remote: remote, path: path,
                                                               destination: mirrorURL, progress: progress) else { return false }
                    completeOnce.call(mirrorURL, item, nil)
                    // Same lifetime as a downloaded temp file: the system copies it out.
                    OfflineServing.queue.asyncAfter(deadline: .now() + 30) {
                        try? FileManager.default.removeItem(at: mirrorURL)
                    }
                    return true
                }
            }
            // A file kept offline: the remote gets a few seconds to start
            // sending, then the mirror's copy is served. An unreachable remote
            // otherwise holds the open for minutes before it fails.
            if OfflineMirrorReader.shared.file(remote: remote, path: path) != nil {
                // This remote did not answer moments ago: serve the mirror's copy now.
                if OfflineServing.isSuspect(remote), serveFromMirror() { return }
                OfflineServing.afterGrace {
                    guard progress.completedUnitCount == 0 else { return }
                    OfflineServing.noteSlow(remote)
                    _ = serveFromMirror()
                }
            }
            if OfflineServing.isUnreachable(remote) {
                // Not kept offline, and the remote just failed as unreachable:
                // the same retryable error, without holding a download slot.
                completeOnce.call(nil, nil, FileProviderLogic.transientItemError(underlying: nil))
                return
            }
            #if os(iOS)
            // The extension is killed at a 21 MB hard ceiling
            // (JetsamEvent: EnterSpaceFiles, per-process-limit, 21.0 MB
            // — eight times in one folder download). iOS asks for a
            // folder's files ~200 at a time and ignores
            // NSExtensionFileProviderDownloadPipelineDepth, so each
            // native read's buffers and TLS connection stack up until
            // the process dies. Hold the line here instead.
            await FileProviderExtension.downloadLimiter.acquire()
            defer { Task { await FileProviderExtension.downloadLimiter.release() } }
            #endif
            do {
                try await self.performOptimizedDownload(
                    remote: remote,
                    path: pathURL,
                    destination: tempURL,
                    itemIdentifier: itemIdentifier,
                    progress: progress,
                    completionHandler: completeOnce.call
                )
                OfflineChangeRecorder.remoteAnswered(remote)
            } catch {
                // Unreachable remote: a file kept offline is served from its mirror.
                let unreachable = FileProviderLogic.isRemoteUnreachable(error)
                if unreachable { OfflineServing.noteUnreachable(remote) }
                if unreachable, serveFromMirror() { return }
                let nsError = error as NSError
                Self.logger.error("❌ [fetchContents] \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public) failed: \(LogRedaction.text(nsError.domain), privacy: .public) \(LogRedaction.text(nsError.code), privacy: .public) \(LogRedaction.text(String(describing: error)), privacy: .public)")
                // The system only understands File Provider errors; anything
                // else is reported as unreachable, carrying the real cause.
                let reported: Error = FPEDomainHealth.report(error)
                await MainActor.run {
                    completeOnce.call(nil, nil, reported)
                }
            }
        }
        
        return progress
    }
    
    private func performOptimizedDownload(
        remote: String,
        path: URL,
        destination: URL,
        itemIdentifier: NSFileProviderItemIdentifier,
        progress: Progress,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) async throws {
        
        do {
            // The extension may have been launched by this very download.
            await self.waitForConfigReady()

            // Get file info first to optimize download strategy
            let item = await withCheckedContinuation { continuation in
                var tempProgress = Progress()
                self.getItem(for: itemIdentifier, progress: &tempProgress) { item, error in
                    continuation.resume(returning: (item, error))
                }
            }
            
            guard let fileItem = item.0, item.1 == nil else {
                print("Failed to load item: \(String(describing: item.1))")
                throw FPEDomainHealth.make(.serverUnreachable)
            }

            let packagePath = itemIdentifier.rawValue.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // A package stored as a folder (a .pages can also be a single file):
            // fetch the folder as a tree.
            if FileProviderItem.isPackageName(itemIdentifier.rawValue),
               FileProviderExtension.getCachedItem(identifier: itemIdentifier.rawValue)?.isDir != false,
               let packageModTime = await Self.packageVersion(remote: remote, path: packagePath) {
                let size = try await Self.downloadPackage(remote: remote, path: packagePath, to: destination, progress: progress)
                let modTime = await Self.packageVersion(remote: remote, path: packagePath) ?? packageModTime
                let resultItem = FileProviderItem(identifier: itemIdentifier, isDirectory: true, modificationDate: modTime, size: size)
                completionHandler(destination, resultItem, nil)
                let folderToClean = destination
                Task.detached {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    try? FileManager.default.removeItem(at: folderToClean)
                }
                return
            }

            // Try to acquire lock before downloading (if locking is enabled)
            // NOTE: On iOS, we always validate with remote due to FPE lifecycle complexity
            if FileLockManager.isEnabled {
                Self.logger.info("🔒 [Lock] Checking lock for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")

                // Check if we already own this lock locally (in-memory tracking)
                let alreadyOwnLock = self.lockedFilesLock.withLock {
                    self.lockedFileIdentifiers.contains(itemIdentifier.rawValue)
                }

                if alreadyOwnLock {
                    Self.logger.info("🔒 [Lock] Already own lock locally for \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
                    // On iOS, still validate with remote but don't block on it
                    // This ensures our lock is still valid without blocking downloads
                    #if os(iOS)
                    Self.logger.info("🔒 [Lock] iOS: Refreshing lock in background")
                    Task {
                        _ = await FileLockManager.shared.renewLock(remote: remote, path: path.path)
                    }
                    #endif
                } else {
                    Self.logger.info("🔒 [Lock] Calling acquireLock for \(LogRedaction.name(path.path), privacy: .public)")
                    // Try to acquire lock - but on iOS, don't block downloads on lock failures
                    let lockResult = await FileLockManager.shared.acquireLock(remote: remote, path: path.path)
                    switch lockResult {
                    case .success:
                        self.lockedFilesLock.withLock {
                            _ = self.lockedFileIdentifiers.insert(itemIdentifier.rawValue)
                        }
                        Self.logger.info("🔒 [Lock] SUCCESS - Acquired lock for \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
                    case .failure(.lockedByOther(let lock)):
                        // Cache the lock so it can be cleared with "clear locks" button
                        FileLockManager.shared.cacheRemoteLock(remote: remote, path: path.path, lock: lock)

                        #if os(iOS)
                        // On iOS, warn but don't block - the FPE lifecycle makes strict locking problematic
                        Self.logger.warning("⚠️ [Lock] iOS: File locked by \(LogRedaction.name(lock.deviceName), privacy: .public) - proceeding anyway (read-only)")
                        // Send local notification so user knows about the conflict
                        self.sendLockConflictNotification(fileName: path.lastPathComponent, lockedBy: lock.deviceName)
                        #else
                        // On macOS, block if locked by another device with POSIX EBUSY (resource busy)
                        Self.logger.error("🚫 [Lock] BLOCKED - File locked by \(LogRedaction.name(lock.deviceName), privacy: .public) (ID: \(LogRedaction.text(lock.lockedBy), privacy: .public))")
                        throw NSError(
                            domain: NSPOSIXErrorDomain,
                            code: Int(EBUSY),  // 16 - Device or resource busy
                            userInfo: [
                                NSLocalizedDescriptionKey: String(localized: "File is being edited by \(lock.deviceName)"),
                                NSLocalizedRecoverySuggestionErrorKey: String(localized: "Wait for \(lock.deviceName) to finish editing, or force unlock from the Enter Space app.")
                            ]
                        )
                        #endif
                    case .failure(.networkError(let error)):
                        // Network error - proceed anyway, locking is best-effort
                        Self.logger.warning("⚠️ [Lock] Network error: \(LogRedaction.text(error.localizedDescription), privacy: .public) - proceeding")
                    case .failure:
                        Self.logger.warning("⚠️ [Lock] Unknown error - proceeding")
                    }
                }
            }

            // Optimize download based on file type and size
            Self.logger.info("📊 [FPE] About to determine download strategy for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
            let downloadStrategy = determineDownloadStrategy(for: path, size: fileItem.documentSize??.int64Value ?? 0)
            Self.logger.info("📊 [FPE] Using download strategy: \(LogRedaction.text(String(describing: downloadStrategy)), privacy: .public) for \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
            
            Self.logger.info("📥 [FPE] Starting download for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
            try await performDownloadWithStrategy(
                strategy: downloadStrategy,
                remote: remote,
                path: path,
                destination: destination,
                progress: progress
            )
            Self.logger.info("📥 [FPE] Download completed for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")

            // Use the EXACT modTime string from the item cache (populated during enumeration).
            // This is critical: itemVersion uses the raw string bytes, so even trivial format
            // differences (e.g., "T06:12:51Z" vs "T06:12:51.000Z") cause iOS to see a version
            // change, flash an error, and re-download.
            let cachedModTime: String?
            if let cached = FileProviderExtension.getCachedItem(identifier: itemIdentifier.rawValue) {
                cachedModTime = cached.modTime
                Self.logger.info("✅ [FPE] Using cached modTime for download: \(LogRedaction.text(cached.modTime), privacy: .public)")
            } else if let fpItem = fileItem as? FileProviderItem {
                cachedModTime = fpItem.rawModificationDate
                Self.logger.info("✅ [FPE] Using item modTime for download: \(LogRedaction.text(fpItem.rawModificationDate), privacy: .public)")
            } else {
                cachedModTime = nil
            }

            let capturedModTime = cachedModTime
            await MainActor.run {
                guard FileManager.default.fileExists(atPath: destination.path) else {
                    completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                    return
                }

                // Set proper permissions
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)

                // Get actual file size
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0

                // Use the exact same modTime string that enumeration cached.
                // This prevents version mismatch (error flash + re-download).
                let modDateString: String
                if let cached = capturedModTime {
                    modDateString = cached
                } else {
                    modDateString = fileItem.contentModificationDate??.ISO8601Format() ?? Date().ISO8601Format()
                }

                let resultItem = FileProviderItem(
                    identifier: itemIdentifier,
                    isDirectory: false,
                    modificationDate: modDateString,
                    size: fileSize
                )

                Self.logger.info("✅ [FPE] Successfully downloaded: \(LogRedaction.name(path.lastPathComponent), privacy: .public) (\(LogRedaction.text(fileSize), privacy: .public) bytes)")
                Self.logger.info("✅ [FPE] Calling completionHandler for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")
                completionHandler(destination, resultItem, nil)
                Self.logger.info("✅ [FPE] completionHandler returned for: \(LogRedaction.name(path.lastPathComponent), privacy: .public)")

                // NOTE: Do NOT call signalErrorResolved here — calling it after every
                // download can itself cause a brief error flash in the UI. Error resolution
                // is handled by the enumerator's signalSyncHealthy() on successful enumeration.

                // Schedule cleanup of temp file after a delay
                // The system needs time to copy the file to its destination
                let tempFileToClean = destination
                Task.detached {
                    try? await Task.sleep(nanoseconds: 30_000_000_000) // 30 seconds
                    if FileManager.default.fileExists(atPath: tempFileToClean.path) {
                        try? FileManager.default.removeItem(at: tempFileToClean)
                        print("🧹 Cleaned up temp file: \(tempFileToClean.lastPathComponent)")
                    }
                }
            }

        } catch {
            print("❌ Download failed for \(path.lastPathComponent): \(error)")
            throw error
        }
    }
    
    private typealias DownloadStrategy = FileProviderLogic.DownloadStrategy

    private func determineDownloadStrategy(for url: URL, size: Int64) -> DownloadStrategy {
        FileProviderLogic.downloadStrategy(fileExtension: url.pathExtension, size: size)
    }
    
    private func performDownloadWithStrategy(
        strategy: DownloadStrategy,
        remote: String,
        path: URL,
        destination: URL,
        progress: Progress
    ) async throws {
        
        switch strategy {
        case .imageOptimized:
            // For images, use optimized download with immediate availability
            try await performImageOptimizedDownload(remote: remote, path: path, destination: destination, progress: progress)
            
        case .streaming:
            // For large files, use streaming download
            try await performStreamingDownload(remote: remote, path: path, destination: destination, progress: progress)
            
        case .chunked:
            // For medium files, use chunked download
            try await performChunkedDownload(remote: remote, path: path, destination: destination, progress: progress)
            
        case .direct:
            // For small files, use direct download
            try await performDirectDownload(remote: remote, path: path, destination: destination, progress: progress)
        }
    }
    
    private func performImageOptimizedDownload(remote: String, path: URL, destination: URL, progress: Progress) async throws {
        // Images use optimized 32KB buffering with responsive network service
        progress.localizedDescription = String(localized: "Loading image...")
        
        // Use the original RemoteFiles.download method for now to fix the immediate issue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(remote: remote, path: path, destination: destination, progress: progress) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    private func performStreamingDownload(remote: String, path: URL, destination: URL, progress: Progress) async throws {
        // For large files, use streaming to minimize memory usage
        progress.localizedDescription = String(localized: "Streaming large file...")
        
        // Use the original RemoteFiles.download method which handles URLs correctly
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(remote: remote, path: path, destination: destination, progress: progress) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    private func performChunkedDownload(remote: String, path: URL, destination: URL, progress: Progress) async throws {
        // For medium files, use chunked download
        progress.localizedDescription = String(localized: "Downloading in chunks...")
        
        // Use the original RemoteFiles.download method which handles URLs correctly
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(remote: remote, path: path, destination: destination, progress: progress) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    private func performDirectDownload(remote: String, path: URL, destination: URL, progress: Progress) async throws {
        // For small files, use direct download
        progress.localizedDescription = String(localized: "Downloading file...")
        
        // Use the original RemoteFiles.download method which handles URLs correctly
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(remote: remote, path: path, destination: destination, progress: progress) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
    
    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?, options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        // A success proves the domain is healthy: clear any pending "Paused" (throttled).
        let reportedHandler = completionHandler
        // Journal bookkeeping for this create (see OfflineChangeRecorder).
        let perfArrived = Date()   // when the system called us; read by the [perf] line at the end
        let change = OfflineChangeContext(kind: .create)
        let completionHandler: (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void = { [weak self] item, fields, flag, error in
            if error == nil, let self { FPEDomainHealth.markHealthy(domain: self.domain) }
            change.finished(error: error)
            reportedHandler(item, fields, flag, error)
        }
        Self.logger.info("📝📝📝 CREATE ITEM CALLED 📝📝📝")
        Self.logger.info("📝 [createItem] Filename: \(LogRedaction.name(itemTemplate.filename), privacy: .public)")
        Self.logger.info("📝 [createItem] Parent: \(LogRedaction.text(itemTemplate.parentItemIdentifier.rawValue), privacy: .public)")
        Self.logger.info("📝 [createItem] ContentType: \(LogRedaction.text(itemTemplate.contentType?.identifier ?? "unknown"), privacy: .public)")
        Self.logger.info("📝 [createItem] Has contents: \(LogRedaction.text(url != nil), privacy: .public)")
        Self.logger.info("📝 [createItem] Options: \(LogRedaction.text(String(describing: options)), privacy: .public)")
        Self.logger.info("📝 [createItem] Fields: \(LogRedaction.text(String(describing: fields)), privacy: .public)")
        let createLog = """
        📝 ========== CREATE ITEM CALLED ==========
        📝 Template filename: \(itemTemplate.filename)
        📝 Parent identifier: \(itemTemplate.parentItemIdentifier.rawValue)
        📝 Content type: \(itemTemplate.contentType?.identifier ?? "unknown")
        📝 Has contents URL: \(url != nil)
        📝 Options: \(options)
        """
        print(createLog)

        // Where the create lands, decided before anything is uploaded: system
        // files and lock markers are acknowledged without an upload; at the
        // root, a folder named after an enabled remote already exists, other
        // root folders are stale remote folders (evicted) unless write routing
        // is on, and anything else goes to the write-routing destination — or
        // is refused with a message when routing is off.
        let filename = itemTemplate.filename
        let createParent: FileProviderLogic.CreateParent
        switch itemTemplate.parentItemIdentifier {
        case .rootContainer: createParent = .root
        case .workingSet, .trashContainer: createParent = .systemContainer
        default: createParent = .folder(itemTemplate.parentItemIdentifier.rawValue)
        }
        let isFolderTemplate = itemTemplate.contentType == .folder
        let routing = WriteRoutingConfig.current
        let createTarget = FileProviderLogic.createTarget(
            parent: createParent, filename: filename, isFolder: isFolderTemplate,
            enabledRemotes: Set(SharedData.enabledRemotes),
            nameIsUnsupportedRemote: createParent == .root && isFolderTemplate && DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(filename),
            routingDestination: routing.isFullyConfigured ? routing.destinationIdentifier : nil)

        var path: String
        switch createTarget {
        case .ignore(let identifier):
            Self.logger.info("📝 [createItem] Skipping system/lock file: \(LogRedaction.name(filename), privacy: .public)")
            // Answer as created; nothing is uploaded.
            let newItem = FileProviderItem(identifier: NSFileProviderItemIdentifier(rawValue: identifier), isDirectory: false, modificationDate: Date().ISO8601Format(), size: 0)
            completionHandler(newItem, [], false, nil)
            return Progress()
        case .existingRemote(let remoteName):
            // The user is recreating an existing remote folder: no upload needed.
            print("📝 Root-level remote folder '\(remoteName)' is enabled, returning item")
            completionHandler(FileProviderItem(identifier: NSFileProviderItemIdentifier(rawValue: remoteName), isDirectory: true), [], false, nil)
            return Progress()
        case .evictRootFolder(let remoteName):
            // Not an enabled remote (or Filen, unsupported here) and no routing:
            // drop the stale remote folder so the system stops retrying it.
            print("📝 Remote '\(remoteName)' is not enabled or unsupported - evicting from Files")
            let itemIdentifier = NSFileProviderItemIdentifier(rawValue: remoteName)
            Task {
                if let manager = NSFileProviderManager(for: self.domain) {
                    do {
                        try await manager.evictItem(identifier: itemIdentifier)
                        print("✅ Evicted remote '\(remoteName)' from Files cache")
                    } catch {
                        print("⚠️ Could not evict '\(remoteName)': \(error)")
                    }
                }
            }
            completionHandler(FileProviderItem(identifier: itemIdentifier, isDirectory: true), [], false, nil)
            return Progress()
        case .refuseAtRoot:
            // The system surfaces NSLocalizedDescription in the save error UI.
            Self.logger.error("❌ [createItem] root-level create with no routing configured: \(LogRedaction.name(filename), privacy: .public)")
            let err = NSError(
                domain: "com.blainemiller.ReSpace",
                code: -1001,
                userInfo: [NSLocalizedDescriptionKey:
                    String(localized: "Enter Space can't save \"\(itemTemplate.filename)\" at its root. To save files here, open Enter Space and configure a default write location.")]
            )
            completionHandler(nil, [], false, err)
            return Progress()
        case .create(let identifier):
            if createParent == .root, identifier.contains("/") {
                print("📝 Write-routing redirect: '\(filename)' → '\(identifier)'")
            }
            path = identifier
        }

        if let refusal = Self.lockdownRefusal([path]) {
            completionHandler(nil, [], false, refusal)
            return Progress()
        }

        // Children of disabled or unsupported (Filen) remotes: evict, and answer
        // as created so the system doesn't retry forever.
        let potentialRemote = FileProviderLogic.remoteComponent(of: path)
        let isFilen = DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(potentialRemote)
        if !potentialRemote.isEmpty,
           let blocked = FileProviderLogic.blockedRemote(isEnabled: SharedData.enabledRemotes.contains(potentialRemote), isHidden: false, isUnsupported: isFilen) {
            print("📝 Item '\(path)' belongs to \(blocked.rawValue) remote '\(potentialRemote)' - evicting")
            let itemIdentifier = NSFileProviderItemIdentifier(rawValue: path)
            Task {
                if let manager = NSFileProviderManager(for: self.domain) {
                    do {
                        try await manager.evictItem(identifier: itemIdentifier)
                        print("✅ Evicted child item of disabled remote: \(path)")
                    } catch {
                        print("⚠️ Could not evict '\(path)': \(error)")
                    }
                }
            }
            completionHandler(FileProviderItem(identifier: itemIdentifier, isDirectory: isFolderTemplate), [], false, nil)
            return Progress()
        }

        // INSIDE a package: answer as created; the whole package is uploaded
        // when it is saved.
        if FileProviderLogic.isInsidePackage(path) {
            Self.logger.warning("📦 [createItem] Path is INSIDE a bundle: \(LogRedaction.name(path), privacy: .public)")
            let newItem = FileProviderItem(identifier: NSFileProviderItemIdentifier(rawValue: path), isDirectory: isFolderTemplate, modificationDate: Date().ISO8601Format(), size: 0)
            completionHandler(newItem, [], false, nil)
            return Progress()
        }

        Self.logger.info("📝 [createItem] Built path: \(LogRedaction.name(path), privacy: .public), enabledRemotes: \(LogRedaction.text(SharedData.enabledRemotes.joined(separator: ", ")), privacy: .public)")
        guard let remote = path.remote else {
            Self.logger.error("❌ [createItem] Failed to extract remote from path: \(LogRedaction.name(path), privacy: .public)")
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        path = path.path

        // Normalize path - remove leading/trailing slashes and handle empty/root path
        path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        // Build the correct item identifier - IMPORTANT: avoid double slashes
        let newItemIdentifier: NSFileProviderItemIdentifier
        if path.isEmpty || path == "/" {
            // This is a remote root (e.g., "pcloud" with no subpath)
            newItemIdentifier = NSFileProviderItemIdentifier(rawValue: remote)
            path = "" // Normalize to empty string
        } else {
            newItemIdentifier = NSFileProviderItemIdentifier(rawValue: "\(remote)/\(path)")
        }

        Self.logger.info("📝 [createItem] Final: \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public) hasContents=\(LogRedaction.text(url != nil), privacy: .public)")

        let progress = Progress()

        // From here the create goes to the service. Remote roots are only
        // acknowledged, so they are not journaled.
        if !path.isEmpty {
            change.track(identifier: newItemIdentifier.rawValue, isFolder: isFolderTemplate,
                         size: url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? nil })
            if OfflineChangeRecorder.failFastIfUnreachable(change, complete: { completionHandler(nil, [], false, $0) }) { return progress }
        }

        // IMPORTANT: Check .mayAlreadyExist FIRST - during reimport, items may already exist
        // We should just return the item info without trying to create it on the server
        if options.contains(.mayAlreadyExist) && itemTemplate.contentType == .folder {
            print("📝 Folder may already exist (reimport), fetching info: \(remote):/\(path)")

            // For remote roots or empty paths, just return a folder item
            if path.isEmpty {
                print("📝 Remote root folder, returning item without server call")
                let newItem = FileProviderItem(identifier: newItemIdentifier, isDirectory: true)
                completionHandler(newItem, [], false, nil)
                return progress
            }

            // A re-import replays one of these for every folder the Mac holds, and a
            // listing of the parent per folder took ~20 s each on a NAS: thousands of
            // folders blocked every upload for hours. An ASCII name is spelled the same
            // in every normalization form, so no listing is needed to name it; answer
            // now and make sure the folder exists (mkdir is a no-op when it does).
            if path.allSatisfy({ $0.isASCII }) {
                let cached = Self.getCachedItem(identifier: newItemIdentifier.rawValue)
                let newItem = FileProviderItem(identifier: newItemIdentifier, isDirectory: true, modificationDate: cached?.modTime ?? Date().ISO8601Format())
                completionHandler(newItem, [], false, nil)
                if cached == nil, let url = URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path) {
                    // One at a time: a replay can name tens of thousands of folders,
                    // and a NAS refuses requests when flooded.
                    Self.reimportMkdirQueue.async {
                        let done = DispatchSemaphore(value: 0)
                        RemoteFiles.mkdir(remote: remote, path: url) { error in
                            if let error {
                                Self.logger.error("❌ [createItem] mkdir after re-import failed for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                            }
                            done.signal()
                        }
                        _ = done.wait(timeout: .now() + 60)
                    }
                }
                return progress
            }

            // For subfolders, try to get info from server
            let (parentPath, fileName) = FileProviderLogic.parentAndLeaf(of: path)

            RemoteFiles.load(remote: remote, path: URL(string: parentPath.isEmpty ? "/" : parentPath)) { error, files in
                if let file = files.first(where: { $0.name == fileName }) {
                    // Swift's == is canonical-equivalence, so this also matches a server
                    // name in the other normalization form; identify it by the server's
                    // bytes, which is what enumerating the parent reports.
                    let parentID = parentPath.isEmpty ? remote : "\(remote)/\(parentPath)"
                    let newItem = FileProviderItem(
                        identifier: NSFileProviderItemIdentifier(rawValue: "\(parentID)/\(file.name)"),
                        isDirectory: file.isDir,
                        modificationDate: file.modTime,
                        size: file.size
                    )
                    print("📝 Found existing folder on server: \(fileName)")
                    completionHandler(newItem, [], false, nil)
                } else {
                    // Folder doesn't exist on server - create it
                    print("📝 Folder not found on server, creating: \(remote):/\(path)")
                    RemoteFiles.mkdir(remote: remote, path: URL(string: path)!) { error in
                        if error != nil {
                            print("Error creating folder \(String(describing: error))")
                            completionHandler(nil, [], false, error)
                            return
                        }
                        let newItem = FileProviderItem(identifier: newItemIdentifier, isDirectory: true)
                        completionHandler(newItem, [], false, nil)
                    }
                }
            }
            return progress
        }

        if itemTemplate.contentType == .folder {
            // For remote roots, just return the item - don't try to mkdir
            if path.isEmpty {
                print("📝 Remote root folder, returning item without mkdir")
                let newItem = FileProviderItem(identifier: newItemIdentifier, isDirectory: true)
                completionHandler(newItem, [], false, nil)
                return progress
            }

            print("Creating folder \(remote):/\(path)")
            RemoteFiles.mkdir(remote: remote, path: URL(string: path)!) { error in
                if error != nil {
                    print("Error creating folder \(String(describing: error))")
                    completionHandler(nil, [], false, error)
                    return
                }

                let newItem = FileProviderItem(identifier: newItemIdentifier, isDirectory: true)
                completionHandler(newItem, [], false, nil)
            }
         } else if let contentsURL = url, options.contains(.mayAlreadyExist) {
            // Re-import: the system hands back files it already had. The copy on
            // the service may be newer; uploading the local one would overwrite it.
            let identifier = newItemIdentifier
            Task {
                if let existing = await Self.existingItemToKeep(remote: remote, path: path, identifier: identifier, localContents: contentsURL) {
                    Self.logger.info("📝 [createItem] \(LogRedaction.text(identifier.rawValue), privacy: .public) already exists; keeping the service's copy")
                    completionHandler(existing, [], false, nil)
                } else {
                    _ = self.createItem(basedOn: itemTemplate, fields: fields, contents: contentsURL, options: options.subtracting(.mayAlreadyExist), request: request, completionHandler: completionHandler)
                }
            }
         } else if let contentsURL = url, Self.isDirectory(contentsURL) {
            // A package document: upload the folder as a tree.
            self.waitForConfig()
            progress.kind = .file
            progress.fileOperationKind = .uploading
            let packageIdentifier = newItemIdentifier
            let templateDate: Date? = itemTemplate.contentModificationDate ?? nil
            let packagePath = path
            Task {
                do {
                    let size = try await Self.uploadPackage(from: contentsURL, remote: remote, path: packagePath, progress: progress)
                    let modTime = await Self.packageVersion(remote: remote, path: packagePath) ?? Date().ISO8601Format()
                    Self.cacheItem(identifier: packageIdentifier.rawValue, isDir: true, modTime: modTime, size: size)
                    Self.rememberLocalDate(templateDate, for: packageIdentifier.rawValue, version: modTime)
                    completionHandler(FileProviderItem(identifier: packageIdentifier, isDirectory: true, modificationDate: modTime, size: size, localContentModificationDate: templateDate), [], false, nil)
                } catch {
                    Self.logger.error("❌ [createItem] Package upload failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                    completionHandler(nil, [], false, FPEDomainHealth.report(error))
                }
            }
         } else if let contentsURL = url {
            Self.logger.info("📤 [createItem] Starting upload: \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public) from \(LogRedaction.name(contentsURL.path), privacy: .public)")

            // Wait for rclone config to be loaded (async init may still be in progress)
            self.waitForConfig()

            // Configure progress for proper reporting to Files app
            // IMPORTANT: Set totalUnitCount to actual file size BEFORE returning the Progress
            // iOS observes fractionCompleted via KVO — it needs real byte counts, not 0-100
            let uploadFileSize = (try? FileManager.default.attributesOfItem(atPath: contentsURL.path)[.size] as? Int64) ?? 0
            progress.totalUnitCount = max(uploadFileSize, 1)
            progress.completedUnitCount = 0
            progress.kind = .file
            progress.fileOperationKind = .uploading
            progress.localizedDescription = String(localized: "Uploading \(itemTemplate.filename)...")
            progress.fileTotalCount = 1
            progress.fileCompletedCount = 0
            Self.logger.info("📤 [createItem] Progress configured: total=\(LogRedaction.text(uploadFileSize), privacy: .public) bytes")

            // The upload itself, to `path` under `uploadItemIdentifier`: the
            // item's own, or a conflict name when a replay finds someone
            // else's file already there (`conflictName`).
            func startUpload(path: String, uploadItemIdentifier: NSFileProviderItemIdentifier, conflictName: String?) {
            UploadLedger.recordPending(key: uploadItemIdentifier.rawValue, size: uploadFileSize)
            let uploadStarted = Date()
            // Read now: the system may have removed the staged file by the time
            // a slow completion looks at it (its size then reads as 0).
            let uploadedFileDate = (try? contentsURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            RemoteFiles.upload(remote: remote, path: path, source: contentsURL, progress: progress) { [logger = Self.logger] error in
                // Don't dispatch to DispatchQueue.main — FPE has no active main run loop
                // and main queue dispatch can stall indefinitely, blocking the upload completion
                if let error = error {
                    logger.error("❌ [createItem] Upload failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                    UploadLedger.recordFailed(key: uploadItemIdentifier.rawValue, size: uploadFileSize, error: error.localizedDescription)
                    // Return .cannotSynchronize so Files app shows retry option
                    let userInfo: [String: Any] = [
                        NSLocalizedDescriptionKey: String(localized: "Upload failed for \(itemTemplate.filename)"),
                        NSLocalizedRecoverySuggestionErrorKey: String(localized: "The file could not be uploaded. Please try again."),
                        NSUnderlyingErrorKey: error
                    ]
                    _ = FPEDomainHealth.make(.cannotSynchronize)
                    let retryableError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: userInfo)
                    completionHandler(nil, [], false, retryableError)
                    return
                }

                logger.info("✅ [createItem] Upload succeeded for: \(LogRedaction.text(uploadItemIdentifier.rawValue), privacy: .public)")
                // Timing for the small-file benchmark (Scripts/fpe-tests, ES_FPE_BENCH=1): where a
                // create spends its time. No names, only durations.
                let perfUploadMs = Int(Date().timeIntervalSince(uploadStarted) * 1000)
                let perfStatStarted = Date()

                // Fetch actual server mod time to avoid version mismatch that causes stuck sync
                var serverModTime = Date().ISO8601Format()
                var serverSize = Int64(contentsURL.fileSize())
                do {
                    let info = try DirectRcloneInterface.shared.getFileInfoSync(remote: remote, path: path)
                    if let exists = info["exists"] as? Bool, exists,
                       let modTime = info["modTime"] as? String {
                        serverModTime = modTime
                        logger.info("✅ [createItem] Got server modTime: \(LogRedaction.text(modTime), privacy: .public)")
                        // The real version is known: an earlier provisional one is history.
                        OfflineChangeJournal.shared.forget(kind: .unconfirmedUpload, identifier: uploadItemIdentifier.rawValue)
                    } else {
                        // Just uploaded, yet "not there": throws when that is
                        // the service being unreachable (handled below).
                        try DirectRcloneInterface.shared.confirmMissingSync(remote: remote, path: path)
                    }
                    if let sizeNumber = info["size"] as? NSNumber {
                        serverSize = sizeNumber.int64Value
                    }
                } catch {
                    // The bytes are up, but the service went away before it could
                    // say what version it gave them. Reporting "now" as the
                    // version (as this used to) hands the system a base the
                    // service never had: the next save or delete of this file
                    // then reads as a conflict with someone else's change. The
                    // system gets the file's own date instead, and the journal
                    // remembers what was uploaded so that copy is recognised.
                    if FileProviderLogic.isRemoteUnreachable(error) {
                        serverSize = uploadFileSize
                        serverModTime = OfflineReplay.provisionalVersion(uploadedDate: uploadedFileDate)
                        OfflineChangeJournal.shared.noteUnconfirmedUpload(identifier: uploadItemIdentifier.rawValue, provisionalVersion: serverModTime,
                                                                          size: uploadFileSize, uploadedDate: uploadedFileDate, started: uploadStarted)
                        logger.warning("⚠️ [createItem] Uploaded, but the service became unreachable before its version could be read")
                    }
                    logger.warning("⚠️ [createItem] Could not fetch server modTime, using local time: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                }

                let perfStatMs = Int(Date().timeIntervalSince(perfStatStarted) * 1000)
                UploadLedger.recordUploaded(
                    key: uploadItemIdentifier.rawValue, size: serverSize, remoteModTime: serverModTime,
                    sha256: UploadLedger.sha256(ofFileAt: contentsURL))

                // Keep the version on the server's modTime (what enumeration reports) but
                // echo the file's own date, so the system leaves the file on disk alone.
                // Cache it too: a lookup before the next listing would otherwise get a
                // synthetic "now" version, which reads as a remote edit and re-downloads.
                FileProviderExtension.cacheItem(identifier: uploadItemIdentifier.rawValue, isDir: false, modTime: serverModTime, size: serverSize)
                let templateDate: Date? = itemTemplate.contentModificationDate ?? nil
                let stagedDate: Date? = (try? contentsURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let localDate = templateDate ?? stagedDate
                FileProviderExtension.rememberLocalDate(localDate, for: uploadItemIdentifier.rawValue, version: serverModTime)
                logger.info("✅ [createItem] local date template=\(LogRedaction.text(templateDate?.timeIntervalSince1970 ?? -1), privacy: .public) staged=\(LogRedaction.text(stagedDate?.timeIntervalSince1970 ?? -1), privacy: .public)")
                let newItem = FileProviderItem(identifier: uploadItemIdentifier, isDirectory: false, modificationDate: serverModTime, size: serverSize, localContentModificationDate: localDate)
                if let conflictName {
                    change.recordOutcome(.keptBoth, note: String(localized: "A file with this name appeared on the service. Yours was uploaded as \(conflictName)."))
                }
                // One line per create for the small-file benchmark: where its time went. Durations
                // and the arrival time only, never a name. pre = arrival to upload start (our own work
                // before the transfer), post = metadata call done to completion (ledger hash, caches).
                let perfDone = Date()
                let perfPre = Int(uploadStarted.timeIntervalSince(perfArrived) * 1000)
                let perfPost = Int(perfDone.timeIntervalSince(perfStatStarted) * 1000) - perfStatMs
                logger.notice("⏱ [perf] createItem arrive=\(Int(perfArrived.timeIntervalSince1970 * 1000), privacy: .public) pre_ms=\(perfPre, privacy: .public) upload_ms=\(perfUploadMs, privacy: .public) stat_ms=\(perfStatMs, privacy: .public) post_ms=\(perfPost, privacy: .public) total_ms=\(Int(perfDone.timeIntervalSince(perfArrived) * 1000), privacy: .public) bytes=\(uploadFileSize, privacy: .public)")
                completionHandler(newItem, [], false, nil)
            }
            }

            // A REPLAY (this create failed before and is being run again): the
            // service may have gained a file of this name in the meantime, or
            // an interrupted earlier run may already have put ours there.
            let createPath = path
            let createIdentifier = newItemIdentifier
            // The same check runs for a first attempt when the remote has not
            // answered lately (see OfflineChangeRecorder.mustAskFirst).
            guard OfflineChangeRecorder.mustAskFirst(change, replay: change.replayEntry != nil) else {
                startUpload(path: createPath, uploadItemIdentifier: createIdentifier, conflictName: nil)
                return progress
            }
            let templateDate: Date? = itemTemplate.contentModificationDate ?? nil
            OfflineServing.queue.async {
                let stagedDate = (try? contentsURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                // A service that cannot be asked: do not upload onto a name
                // whose contents are unknown. The create stays waiting.
                let server: FileProviderVersioning.ServerState?
                do {
                    server = try OfflineChangeRecorder.serverState(remote: remote, path: createPath)
                } catch {
                    completionHandler(nil, [], false, OfflineChangeRecorder.cannotAskError(error))
                    return
                }
                switch OfflineReplay.create(localSize: uploadFileSize, localDates: [stagedDate, templateDate], server: server) {
                case .upload:
                    startUpload(path: createPath, uploadItemIdentifier: createIdentifier, conflictName: nil)
                case .alreadyUploaded:
                    guard let server else { return }
                    Self.logger.info("📝 [createItem] replay: \(LogRedaction.text(createIdentifier.rawValue), privacy: .public) is already on the service")
                    FileProviderExtension.cacheItem(identifier: createIdentifier.rawValue, isDir: false, modTime: server.modTime, size: server.size)
                    FileProviderExtension.rememberLocalDate(templateDate ?? stagedDate, for: createIdentifier.rawValue, version: server.modTime)
                    completionHandler(FileProviderItem(identifier: createIdentifier, isDirectory: false, modificationDate: server.modTime,
                                                       size: server.size, localContentModificationDate: templateDate ?? stagedDate), [], false, nil)
                case .keepBoth:
                    let parts = FileProviderLogic.parentAndLeaf(of: createPath)
                    let copyName = FileProviderVersioning.conflictCopyName(filename: parts.leaf, deviceName: DeviceIdentifier.shared.deviceName, date: Date())
                    let copyPath = parts.parent.isEmpty ? copyName : "\(parts.parent)/\(copyName)"
                    Self.logger.warning("⚔️ [createItem] replay: \(LogRedaction.text(createIdentifier.rawValue), privacy: .public) exists on the service; uploading as \(LogRedaction.name(copyName), privacy: .public)")
                    startUpload(path: copyPath, uploadItemIdentifier: NSFileProviderItemIdentifier(rawValue: "\(remote)/\(copyPath)"), conflictName: copyName)
                }
            }
        } else if options.contains(.mayAlreadyExist) {
            // File already exists on server - just return the item without uploading
            print("📝 File may already exist, returning existing item: \(remote):/\(path)")

            // Try to get the file info from the server
            let (parentPath, fileName) = FileProviderLogic.parentAndLeaf(of: path)

            // Capture newItemIdentifier for use in closure
            let existingItemIdentifier = newItemIdentifier

            RemoteFiles.load(remote: remote, path: URL(string: parentPath.isEmpty ? "/" : parentPath)) { error, files in
                if let file = files.first(where: { $0.name == fileName }) {
                    let newItem = FileProviderItem(
                        identifier: existingItemIdentifier,
                        isDirectory: file.isDir,
                        modificationDate: file.modTime,
                        size: file.size
                    )
                    completionHandler(newItem, [], false, nil)
                } else {
                    // File doesn't exist on server and no contents provided
                    print("❌ File doesn't exist and no contents provided")
                    completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                }
            }
        } else {
           print("❌ No contents URL provided for non-folder item")
           completionHandler(nil, [], false, FPEDomainHealth.make(.serverUnreachable))
       }
       return progress
   }

   func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields, contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        // A success proves the domain is healthy: clear any pending "Paused" (throttled).
        let reportedHandler = completionHandler
        // Journal bookkeeping for this change (see OfflineChangeRecorder).
        let change = OfflineChangeContext(kind: .modify)
        let completionHandler: (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void = { [weak self] item2, fields, flag, error in
            if error == nil, let self { FPEDomainHealth.markHealthy(domain: self.domain) }
            change.finished(error: error)
            reportedHandler(item2, fields, flag, error)
        }
       Self.logger.info("🔧🔧🔧 MODIFY ITEM CALLED 🔧🔧🔧")
       Self.logger.info("🔧 [modifyItem] Item: \(LogRedaction.text(item.itemIdentifier.rawValue), privacy: .public)")
       Self.logger.info("🔧 [modifyItem] Changed fields: \(LogRedaction.text(String(describing: changedFields)), privacy: .public)")
       Self.logger.info("🔧 [modifyItem] Filename: \(LogRedaction.name(item.filename), privacy: .public)")
       Self.logger.info("🔧 [modifyItem] Has contents: \(LogRedaction.text(newContents != nil), privacy: .public)")
       let logMsg = """
       🔧 ========== MODIFY ITEM CALLED ==========
       🔧 Item identifier: \(item.itemIdentifier.rawValue)
       🔧 Changed fields: \(changedFields)
       🔧 Filename: \(item.filename)
       🔧 Parent: \(item.parentItemIdentifier.rawValue)
       🔧 Has contents: \(newContents != nil)
       🔧 Contains .filename: \(changedFields.contains(.filename))
       🔧 Contains .parentItemIdentifier: \(changedFields.contains(.parentItemIdentifier))
       🔧 Contains .contents: \(changedFields.contains(.contents))
       """
       print(logMsg)

       // What the system already holds for this item. `baseVersion` carries our own
       // modTime bytes; any result that didn't change the server's copy must hand
       // them back unchanged. A fresh version (or the system's template item, which
       // has an EMPTY version) reads as a remote edit: the system re-downloads the
       // file and replaces it under an app that has it open.
       //
       // The template only carries the fields in `changedFields`: its size and date
       // are blank on a rename, so those come from what we already know instead.
       let cachedBase = FileProviderExtension.getCachedItem(identifier: item.itemIdentifier.rawValue)
       let versionString = String(data: version.contentVersion, encoding: .utf8)
       let knownModTime = FileProviderLogic.knownModTime(baseVersion: version.contentVersion, cachedModTime: cachedBase?.modTime)
       let baseModTime = knownModTime ?? Date().ISO8601Format()
       let baseSize = cachedBase?.size ?? 0
       if changedFields.contains(.contentModificationDate) {
           let changedDate: Date? = item.contentModificationDate ?? nil
           FileProviderExtension.rememberLocalDate(changedDate, for: item.itemIdentifier.rawValue, version: baseModTime)
       }
       let localDate = FileProviderExtension.localDate(for: item.itemIdentifier.rawValue, version: knownModTime)
       Self.logger.info("🔧 [modifyItem] base version=\(LogRedaction.text(versionString ?? "<binary>"), privacy: .public) known=\(LogRedaction.text(knownModTime ?? "nil"), privacy: .public) cachedSize=\(LogRedaction.text(cachedBase?.size ?? -1), privacy: .public) localDate=\(LogRedaction.text(localDate?.timeIntervalSince1970 ?? -1), privacy: .public)")

       // A rename or move keeps the content, but the result must describe the item at
       // its new path the way the next listing will, or the system sees a remote edit.
       let isDirectoryItem = item.contentType == .folder
       func movedItem(_ identifier: NSFileProviderItemIdentifier, remote: String, path: String) async -> FileProviderItem {
           let state = await FileProviderExtension.serverState(remote: remote, path: path)
           let modTime = state?.modTime ?? baseModTime
           let size = state?.size ?? baseSize
           FileProviderExtension.cacheItem(identifier: identifier.rawValue, isDir: isDirectoryItem, modTime: modTime, size: size)
           FileProviderExtension.rememberLocalDate(localDate, for: identifier.rawValue, version: modTime)
           if isDirectoryItem && !FileProviderItem.isPackageName(identifier.rawValue) {
               // Identifiers are paths, so everything inside a renamed folder has a new
               // identifier; the system drops the old ones and learns the new ones by
               // listing the folder. Have it do that now rather than whenever the
               // folder is next opened.
               let domain = self.domain
               Task.detached {
                   // After the system has taken the new identifier.
                   try? await Task.sleep(nanoseconds: 1_000_000_000)
                   await FileProviderExtension.announceMovedFolder(identifier, remote: remote, path: path, domain: domain)
               }
           }
           return FileProviderItem(identifier: identifier, isDirectory: isDirectoryItem, modificationDate: modTime, size: size, localContentModificationDate: localDate)
       }

       // The item, and the folder it is being moved to.
       if let refusal = Self.lockdownRefusal([item.itemIdentifier.rawValue, item.parentItemIdentifier.rawValue]
            .filter { !$0.hasPrefix("NSFileProvider") }) {
           completionHandler(nil, [], false, refusal)
           return Progress()
       }

       // Handle items from disabled or unsupported (Filen) remotes
       let potentialRemote = FileProviderLogic.remoteComponent(of: item.itemIdentifier.rawValue)
       if !potentialRemote.isEmpty,
          let blocked = FileProviderLogic.blockedRemote(isEnabled: SharedData.enabledRemotes.contains(potentialRemote), isHidden: false,
                                                        isUnsupported: DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(potentialRemote)) {
           print("🔧 Item '\(item.itemIdentifier.rawValue)' belongs to \(blocked.rawValue) remote '\(potentialRemote)' - evicting")
           if blocked == .unsupported {
               print("⚠️ [FPE] Filen remotes are not supported in File Provider Extension. Access this remote from the Enter Space app instead.")
           }
           Task {
               if let manager = NSFileProviderManager(for: self.domain) {
                   try? await manager.evictItem(identifier: item.itemIdentifier)
               }
           }
           // Return success to prevent retry loop
           let newItem = FileProviderItem(identifier: item.itemIdentifier, isDirectory: item.contentType == .folder)
           completionHandler(newItem, [], false, nil)
           return Progress()
       }

       // Skip lock files - they shouldn't be modified through FPE
       let modifyFilename = (item.itemIdentifier.rawValue as NSString).lastPathComponent
       if FileProviderLogic.isInternalFile(modifyFilename) {
           Self.logger.info("🔒 [modifyItem] Skipping lock file: \(LogRedaction.name(modifyFilename), privacy: .public)")
           let updatedItem = FileProviderItem(identifier: item.itemIdentifier, isDirectory: false, modificationDate: baseModTime, size: baseSize, localContentModificationDate: localDate)
           completionHandler(updatedItem, [], false, nil)
           return Progress()
       }

       // INSIDE a package: answer unchanged; the whole package is uploaded
       // when the package itself is saved.
       if FileProviderLogic.isInsidePackage(item.itemIdentifier.rawValue) {
           Self.logger.warning("📦 [modifyItem] Path is INSIDE a bundle: \(LogRedaction.text(item.itemIdentifier.rawValue), privacy: .public)")
           let updatedItem = FileProviderItem(identifier: item.itemIdentifier, isDirectory: item.contentType == .folder, modificationDate: baseModTime, size: baseSize, localContentModificationDate: localDate)
           completionHandler(updatedItem, [], false, nil)
           return Progress()
       }

       guard let remote = item.itemIdentifier.rawValue.remote else {
           print("❌ Failed to get remote from identifier")
           completionHandler(nil, [], false, FPEDomainHealth.make(.serverUnreachable))
           return Progress()
       }
       let progress = Progress()
       let path = item.itemIdentifier.rawValue.path
       // A move that also renames (`mv a dir/b`) arrives as one change to both
       // fields; it goes through the move branch, which uses the new name.
       let operation = FileProviderLogic.modifyOperation(filenameChanged: changedFields.contains(.filename),
                                                          parentChanged: changedFields.contains(.parentItemIdentifier),
                                                          hasContents: newContents != nil,
                                                          contentsIsDirectory: newContents.map(Self.isDirectory) ?? false)
       // From here the change goes to the service (a metadata-only change does not).
       let changeKind: OfflineChange.Kind? = {
           switch operation {
           case .rename: return .rename
           case .move: return .move
           case .uploadContents, .uploadPackage: return .modify
           case .metadataOnly: return nil
           }
       }()
       OfflineChangeRecorder.trace("modify \(operation) \(item.itemIdentifier.rawValue): system base=\(versionString ?? "<binary>") cached=\(cachedBase?.modTime ?? "nil") known=\(knownModTime ?? "nil")")
       if let changeKind, !FileProviderLogic.isRemoteRoot(item.itemIdentifier.rawValue) {
           change.track(kind: changeKind, identifier: item.itemIdentifier.rawValue, isFolder: isDirectoryItem,
                        baseModTime: knownModTime, baseSize: cachedBase?.size,
                        size: newContents.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? nil })
           if OfflineChangeRecorder.failFastIfUnreachable(change, complete: { completionHandler(nil, [], false, $0) }) { return progress }
       }
       if (operation == .rename || operation == .move), FileProviderLogic.isRemoteRoot(item.itemIdentifier.rawValue) {
           // A remote's own folder can't be renamed or moved: on the service that
           // moves everything in the remote (and the rename used to crash here).
           // Answering with the item as it is puts its name and place back.
           Self.logger.warning("🚫 [modifyItem] Refusing to rename/move the remote folder \(LogRedaction.text(item.itemIdentifier.rawValue), privacy: .public)")
           completionHandler(FileProviderItem(identifier: item.itemIdentifier, isDirectory: true, modificationDate: baseModTime, size: baseSize), [], false, nil)
           return progress
       }
       if operation == .rename {
           let targetPath = FileProviderLogic.renameTarget(path: path, newName: item.filename)
           print("Rename at \(remote):/\(path) to \(remote):/\(targetPath)")

           // Check if source and destination are the same (no-op rename)
           if path == targetPath {
               print("📝 Rename is a no-op (src == dst), acknowledging without server call")
               let existingItem = FileProviderItem(identifier: item.itemIdentifier, isDirectory: item.contentType == .folder, modificationDate: baseModTime, size: baseSize, localContentModificationDate: localDate)
               completionHandler(existingItem, [], false, nil)
               return progress
           }

           // Get parent directory for recovery check
           let srcDir = FileProviderLogic.parentAndLeaf(of: path).parent
           let parentPath = srcDir.isEmpty ? "/" : srcDir

           // The rename itself, to `targetPath` (whose last component is
           // `targetName`): the name asked for, or a conflict name when a
           // replay finds something else already there (`conflictName`).
           func performRename(targetPath: String, targetName: String, conflictName: String?) {
           RemoteFiles.rename(srcRemote: remote, srcPath: path, dstRemote: remote, dstPath: targetPath) { [weak self] error in
               guard let self = self else {
                   completionHandler(nil, [], false, FPEDomainHealth.make(.serverUnreachable))
                   return
               }

               if let error = error {
                   print("Failed to rename at \(path) to \(targetPath): \(String(describing: error))")

                   // Check if this is a "source not found" error - the rename may have already completed
                   if FileProviderLogic.isSourceNotFound(error.localizedDescription) {
                       print("📝 Source not found during rename - checking if already renamed")
                       // Check if destination exists by listing parent directory
                       RemoteFiles.load(remote: remote, path: URL(string: parentPath)) { listError, files in
                           if listError == nil, files.contains(where: { $0.name == targetName }) {
                               print("✅ Destination file exists - rename was already completed, acknowledging")
                               let newItemIdentifier = NSFileProviderItemIdentifier(rawValue: "\(remote)/\(targetPath)")
                               // Track the rename for redirect
                               FileProviderExtension.trackRename(from: item.itemIdentifier.rawValue, to: newItemIdentifier.rawValue)
                               Task { completionHandler(await movedItem(newItemIdentifier, remote: remote, path: targetPath), [], false, nil) }
                           } else {
                               print("❌ Destination doesn't exist either - genuine failure")
                               completionHandler(nil, [], false, error)
                           }
                       }
                       return
                   }

                   completionHandler(nil, [], false, error)
                   return
               }

               SharedData.shouldRefresh = true
               let newItemIdentifier = NSFileProviderItemIdentifier(rawValue: "\(remote)/\(targetPath)")
               // Track the rename so we can redirect old identifier lookups
               FileProviderExtension.trackRename(from: item.itemIdentifier.rawValue, to: newItemIdentifier.rawValue)

               let manager = NSFileProviderManager(for: self.domain)
               Task {
                   let newItem = await movedItem(newItemIdentifier, remote: remote, path: targetPath)
                   if let conflictName {
                       change.recordOutcome(.keptBoth, note: String(localized: "Something else already had the new name on the service. Yours was renamed to \(conflictName)."))
                   }
                   // Don't wait for signalEnumerator which can cause deadlocks
                   completionHandler(newItem, [], false, nil)
                   // Signal parent enumerator asynchronously (don't block on this)
                   guard let manager else { return }
                   do {
                       try await manager.signalEnumerator(for: newItem.parentItemIdentifier)
                       print("📡 Signaled parent enumerator after rename: \(newItem.parentItemIdentifier.rawValue)")
                   } catch {
                       print("⚠️ Failed to signal enumerator after rename: \(error)")
                   }
               }
           }
           }

           // A REPLAY: the new name may have been taken on the service since
           // this rename was first tried. Moving over it would replace it.
           let renameTarget = targetPath
           let renameName = item.filename
           // The same check runs for a first attempt when the remote has not
           // answered lately (see OfflineChangeRecorder.mustAskFirst).
           // (Not for a rename that only changes case or normalization: on a
           // service that ignores those, the "destination" is the file itself.)
           let onlyRespelled = path.lowercased().precomposedStringWithCanonicalMapping == renameTarget.lowercased().precomposedStringWithCanonicalMapping
           guard OfflineChangeRecorder.mustAskFirst(change, replay: change.replayEntry != nil), !isDirectoryItem, !onlyRespelled else {
               performRename(targetPath: renameTarget, targetName: renameName, conflictName: nil)
               return progress
           }
           OfflineServing.queue.async {
               // A service that cannot be asked: do not rename onto a name whose
               // contents are unknown. The rename stays waiting.
               let sourceExists: Bool
               let destinationExists: Bool
               do {
                   sourceExists = try OfflineChangeRecorder.serverState(remote: remote, path: path) != nil
                   destinationExists = try OfflineChangeRecorder.serverState(remote: remote, path: renameTarget) != nil
               } catch {
                   completionHandler(nil, [], false, OfflineChangeRecorder.cannotAskError(error))
                   return
               }
               switch OfflineReplay.rename(sourceExists: sourceExists, destinationExists: destinationExists) {
               case .rename, .alreadyDone:
                   // "Already done" is recognised by the rename's own error path.
                   performRename(targetPath: renameTarget, targetName: renameName, conflictName: nil)
               case .keepBoth:
                   let copyName = FileProviderVersioning.conflictCopyName(filename: renameName, deviceName: DeviceIdentifier.shared.deviceName, date: Date())
                   let copyPath = FileProviderLogic.renameTarget(path: path, newName: copyName)
                   Self.logger.warning("⚔️ [modifyItem] replay: \(LogRedaction.name(renameTarget), privacy: .public) exists on the service; renaming to \(LogRedaction.name(copyName), privacy: .public)")
                   performRename(targetPath: copyPath, targetName: copyName, conflictName: copyName)
               }
           }
       } else if operation == .uploadPackage, let newContents {
           // A package document: mirror the saved folder.
           progress.kind = .file
           progress.fileOperationKind = .uploading
           let packageIdentifier = item.itemIdentifier
           let packageDate: Date? = changedFields.contains(.contentModificationDate) ? localDate : ((try? newContents.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? localDate)
           let source = Self.uploadSource(for: newContents, after: knownModTime)
           Task {
               defer { if source.isCopy { try? FileManager.default.removeItem(at: source.url) } }
               do {
                   let size = try await Self.uploadPackage(from: source.url, remote: remote, path: path, progress: progress)
                   let modTime = await Self.packageVersion(remote: remote, path: path) ?? baseModTime
                   Self.cacheItem(identifier: packageIdentifier.rawValue, isDir: true, modTime: modTime, size: size)
                   Self.rememberLocalDate(packageDate, for: packageIdentifier.rawValue, version: modTime)
                   completionHandler(FileProviderItem(identifier: packageIdentifier, isDirectory: true, modificationDate: modTime, size: size, localContentModificationDate: packageDate), [], false, nil)
               } catch {
                   Self.logger.error("❌ [modifyItem] Package upload failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                   completionHandler(nil, [], false, FPEDomainHealth.report(error))
               }
           }
       } else if operation == .uploadContents, let newContents {
           Self.logger.info("📤 [FPE] modifyItem: Updating Contents of \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public)")
           Self.logger.info("📤 [FPE] modifyItem: newContents path = \(LogRedaction.name(newContents.path), privacy: .public)")

           // Capture values needed in closures to avoid Sendable warnings
           let itemIdentifier = item.itemIdentifier
           let itemFilename = item.filename
           let domain = self.domain

           // Configure progress for proper reporting to Files app
           progress.totalUnitCount = 100
           progress.completedUnitCount = 0
           progress.kind = .file
           progress.fileOperationKind = .uploading
           progress.localizedDescription = String(localized: "Uploading \(itemFilename)...")

           // The saved file's own date: a remembered one predates this save.
           let stagedDate: Date? = (try? newContents.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
           let contentsDate = FileProviderLogic.uploadedContentsDate(dateFieldChanged: changedFields.contains(.contentModificationDate), remembered: localDate, staged: stagedDate)

           // Get the new file size before uploading
           let newFileSize = (try? FileManager.default.attributesOfItem(atPath: newContents.path)[.size] as? Int64) ?? 0
           Self.logger.info("📤 [FPE] modifyItem: File size = \(LogRedaction.text(newFileSize), privacy: .public) bytes")

           // Wrap in Task to handle async backup before upload
           Task {
               // Verify we still own the lock before uploading (if locking is enabled)
               if FileLockManager.isEnabled {
                   Self.logger.info("🔒 [Lock] Verifying lock ownership before upload for: \(LogRedaction.name(itemFilename), privacy: .public)")

                   // Check if another device has taken the lock
                   if let lock = await FileLockManager.shared.checkLock(remote: remote, path: path) {
                       if lock.lockedBy != DeviceIdentifier.shared.id {
                           // Cache the lock so it can be cleared with "clear locks" button
                           FileLockManager.shared.cacheRemoteLock(remote: remote, path: path, lock: lock)

                           // Another device owns the lock - block upload with EBUSY
                           Self.logger.error("🚫 [Lock] Upload BLOCKED - File locked by \(LogRedaction.name(lock.deviceName), privacy: .public)")
                           #if os(iOS)
                           // Send local notification so user knows about the conflict
                           self.sendLockConflictNotification(fileName: itemFilename, lockedBy: lock.deviceName, isSaveAttempt: true)
                           #endif
                           await MainActor.run {
                               completionHandler(nil, [], false, NSError(
                                   domain: NSPOSIXErrorDomain,
                                   code: Int(EBUSY),  // 16 - Device or resource busy
                                   userInfo: [
                                       NSLocalizedDescriptionKey: String(localized: "Cannot save - file is being edited by \(lock.deviceName)"),
                                       NSLocalizedRecoverySuggestionErrorKey: String(localized: "Your changes could not be saved because \(lock.deviceName) is editing this file. Wait for them to finish, or force unlock from the Enter Space app.")
                                   ]
                               ))
                           }
                           return
                       }
                       Self.logger.info("🔒 [Lock] Lock verification passed - we own the lock")
                   } else {
                       // No lock found or network error - proceed anyway, locking is best-effort
                       Self.logger.info("🔒 [Lock] No lock found - proceeding with upload")
                   }
               }
               // Conflict check: is the server's copy still the version this edit was based on?
               // `base` is only what the system's own baseVersion carries (our modTime bytes);
               // a placeholder or template has none, and then there is nothing to compare.
               //
               // On a REPLAY the base is the one journaled when the edit was first
               // tried: what the system passes now may no longer be the version
               // the edit was made on (see getItem).
               let replay = change.replayEntry
               let baseForConflict = replay?.baseModTime ?? FileProviderVersioning.modTime(fromVersion: version.contentVersion)
               let sizeForBase: Int64? = replay?.baseModTime != nil ? replay?.baseSize : {
                   guard let cachedBase, cachedBase.modTime == baseForConflict else { return nil }
                   return cachedBase.size
               }()
               var currentServer: FileProviderVersioning.ServerState?
               if baseForConflict != nil {
                   do {
                       currentServer = try OfflineChangeRecorder.serverState(remote: remote, path: path)
                   } catch {
                       // The service could not be asked what it holds. "Could not
                       // ask" used to read as "nothing there", and the upload then
                       // went ahead with no conflict check: an edit made on the
                       // service in the meantime was overwritten (seen in the
                       // end-to-end suite, in the seconds after a backend came
                       // back). Leave the edit waiting instead.
                       Self.logger.warning("⚔️ [modifyItem] The service could not be asked for its copy; not uploading without a conflict check")
                       completionHandler(nil, [], false, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
                           NSLocalizedDescriptionKey: String(localized: "Upload failed for \(itemFilename)"),
                           NSUnderlyingErrorKey: error]))
                       return
                   }
               }
               OfflineChangeRecorder.trace("modify check \(itemIdentifier.rawValue): base=\(baseForConflict ?? "nil") baseSize=\(sizeForBase ?? -1) server=\(currentServer?.modTime ?? "none")/\(currentServer?.size ?? -1) replay=\(replay != nil)")
               // A REPLAY whose earlier run already got these bytes to the
               // service (and was interrupted before it could say so) would
               // otherwise read its own upload as someone else's edit and keep
               // a pointless conflict copy.
               if replay != nil {
                   let server = currentServer ?? (try? OfflineChangeRecorder.serverState(remote: remote, path: path))
                   let stamped = FileProviderLogic.stampedUploadDate(staged: stagedDate, base: knownModTime?.parseRcloneModTime())
                   if OfflineReplay.modify(localSize: newFileSize, localDates: [stagedDate, stamped], server: server) == .alreadyUploaded, let server {
                       Self.logger.info("📤 [modifyItem] replay: this save is already on the service")
                       FileProviderExtension.cacheItem(identifier: itemIdentifier.rawValue, isDir: false, modTime: server.modTime, size: server.size)
                       FileProviderExtension.rememberLocalDate(contentsDate, for: itemIdentifier.rawValue, version: server.modTime)
                       completionHandler(FileProviderItem(identifier: itemIdentifier, isDirectory: false, modificationDate: server.modTime,
                                                          size: server.size, localContentModificationDate: contentsDate), [], false, nil)
                       return
                   }
               }
               let failOnConflict = options.contains(.failOnConflict)
               var resolution = FileProviderVersioning.resolveModify(base: baseForConflict, baseSize: sizeForBase, server: currentServer, failOnConflict: failOnConflict)
               // The base is the provisional version of an upload whose real
               // version was never read back, and the service's copy is that
               // upload: not a conflict.
               if resolution != .upload,
                  OfflineReplay.isTheUnconfirmedUpload(OfflineChangeJournal.shared.unconfirmedUpload(identifier: itemIdentifier.rawValue, version: baseForConflict),
                                                       server: currentServer) {
                   resolution = .upload
               }
               switch resolution {
               case .upload:
                   break
               case .failUpload:
                   Self.logger.warning("⚔️ [modifyItem] Server changed since base \(LogRedaction.text(baseForConflict ?? ""), privacy: .public) (now \(LogRedaction.text(currentServer?.modTime ?? ""), privacy: .public)); failing the upload on conflict")
                   completionHandler(nil, [], false, NSFileProviderError(.localVersionConflictingWithServer))
                   return
               case .keepBoth:
                   guard let server = currentServer else { break }
                   Self.logger.warning("⚔️ [modifyItem] Server changed since base \(LogRedaction.text(baseForConflict ?? ""), privacy: .public) (now \(LogRedaction.text(server.modTime), privacy: .public)); keeping both")
                   let parts = FileProviderLogic.parentAndLeaf(of: path)
                   let copyName = FileProviderVersioning.conflictCopyName(filename: parts.leaf, deviceName: DeviceIdentifier.shared.deviceName, date: Date())
                   let copyPath = parts.parent.isEmpty ? copyName : "\(parts.parent)/\(copyName)"
                   let conflictSource = Self.uploadSource(for: newContents, after: nil)
                   UploadLedger.recordPending(key: "\(remote)/\(copyPath)", size: newFileSize)
                   RemoteFiles.upload(remote: remote, path: copyPath, source: conflictSource.url, progress: progress, preserveSource: !conflictSource.isCopy) { [domain, itemIdentifier, newFileSize] error in
                       if conflictSource.isCopy { try? FileManager.default.removeItem(at: conflictSource.url) }
                       if let error {
                           UploadLedger.recordFailed(key: "\(remote)/\(copyPath)", size: newFileSize, error: error.localizedDescription)
                           completionHandler(nil, [], false, NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
                               NSLocalizedDescriptionKey: String(localized: "Upload failed for \(itemFilename)"),
                               NSUnderlyingErrorKey: error]))
                           return
                       }
                       // The original reports the server's version: the system fetches it over the local edit,
                       // which now lives on the service under the conflict name.
                       FileProviderExtension.cacheItem(identifier: itemIdentifier.rawValue, isDir: false, modTime: server.modTime, size: max(server.size, 0))
                       let serverItem = FileProviderItem(identifier: itemIdentifier, isDirectory: false, modificationDate: server.modTime, size: max(server.size, 0))
                       change.recordOutcome(.keptBoth, note: String(localized: "This file changed on the service while your edit was waiting. Your edit was uploaded as \(copyName)."))
                       completionHandler(serverItem, [], true, nil)
                       let parent = FileProviderItem(identifier: itemIdentifier, isDirectory: false).parentItemIdentifier
                       if let manager = NSFileProviderManager(for: domain) {
                           Task { try? await manager.signalEnumerator(for: parent) }
                       }
                   }
                   return
               }

               // Note: Versioning is handled automatically by RemoteFiles.upload via --backup-dir
               // No need to manually backup here - that would create duplicate versions

               Self.logger.info("📤 [FPE] modifyItem: About to call RemoteFiles.upload")

               // Now proceed with upload
               let source = Self.uploadSource(for: newContents, after: knownModTime)
               // The date the upload carries (the source may be a stamped copy, removed afterwards).
               let uploadedSourceDate = (try? source.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
               UploadLedger.recordPending(key: itemIdentifier.rawValue, size: newFileSize)
               let uploadStarted = Date()
               RemoteFiles.upload(remote: remote, path: path, source: source.url, progress: progress, preserveSource: !source.isCopy) { [domain, itemIdentifier, newFileSize] error in
               if source.isCopy { try? FileManager.default.removeItem(at: source.url) }
               Self.logger.info("📤 [FPE] modifyItem: RemoteFiles.upload completion called, error = \(LogRedaction.text(String(describing: error)), privacy: .public)")

               // Don't dispatch to DispatchQueue.main — FPE has no active main run loop
               // and main queue dispatch can stall indefinitely, blocking the upload completion
               if let error = error {
                   Self.logger.error("📤 [FPE] modifyItem: Upload failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
                   UploadLedger.recordFailed(key: itemIdentifier.rawValue, size: newFileSize, error: error.localizedDescription)
                   // Return .cannotSynchronize so Files app shows retry option
                   let userInfo: [String: Any] = [
                       NSLocalizedDescriptionKey: String(localized: "Upload failed for \(itemFilename)"),
                       NSLocalizedRecoverySuggestionErrorKey: String(localized: "The file could not be uploaded. Please try again."),
                       NSUnderlyingErrorKey: error
                   ]
                   _ = FPEDomainHealth.make(.cannotSynchronize)
                    let retryableError = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: userInfo)
                   completionHandler(nil, [], false, retryableError)
                   return
               }

               Self.logger.info("📤 [FPE] modifyItem: Upload succeeded, creating updated item")
               // Fetch actual server mod time to avoid version mismatch that causes stuck sync
               var serverModTime = Date().ISO8601Format()
               var serverSize = newFileSize
               do {
                   let info = try DirectRcloneInterface.shared.getFileInfoSync(remote: remote, path: path)
                   if let exists = info["exists"] as? Bool, exists,
                      let modTime = info["modTime"] as? String {
                       serverModTime = modTime
                       Self.logger.info("✅ [modifyItem] Got server modTime: \(LogRedaction.text(modTime), privacy: .public)")
                       // The real version is known: an earlier provisional one is history.
                       OfflineChangeJournal.shared.forget(kind: .unconfirmedUpload, identifier: itemIdentifier.rawValue)
                   } else {
                       // Just uploaded, yet "not there": throws when that is
                       // the service being unreachable (handled below).
                       try DirectRcloneInterface.shared.confirmMissingSync(remote: remote, path: path)
                   }
                   if let sizeNumber = info["size"] as? NSNumber {
                       serverSize = sizeNumber.int64Value
                   }
               } catch {
                   // See createItem: never report "now" as the version of an
                   // upload whose service went away before it could be read.
                   if FileProviderLogic.isRemoteUnreachable(error) {
                       serverModTime = OfflineReplay.provisionalVersion(uploadedDate: uploadedSourceDate)
                       OfflineChangeJournal.shared.noteUnconfirmedUpload(identifier: itemIdentifier.rawValue, provisionalVersion: serverModTime,
                                                                         size: newFileSize, uploadedDate: uploadedSourceDate, started: uploadStarted)
                       Self.logger.warning("⚠️ [modifyItem] Uploaded, but the service became unreachable before its version could be read")
                   }
                   Self.logger.warning("⚠️ [modifyItem] Could not fetch server modTime, using local time: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
               }

               UploadLedger.recordUploaded(
                   key: itemIdentifier.rawValue, size: serverSize, remoteModTime: serverModTime,
                   sha256: UploadLedger.sha256(ofFileAt: newContents))
               FileProviderExtension.cacheItem(identifier: itemIdentifier.rawValue, isDir: false, modTime: serverModTime, size: serverSize)
               FileProviderExtension.rememberLocalDate(contentsDate, for: itemIdentifier.rawValue, version: serverModTime)
               let updatedItem = FileProviderItem(
                   identifier: itemIdentifier,
                   isDirectory: false,
                   modificationDate: serverModTime,
                   size: serverSize,
                   localContentModificationDate: contentsDate
               )

               Self.logger.info("📤 [FPE] modifyItem: Calling completionHandler for save")
               // IMPORTANT: Call completion handler IMMEDIATELY after upload success
               // Don't wait for signalEnumerator which can cause deadlocks
               // Nothing left pending: returning [.contents] here made the system
               // upload the same bytes a second time.
               completionHandler(updatedItem, [], false, nil)
               Self.logger.info("📤 [FPE] modifyItem: completionHandler returned for save")

               // Signal parent enumerator asynchronously (don't block on this)
               let parentIdentifier = FileProviderItem(identifier: itemIdentifier, isDirectory: false).parentItemIdentifier
               if let manager = NSFileProviderManager(for: domain) {
                   Task {
                       do {
                           try await manager.signalEnumerator(for: parentIdentifier)
                           print("📡 Signaled parent enumerator after upload: \(parentIdentifier.rawValue)")
                       } catch {
                           print("⚠️ Failed to signal enumerator after upload: \(error)")
                       }
                   }
               }
           }
           } // Close Task block
       } else if operation == .move {
           // Handle moving to a different folder (possibly cross-remote)
           let moveLog = """
           🔧 Moving item to different parent
           🔧 Old path: \(path)
           🔧 New parent: \(item.parentItemIdentifier.rawValue)
           """
           print(moveLog)
           if let handle = FileHandle(forWritingAtPath: "/tmp/fpe_modify.log") {
               handle.seekToEndOfFile()
               handle.write(("\n" + moveLog).data(using: .utf8)!)
               handle.closeFile()
           }

           // Get source and destination details
           let srcRemote = remote
           let srcPath = path
           // Use string manipulation to avoid URL(fileURLWithPath:) resolving remote paths
           let filename = changedFields.contains(.filename) ? item.filename : FileProviderLogic.parentAndLeaf(of: path).leaf

           // Extract destination remote from parent identifier
           guard let dstRemote = item.parentItemIdentifier.rawValue.remote else {
               print("❌ Failed to extract destination remote from parent identifier")
               completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
               return Progress()
           }

           var dstDirPath = item.parentItemIdentifier.rawValue.path
           if dstDirPath.hasPrefix("/") {
               dstDirPath = String(dstDirPath.dropFirst())
           }
           let dstPath = FileProviderLogic.moveTarget(destinationFolderPath: dstDirPath, name: filename)

           let pathLog = "🔧 Moving: \(srcRemote):/\(srcPath) -> \(dstRemote):/\(dstPath)"
           print(pathLog)
           if let handle = FileHandle(forWritingAtPath: "/tmp/fpe_modify.log") {
               handle.seekToEndOfFile()
               handle.write(("\n" + pathLog).data(using: .utf8)!)
               handle.closeFile()
           }

           // Check if source and destination are the same (no-op move)
           if srcRemote == dstRemote && srcPath == dstPath {
               print("📝 Move is a no-op (src == dst), acknowledging without server call")
               let existingItem = FileProviderItem(identifier: item.itemIdentifier, isDirectory: item.contentType == .folder, modificationDate: baseModTime, size: baseSize, localContentModificationDate: localDate)
               completionHandler(existingItem, [], false, nil)
               return progress
           }

           RemoteFiles.rename(srcRemote: srcRemote, srcPath: srcPath, dstRemote: dstRemote, dstPath: dstPath) { [weak self] error in
               guard let self = self else {
                   completionHandler(nil, [], false, FPEDomainHealth.make(.serverUnreachable))
                   return
               }

               if let error = error {
                   let errLog = "❌ Failed to move item: \(String(describing: error))"
                   print(errLog)

                   // Check if this is a "source not found" error - the move may have already completed
                   if FileProviderLogic.isSourceNotFound(error.localizedDescription) {
                       print("📝 Source not found during move - checking if already moved")
                       let destParent = dstDirPath.isEmpty ? "/" : dstDirPath
                       RemoteFiles.load(remote: dstRemote, path: URL(string: destParent)) { listError, files in
                           if listError == nil, files.contains(where: { $0.name == filename }) {
                               print("✅ Destination file exists - move was already completed, acknowledging")
                               let newItemIdentifier = NSFileProviderItemIdentifier(rawValue: "\(dstRemote)/\(dstPath)")
                               FileProviderExtension.trackRename(from: item.itemIdentifier.rawValue, to: newItemIdentifier.rawValue)
                               Task { completionHandler(await movedItem(newItemIdentifier, remote: dstRemote, path: dstPath), [], false, nil) }
                           } else {
                               print("❌ Destination doesn't exist either - genuine failure")
                               completionHandler(nil, [], false, error)
                           }
                       }
                       return
                   }

                   completionHandler(nil, [], false, error)
                   return
               }

               let successLog = "✅ Move completed successfully on backend"
               print(successLog)

               let newItemIdentifier = NSFileProviderItemIdentifier(rawValue: "\(dstRemote)/\(dstPath)")
               FileProviderExtension.trackRename(from: item.itemIdentifier.rawValue, to: newItemIdentifier.rawValue)
               Task { completionHandler(await movedItem(newItemIdentifier, remote: dstRemote, path: dstPath), [], false, nil) }

               // Signal enumerators asynchronously (don't block on this)
               if let manager = NSFileProviderManager(for: self.domain) {
                   Task {
                       do {
                           let oldParent = FileProviderItem(identifier: item.itemIdentifier, isDirectory: item.contentType == .folder).parentItemIdentifier
                           try await manager.signalEnumerator(for: oldParent)
                           try await manager.signalEnumerator(for: item.parentItemIdentifier)
                       } catch {
                           print("⚠️ Failed to signal enumerator after move: \(error)")
                       }
                   }
               }
           }
       } else {
           // Handle metadata-only changes (contentModificationDate, lastUsedDate, etc.)
           // These don't require any backend operations - just acknowledge the fields
           print("🔧 Metadata-only changes in modifyItem, acknowledging: \(changedFields)")

           // Return empty stillPendingFields to tell the system all changes are handled.
           // Returning changedFields here would tell iOS "I couldn't apply these" causing
           // perpetual retry and "syncing is paused" state.
           if knownModTime != nil, cachedBase != nil {
               let unchanged = FileProviderItem(
                   identifier: item.itemIdentifier,
                   isDirectory: isDirectoryItem,
                   modificationDate: baseModTime,
                   size: baseSize,
                   localContentModificationDate: localDate
               )
               completionHandler(unchanged, [], false, nil)
           } else {
               // Nothing cached (a fresh extension process): ask the server rather
               // than report a size of 0 or a made-up version.
               let identifier = item.itemIdentifier
               Task {
                   let state = await FileProviderExtension.serverState(remote: remote, path: path)
                   let modTime = knownModTime ?? state?.modTime ?? baseModTime
                   let size = state?.size ?? baseSize
                   if state != nil {
                       FileProviderExtension.cacheItem(identifier: identifier.rawValue, isDir: isDirectoryItem, modTime: modTime, size: size)
                   }
                   completionHandler(FileProviderItem(identifier: identifier, isDirectory: isDirectoryItem, modificationDate: modTime, size: size, localContentModificationDate: localDate), [], false, nil)
               }
           }
       }
       return progress
   }

   func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        // A success proves the domain is healthy: clear any pending "Paused" (throttled).
        let reportedHandler = completionHandler
        // Journal bookkeeping for this delete (see OfflineChangeRecorder).
        let change = OfflineChangeContext(kind: .delete)
        let completionHandler: (Error?) -> Void = { [weak self] error in
            if error == nil, let self { FPEDomainHealth.markHealthy(domain: self.domain) }
            change.finished(error: error)
            reportedHandler(error)
        }
       let deleteLog = """
       🗑️ ========== DELETE ITEM CALLED ==========
       🗑️ Item identifier: \(identifier.rawValue)
       🗑️ Options: \(options)
       """
       print(deleteLog)
       Self.logger.info("🗑️ [deleteItem] Item: \(LogRedaction.text(identifier.rawValue), privacy: .public) options: \(LogRedaction.text(String(describing: options)), privacy: .public)")

       if let refusal = Self.lockdownRefusal([identifier.rawValue]) {
           completionHandler(refusal)
           return Progress()
       }

       // Handle items from disabled or unsupported (Filen) remotes
       let potentialRemote = FileProviderLogic.remoteComponent(of: identifier.rawValue)
       if !potentialRemote.isEmpty,
          let blocked = FileProviderLogic.blockedRemote(isEnabled: SharedData.enabledRemotes.contains(potentialRemote), isHidden: false,
                                                        isUnsupported: DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(potentialRemote)) {
           Self.logger.info("🗑️ [deleteItem] \(LogRedaction.text(identifier.rawValue), privacy: .public) is on a \(LogRedaction.text(blocked.rawValue), privacy: .public) remote; evicting without a server delete")
           if blocked == .unsupported {
               print("⚠️ [FPE] Filen remotes are not supported in File Provider Extension. Access this remote from the Enter Space app instead.")
           }
           Task {
               if let manager = NSFileProviderManager(for: self.domain) {
                   try? await manager.evictItem(identifier: identifier)
               }
           }
           // Return success - item shouldn't exist in our system anyway
           completionHandler(nil)
           return Progress()
       }

       // Skip lock files - they shouldn't be deleted through FPE
       let deleteFilename = (identifier.rawValue as NSString).lastPathComponent
       if FileProviderLogic.isInternalFile(deleteFilename) {
           Self.logger.info("🔒 [deleteItem] Skipping lock file: \(LogRedaction.name(deleteFilename), privacy: .public)")
           completionHandler(nil)
           return Progress()
       }

       // A remote's own folder is never deleted on the service: its path is the
       // remote's root, and deleting it purges everything in the remote. The
       // system puts the folder back.
       if FileProviderLogic.isRemoteRoot(identifier.rawValue) {
           Self.logger.warning("🚫 [deleteItem] Refusing to delete the remote folder \(LogRedaction.text(identifier.rawValue), privacy: .public)")
           completionHandler(NSFileProviderError(.deletionRejected))
           return Progress()
       }

       // INSIDE a package: nothing to delete on its own (the package is one unit).
       if FileProviderLogic.isInsidePackage(identifier.rawValue) {
           Self.logger.warning("📦 [deleteItem] Path is INSIDE a bundle: \(LogRedaction.text(identifier.rawValue), privacy: .public)")
           completionHandler(nil)
           return Progress()
       }

       guard let remote = identifier.rawValue.remote else {
           Self.logger.error("❌ [deleteItem] No remote in identifier: \(LogRedaction.text(identifier.rawValue), privacy: .public)")
           completionHandler(FPEDomainHealth.make(.serverUnreachable))
           return Progress()
       }
       var path = identifier.rawValue.path
       if identifier == .rootContainer || identifier == .workingSet || identifier == .trashContainer {
           path = "/"
       }
       print("Delete \(remote):/\(path)")
       Self.logger.info("🗑️ [deleteItem] Deleting \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public)")
       let cachedForDelete = FileProviderExtension.getCachedItem(identifier: identifier.rawValue)
       let deleteBase = FileProviderVersioning.modTime(fromVersion: version.contentVersion)
       let deleteBaseSize: Int64? = cachedForDelete.flatMap { $0.modTime == deleteBase ? $0.size : nil }
       OfflineChangeRecorder.trace("delete \(identifier.rawValue): system base=\(String(data: version.contentVersion, encoding: .utf8) ?? "<binary>") cached=\(cachedForDelete?.modTime ?? "nil")")
       change.track(identifier: identifier.rawValue, isFolder: cachedForDelete?.isDir ?? false,
                    baseModTime: deleteBase, baseSize: deleteBaseSize)
       if OfflineChangeRecorder.failFastIfUnreachable(change, complete: { completionHandler($0) }) { return Progress() }
       let deletePath = path
       func performDelete() {
       RemoteFiles.delete(remote: remote, path: deletePath) { [weak self] error in
           guard let self = self else {
               completionHandler(FPEDomainHealth.make(.serverUnreachable))
               return
           }

           if let error {
               print("Error deleting \(path): \(String(describing: error))")
               Self.logger.error("❌ [deleteItem] Delete failed for \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
               completionHandler(error)
               return
           }
           Self.logger.info("✅ [deleteItem] Deleted \(LogRedaction.text(remote), privacy: .public):/\(LogRedaction.name(path), privacy: .public)")

           // Remove from Spotlight index
           self.deindexItems(withIdentifiers: [identifier])
           completionHandler(nil)

           // Signal parent enumerator asynchronously (don't block on this)
           let parentIdentifier = FileProviderItem(identifier: identifier, isDirectory: false).parentItemIdentifier
           if let manager = NSFileProviderManager(for: self.domain) {
               Task {
                   do {
                       try await manager.signalEnumerator(for: parentIdentifier)
                       print("📡 Signaled parent enumerator after delete: \(parentIdentifier.rawValue)")
                   } catch {
                       print("⚠️ Failed to signal enumerator after delete: \(error)")
                   }
               }
           }
       }
       }

       // A REPLAY (this delete failed before and is being run again): what is
       // on the service now may not be what was deleted here. A file that
       // changed, or a folder that gained or changed something, is kept: the
       // delete is refused and the system puts the item back.
       //
       // A delete that was REFUSED that way can come again: the system re-sends
       // it with the same stale base (seen in the end-to-end suite), and that
       // one must be refused too. A delete the user makes afterwards carries
       // the version they were shown when the item came back, and goes through.
       let replay = change.replayEntry
       let refusedBefore: OfflineChange? = replay == nil
           ? OfflineChangeJournal.shared.entry(kind: .delete, identifier: identifier.rawValue).flatMap { $0.state == .refused ? $0 : nil }
           : nil
       //
       // A first attempt gets the same check whenever the remote has not
       // answered lately (see OfflineChangeRecorder.mustAskFirst), judged
       // against the version the system passed.
       let firstAttempt = OfflineChange(id: "", kind: .delete, identifier: identifier.rawValue, targetIdentifier: nil,
                                        isFolder: cachedForDelete?.isDir ?? false, baseModTime: deleteBase, baseSize: deleteBaseSize,
                                        size: nil, firstAttempt: Date(), lastAttempt: Date(), attempts: 1, lastError: nil,
                                        state: .pending, note: nil, resolvedAt: nil, uploadedDate: nil)
       let recorded = replay ?? refusedBefore
       guard recorded != nil || OfflineChangeRecorder.mustAskFirst(change, replay: false) else {
           performDelete()
           return Progress()
       }
       let checked = recorded ?? firstAttempt
       let domain = self.domain
       Task.detached(priority: .userInitiated) {
           // A re-sent delete carries the base the refused one had: judge it
           // against what was journaled then (its size included; the cache has
           // since been told about the service's copy).
           let decision = await Self.replayedDeleteDecision(checked, journaledBase: replay != nil || deleteBase == checked.baseModTime,
                                                           contentsChecked: recorded != nil,
                                                           identifier: identifier.rawValue,
                                                           remote: remote, path: deletePath, base: deleteBase, baseSize: deleteBaseSize)
           switch decision {
           case .delete:
               // Carried out after all: the earlier refusal is no longer the story.
               if refusedBefore != nil { OfflineChangeJournal.shared.forget(kind: .delete, identifier: identifier.rawValue) }
               performDelete()
           case .alreadyGone:
               completionHandler(nil)
           case .cannotAsk:
               completionHandler(OfflineChangeRecorder.cannotAskError())
           case .refuse(let reason):
               Self.logger.warning("⚔️ [deleteItem] replay refused for \(LogRedaction.text(identifier.rawValue), privacy: .public): \(LogRedaction.text(reason), privacy: .public)")
               if replay != nil { change.recordOutcome(.refused, note: String(localized: "Not deleted: \(reason).")) }
               // The item comes back: describe it as the service has it now.
               if !checked.isFolder, let server = try? OfflineChangeRecorder.serverState(remote: remote, path: deletePath) {
                   FileProviderExtension.cacheItem(identifier: identifier.rawValue, isDir: false, modTime: server.modTime, size: server.size)
               }
               completionHandler(NSFileProviderError(.deletionRejected))
               let parent = FileProviderItem(identifier: identifier, isDirectory: false).parentItemIdentifier
               try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: parent)
           }
       }
       return Progress()
   }
    
   func moveItem(from sourceIdentifier: NSFileProviderItemIdentifier, to destinationIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping (Error?) -> Void) -> Progress {
       let moveLog = """
       🔄 ========== MOVE ITEM CALLED ==========
       🔄 Source identifier: \(sourceIdentifier.rawValue)
       🔄 Destination identifier: \(destinationIdentifier.rawValue)
       """
       print(moveLog)
       if let handle = FileHandle(forWritingAtPath: "/tmp/fpe_modify.log") {
           handle.seekToEndOfFile()
           handle.write(("\n" + moveLog).data(using: .utf8)!)
           handle.closeFile()
       }

       var srcPath = sourceIdentifier.rawValue.path
       guard let srcRemote = sourceIdentifier.rawValue.remote else {
           print("❌ Failed to get source remote from identifier")
           completionHandler(FPEDomainHealth.make(.serverUnreachable))
           return Progress()
       }
       if sourceIdentifier == .rootContainer || sourceIdentifier == .workingSet || sourceIdentifier == .trashContainer {
           srcPath = "/"
       }

       guard let dstRemote = destinationIdentifier.rawValue.remote else {
           print("❌ Failed to get destination remote from identifier")
           completionHandler(FPEDomainHealth.make(.serverUnreachable))
           return Progress()
       }

       // Get the filename from the source - use string manipulation to avoid URL resolution issues
       let srcPathComponents = srcPath.split(separator: "/").map(String.init)
       let filename = srcPathComponents.last ?? srcPath

       // Get the destination directory path (this is where the file is being moved to)
       var dstDirPath = destinationIdentifier.rawValue.path
       if destinationIdentifier == .rootContainer || destinationIdentifier == .workingSet || destinationIdentifier == .trashContainer {
           dstDirPath = "/"
       }

       // Remove leading slash for consistency with rclone
       if dstDirPath.hasPrefix("/") {
           dstDirPath = String(dstDirPath.dropFirst())
       }

       // Construct the full destination path (directory + filename)
       let dstPath: String
       if dstDirPath.isEmpty {
           dstPath = filename
       } else {
           dstPath = dstDirPath + "/" + filename
       }

       print("🔄 Source: \(srcRemote):/\(srcPath)")
       print("🔄 Destination: \(dstRemote):/\(dstPath)")
       print("🔄 Is cross-remote move: \(srcRemote != dstRemote)")

       print("🔄 Calling RemoteFiles.rename...")
       RemoteFiles.rename(srcRemote: srcRemote, srcPath: srcPath, dstRemote: dstRemote, dstPath: dstPath) { [weak self] error in
           guard let self = self else {
               completionHandler(FPEDomainHealth.make(.serverUnreachable))
               return
           }

           if error != nil {
               print("Error moving \(srcPath) to \(dstPath): \(String(describing: error))")
               completionHandler(error)
               return
           }

           completionHandler(nil)

           // Signal both source and destination parent enumerators asynchronously
           let sourceParent = FileProviderItem(identifier: sourceIdentifier, isDirectory: false).parentItemIdentifier
           let destParent = destinationIdentifier
           if let manager = NSFileProviderManager(for: self.domain) {
               Task {
                   do {
                       try await manager.signalEnumerator(for: sourceParent)
                       if sourceParent != destParent {
                           try await manager.signalEnumerator(for: destParent)
                       }
                   } catch {
                       print("⚠️ Failed to signal enumerator after move: \(error)")
                   }
               }
           }
       }
       return Progress()
   }
    
    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        // Block File Provider access when user has no active subscription.
        // The extension runs as a separate process and can't do async StoreKit checks,
        // so we rely on the flag synced via app group by SubscriptionManager.
        let defaults = SharedData.defaultsGroup
        let flag = defaults?.object(forKey: "EnterSpace_SubscriptionActive") as? Bool
        let lastActiveStamp = defaults?.object(forKey: FileProviderLogic.subscriptionLastActiveKey) as? Double
        let lastActive = lastActiveStamp.map { Date(timeIntervalSince1970: $0) }
        if !FileProviderLogic.subscriptionGateAllows(flag: flag, lastActive: lastActive, now: Date()) {
            // Recorded so the next diagnostics pull says WHY: flag value and how long
            // ago the app last confirmed access. No secrets.
            let ago = lastActive.map { Int(Date().timeIntervalSince($0)) }
            defaults?.set("flag=\(flag.map { "\($0)" } ?? "absent") lastActiveSecondsAgo=\(ago.map { "\($0)" } ?? "never") at \(ISO8601DateFormatter().string(from: Date()))", forKey: "fpeSubscriptionGateLast")
            Self.logger.warning("🔒 File Provider blocked — no active subscription")
            throw FPEDomainHealth.make(.notAuthenticated, "enumerator.subscriptionGate")
        }

        return FileProviderEnumerator(enumeratedItemIdentifier: containerItemIdentifier, domain: self.domain, extensionInstance: self, openedByUser: request.isFileViewerRequest,
                                      askedBySystem: request.isSystemRequest)
    }


    
    /// Logger for eviction tracking (with public privacy for debugging)
    private static let evictLogger = OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE-Evict")

    func evictItem(identifier: NSFileProviderItemIdentifier, completionHandler: @escaping (Error?) -> Void) -> Progress {
        Self.evictLogger.info("🗑️ evictItem called for: \(LogRedaction.text(identifier.rawValue), privacy: .public)")

        // Check if we had this file locked
        let wasLocked = lockedFilesLock.withLock {
            lockedFileIdentifiers.remove(identifier.rawValue) != nil
        }
        Self.evictLogger.info("🗑️ wasLocked: \(LogRedaction.text(wasLocked), privacy: .public)")

        // Parse the identifier to get remote and path
        guard let (remote, path) = FileProviderLogic.splitIdentifier(identifier.rawValue) else {
            Self.evictLogger.info("🗑️ Could not parse identifier, completing")
            completionHandler(nil)
            return Progress()
        }
        Self.evictLogger.info("🗑️ Parsed remote=\(LogRedaction.text(remote), privacy: .public), path=\(LogRedaction.name(path), privacy: .public)")

        guard !path.isEmpty else {
            Self.evictLogger.info("🗑️ Path is empty, completing")
            completionHandler(nil)
            return Progress()
        }

        // Release lock - use DispatchQueue to ensure it runs
        DispatchQueue.global(qos: .userInitiated).async {
            Self.evictLogger.info("🗑️ Starting lock release for \(LogRedaction.name(path), privacy: .public)")
            let semaphore = DispatchSemaphore(value: 0)

            Task {
                await FileLockManager.shared.releaseLock(remote: remote, path: path)
                Self.evictLogger.info("🔓 Lock released for \(LogRedaction.name(path), privacy: .public)")
                semaphore.signal()
            }

            // Wait up to 10 seconds for lock release
            let result = semaphore.wait(timeout: .now() + 10)
            if result == .timedOut {
                Self.evictLogger.warning("⚠️ Lock release timed out for \(LogRedaction.name(path), privacy: .public)")
            }

            Self.evictLogger.info("🗑️ Calling completion handler")
            completionHandler(nil)
        }

        return Progress()
    }

    /// Release all locks when extension is invalidated
    private func releaseAllLocks() {
        let lockedFiles = lockedFilesLock.withLock { Array(lockedFileIdentifiers) }
        for identifier in lockedFiles {
            if let (remote, path) = FileProviderLogic.splitIdentifier(identifier) {
                Task {
                    await FileLockManager.shared.releaseLock(remote: remote, path: path)
                }
            }
        }
        lockedFilesLock.withLock {
            lockedFileIdentifiers.removeAll()
        }
        print("🔓 [FPE] Released all locks on invalidate")
    }

    /// Send a local notification when a file is locked by another device
    /// This is primarily for iOS where we can't block operations but want to inform the user
    private func sendLockConflictNotification(fileName: String, lockedBy deviceName: String, isSaveAttempt: Bool = false) {
        let content = UNMutableNotificationContent()

        if isSaveAttempt {
            content.title = String(localized: "Cannot Save File")
            content.body = String(localized: "\"\(fileName)\" is being edited by \(deviceName). Your changes may not be saved.")
        } else {
            content.title = String(localized: "File Locked")
            content.body = String(localized: "\"\(fileName)\" is being edited by \(deviceName). You're viewing a read-only copy.")
        }

        content.sound = .default

        // Use a unique identifier based on file to avoid duplicate notifications
        let identifier = "lock-conflict-\(fileName.hashValue)"

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil  // Deliver immediately
        )

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                Self.logger.error("❌ Failed to send lock notification: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            } else {
                Self.logger.info("📢 Sent lock conflict notification for \(LogRedaction.name(fileName), privacy: .public)")
            }
        }
    }

    // MARK: - Materialized Items Change Tracking

    /// Logger for materialized items tracking (with public privacy for debugging)
    private static let materializeLogger = OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FPE-Materialize")

    /// Called by the system when the set of materialized (downloaded) items changes
    /// This is our opportunity to release locks for files that were evicted/dematerialized
    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        Self.materializeLogger.info("📦 materializedItemsDidChange called")

        // Only process if we have locked files to check
        let currentLockedFiles = lockedFilesLock.withLock { Set(lockedFileIdentifiers) }
        guard !currentLockedFiles.isEmpty else {
            Self.materializeLogger.info("📦 No locked files to check, completing")
            completionHandler()
            return
        }

        Self.materializeLogger.info("📦 Checking \(LogRedaction.text(currentLockedFiles.count), privacy: .public) locked files against materialized items")

        Task {
            guard let manager = NSFileProviderManager(for: self.domain) else {
                Self.materializeLogger.error("📦 Could not get manager, completing")
                completionHandler()
                return
            }

            // Get the enumerator for materialized items
            let enumerator = manager.enumeratorForMaterializedItems()

            // Use continuation to properly wait for enumeration to complete
            let materializedIdentifiers: Set<String> = await withCheckedContinuation { continuation in
                var identifiers = Set<String>()
                let observer = MaterializedItemsObserver(
                    onItems: { items in
                        for item in items {
                            identifiers.insert(item.itemIdentifier.rawValue)
                        }
                    },
                    onComplete: {
                        continuation.resume(returning: identifiers)
                    }
                )

                enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage.initialPageSortedByDate as NSFileProviderPage)
            }

            Self.materializeLogger.info("📦 Found \(LogRedaction.text(materializedIdentifiers.count), privacy: .public) materialized items")

            // Find locked files that are no longer materialized (evicted)
            let evictedFiles = currentLockedFiles.subtracting(materializedIdentifiers)

            if !evictedFiles.isEmpty {
                Self.materializeLogger.info("📦 Found \(LogRedaction.text(evictedFiles.count), privacy: .public) evicted files with locks to release")

                for identifier in evictedFiles {
                    guard let (remote, path) = FileProviderLogic.splitIdentifier(identifier), !path.isEmpty else { continue }

                    Self.materializeLogger.info("🔓 Releasing lock for evicted file: \(LogRedaction.text(identifier), privacy: .public)")
                    await FileLockManager.shared.releaseLock(remote: remote, path: path)

                    // Remove from our tracking set
                    self.lockedFilesLock.withLock {
                        _ = self.lockedFileIdentifiers.remove(identifier)
                    }
                }

                Self.materializeLogger.info("📦 Released \(LogRedaction.text(evictedFiles.count), privacy: .public) locks for evicted files")
            } else {
                Self.materializeLogger.info("📦 All locked files are still materialized")
            }

            completionHandler()
        }
    }

    func importDocument(at fileURL: URL, toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        print("Import document from \(fileURL) to \(parentItemIdentifier.rawValue)")
        
        var prefix = ""
        if parentItemIdentifier != .rootContainer && parentItemIdentifier != .workingSet && parentItemIdentifier != .trashContainer {
            prefix = parentItemIdentifier.rawValue + "/"
        }
        
        let filename = fileURL.lastPathComponent
        var path = prefix + filename
        guard let remote = path.remote else {
            completionHandler(nil, NSFileProviderError(.noSuchItem))
            return Progress()
        }
        path = path.path
        
        print("Importing file \(remote):/\(path)")
        let progress = Progress()

        RemoteFiles.upload(remote: remote, path: path, source: fileURL, progress: progress) { error in
            if error != nil {
                print("Error importing file \(String(describing: error))")
                completionHandler(nil, error)
                return
            }
            let item = FileProviderItem(
                identifier: NSFileProviderItemIdentifier(rawValue: "\(remote)/\(path)"),
                isDirectory: false,
                modificationDate: Date().ISO8601Format(),
                size: Int64(fileURL.fileSize())
            )

            completionHandler(item, nil)
        }
        
        return progress
    }

    // MARK: - Spotlight Search Support (Disabled for Memory Efficiency)

    /// Returns supported service sources for the extension
    /// Spotlight indexing disabled to reduce memory overhead during enumeration
    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier, completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        // Return nil to indicate we don't support Spotlight indexing
        // This prevents macOS from automatically indexing items and saves memory
        completionHandler(nil, nil)
        return Progress()
    }

    /// Index file metadata for Spotlight search
    /// NOTE: Currently disabled by default - see FileProviderEnumerator.swift to enable
    func indexItems(_ items: [NSFileProviderItem]) {
        let searchableItems = items.compactMap { item -> CSSearchableItem? in
            return createSearchableItem(from: item)
        }

        guard !searchableItems.isEmpty else { return }

        CSSearchableIndex.default().indexSearchableItems(searchableItems) { error in
            if let error = error {
                print("Error indexing items for Spotlight: \(error)")
            } else {
                print("Successfully indexed \(searchableItems.count) items for Spotlight")
            }
        }
    }

    /// Create a searchable item from a File Provider item
    private func createSearchableItem(from item: NSFileProviderItem) -> CSSearchableItem? {
        let attributeSet = CSSearchableItemAttributeSet(contentType: item.contentType ?? .data)

        // Set basic attributes
        attributeSet.title = item.filename
        attributeSet.displayName = item.filename
        attributeSet.contentDescription = "File Provider item: \(item.filename)"
        attributeSet.contentModificationDate = item.contentModificationDate as? Date
        attributeSet.contentCreationDate = item.creationDate as? Date

        // Set file size
        if let size = item.documentSize as? Int {
            attributeSet.fileSize = NSNumber(value: size)
        }

        // Set the path for better searchability
        let pathComponents = item.itemIdentifier.rawValue.components(separatedBy: "/")
        if pathComponents.count > 1 {
            // Extract remote and path
            let remote = pathComponents[0]
            let path = pathComponents.dropFirst().joined(separator: "/")
            attributeSet.path = "/\(remote)/\(path)"

            // Add keywords for better search matching
            var keywords = [item.filename, remote]
            // Add path components as keywords
            keywords.append(contentsOf: pathComponents.filter { !$0.isEmpty })
            attributeSet.keywords = keywords
        }

        // Set domain identifier for File Provider integration
        attributeSet.domainIdentifier = domain.identifier.rawValue

        // For File Provider items, use the File Provider-specific search scope
        attributeSet.identifier = item.itemIdentifier.rawValue

        // Create the searchable item with File Provider domain
        let searchableItem = CSSearchableItem(
            uniqueIdentifier: item.itemIdentifier.rawValue,
            domainIdentifier: "NSFileProviderDomainIdentifier.\(domain.identifier.rawValue)",
            attributeSet: attributeSet
        )

        print("📑 Indexing item for Spotlight: \(item.filename) with ID: \(item.itemIdentifier.rawValue)")

        return searchableItem
    }

    /// Remove items from Spotlight index
    func deindexItems(withIdentifiers identifiers: [NSFileProviderItemIdentifier]) {
        let identifierStrings = identifiers.map { $0.rawValue }

        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifierStrings) { error in
            if let error = error {
                print("Error removing items from Spotlight index: \(error)")
            } else {
                print("Successfully removed \(identifierStrings.count) items from Spotlight index")
            }
        }
    }

}

// MARK: - Materialized Items Observer

/// Helper class to observe enumerated materialized items
private class MaterializedItemsObserver: NSObject, NSFileProviderEnumerationObserver {
    private let onItems: ([NSFileProviderItem]) -> Void
    private let onComplete: () -> Void
    private var allItems: [NSFileProviderItem] = []
    private var hasCompleted = false

    init(onItems: @escaping ([NSFileProviderItem]) -> Void, onComplete: @escaping () -> Void) {
        self.onItems = onItems
        self.onComplete = onComplete
        super.init()
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        allItems.append(contentsOf: updatedItems)
        // Call onItems incrementally so we capture items as they come
        onItems(updatedItems)
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        guard !hasCompleted else { return }
        hasCompleted = true
        onComplete()
    }

    func finishEnumeratingWithError(_ error: Error) {
        guard !hasCompleted else { return }
        hasCompleted = true
        NSLog("📦 [MaterializedItemsObserver] Error enumerating: %@", error.localizedDescription)
        onComplete()
    }
}

// MARK: - Packages

// A package (.rtfd, a folder-form .pages, …) is a folder on disk and on the
// service, but the system shows it as one document: createItem/modifyItem hand
// over the whole folder, and fetchContents must return one. The single-file
// transfer calls can't take a folder, so these walk the tree.
extension FileProviderExtension {
    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func remoteURL(_ path: String) -> URL? {
        URL(string: path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }

    private static func mkdirAsync(remote: String, path: String) async throws {
        guard let url = remoteURL(path) else { throw NSFileProviderError(.noSuchItem) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            RemoteFiles.mkdir(remote: remote, path: url) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
    }

    /// Every entry below `path`, relative to it. Folders come before their contents.
    private static func listTree(remote: String, path: String, limit: Int = .max) async throws -> [(relative: String, isDir: Bool, size: Int64, modTime: String)] {
        var result: [(relative: String, isDir: Bool, size: Int64, modTime: String)] = []
        var pending = [""]
        while let relative = pending.popLast() {
            let full = relative.isEmpty ? path : "\(path)/\(relative)"
            let files: [RemoteFile] = try await withCheckedThrowingContinuation { c in
                RemoteFiles.load(remote: remote, path: remoteURL(full)) { error, files in
                    if let error { c.resume(throwing: error) } else { c.resume(returning: files) }
                }
            }
            for file in files where !file.name.isEmpty {
                let child = relative.isEmpty ? file.name : "\(relative)/\(file.name)"
                result.append((child, file.isDir, file.size, file.modTime))
                if file.isDir { pending.append(child) }
                if result.count >= limit { return result }
            }
        }
        return result
    }

    /// Makes remote:path an exact copy of the local package folder.
    /// Returns the package's total size in bytes.
    static func uploadPackage(from local: URL, remote: String, path: String, progress: Progress) async throws -> Int64 {
        let fm = FileManager.default
        var dirs: [String] = []
        var files: [(relative: String, size: Int64)] = []
        for relative in try fm.subpathsOfDirectory(atPath: local.path).sorted() {
            let url = local.appendingPathComponent(relative)
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
            if values.isSymbolicLink == true { continue }
            if values.isDirectory == true { dirs.append(relative) } else { files.append((relative, Int64(values.fileSize ?? 0))) }
        }
        let total = files.reduce(0) { $0 + $1.size }
        progress.totalUnitCount = max(total, 1)
        progress.completedUnitCount = 0
        logger.info("📦 [package] upload \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(files.count), privacy: .public) files, \(LogRedaction.text(dirs.count), privacy: .public) folders, \(LogRedaction.text(total), privacy: .public) bytes")

        try await mkdirAsync(remote: remote, path: path)
        for dir in dirs { try await mkdirAsync(remote: remote, path: "\(path)/\(dir)") }

        var done: Int64 = 0
        for file in files {
            let fileProgress = Progress()
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                RemoteFiles.upload(remote: remote, path: "\(path)/\(file.relative)", source: local.appendingPathComponent(file.relative), progress: fileProgress, preserveSource: true) { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
            done += file.size
            progress.completedUnitCount = done
        }

        // Drop what the package no longer contains (a removed attachment, say).
        let remoteTree = try await listTree(remote: remote, path: path).map { (relative: $0.relative, isDir: $0.isDir) }
        for stale in FileProviderLogic.stalePackageEntries(localRelativePaths: dirs + files.map(\.relative), remote: remoteTree) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                RemoteFiles.delete(remote: remote, path: "\(path)/\(stale)") { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
        }
        return total
    }

    /// Downloads remote:path into a new local folder at `destination`.
    static func downloadPackage(remote: String, path: String, to destination: URL, progress: Progress) async throws -> Int64 {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let entries = try await listTree(remote: remote, path: path)
        let total = entries.filter { !$0.isDir }.reduce(0) { $0 + max($1.size, 0) }
        progress.totalUnitCount = max(total, 1)
        progress.completedUnitCount = 0
        logger.info("📦 [package] download \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(entries.count), privacy: .public) entries, \(LogRedaction.text(total), privacy: .public) bytes")

        for entry in entries where entry.isDir {
            try fm.createDirectory(at: destination.appendingPathComponent(entry.relative), withIntermediateDirectories: true)
        }
        var done: Int64 = 0
        for entry in entries where !entry.isDir {
            guard let url = remoteURL("\(path)/\(entry.relative)") else { throw NSFileProviderError(.noSuchItem) }
            let fileProgress = Progress()
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                RemoteFiles.download(remote: remote, path: url, destination: destination.appendingPathComponent(entry.relative), progress: fileProgress) { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
            done += max(entry.size, 0)
            progress.completedUnitCount = done
        }
        return total
    }

    /// A package's version: the newest modTime among the files directly inside it.
    /// Services don't move a folder's own modTime when a file inside changes, so
    /// the folder's date can't tell one save from the next; the files' dates can.
    static func packageVersion(remote: String, path: String) async -> String? {
        let files: [RemoteFile] = await withCheckedContinuation { c in
            RemoteFiles.load(remote: remote, path: remoteURL(path)) { _, files in c.resume(returning: files) }
        }
        return FileProviderLogic.packageVersion(path: path, listing: files.map {
            FileProviderLogic.ListedEntry(name: $0.name, path: $0.path, isDir: $0.isDir, modTime: $0.modTime)
        })
    }
}

/// FIFO concurrency limit for async work.
actor AsyncLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}

extension FileProviderExtension {
    /// Folders larger than this are not checked for changes before a replayed delete.
    static let replayDeleteTreeLimit = 20_000

    /// What a replayed delete should do, given the service as it is now. A
    /// service that cannot be asked answers `.delete`: the delete then fails
    /// the way it did before and stays pending.
    ///
    /// `contentsChecked` is false for a first attempt on a folder: it only has
    /// to be established that the service can be reached (nothing has had time
    /// to change), not what the folder holds.
    static func replayedDeleteDecision(_ replay: OfflineChange, journaledBase: Bool, contentsChecked: Bool = true,
                                       identifier: String, remote: String, path: String,
                                       base: String?, baseSize: Int64?) async -> OfflineReplay.Delete {
        let isFolder = replay.isFolder || getCachedItem(identifier: identifier)?.isDir == true
        if !isFolder {
            let server: FileProviderVersioning.ServerState?
            do { server = try OfflineChangeRecorder.serverState(remote: remote, path: path) } catch { return .cannotAsk }
            // The journaled base, not the one passed now (see getItem).
            let journaled = journaledBase && replay.baseModTime != nil
            let usedBase = journaled ? replay.baseModTime : base
            let record = OfflineChangeJournal.shared.unconfirmedUpload(identifier: identifier, version: usedBase)
            OfflineChangeRecorder.trace("delete check \(identifier): base=\(usedBase ?? "nil") server=\(server?.modTime ?? "none")/\(server?.size ?? -1) record=\(record.map { "size \($0.size ?? -1) window \($0.firstAttempt)…\($0.lastAttempt) date \(String(describing: $0.uploadedDate))" } ?? "none") any=\(OfflineChangeJournal.shared.entry(kind: .unconfirmedUpload, identifier: identifier)?.baseModTime ?? "none")")
            // The base is the provisional version of an upload whose real version
            // was never read back, and the service's copy is that upload: unchanged.
            if OfflineReplay.isTheUnconfirmedUpload(OfflineChangeJournal.shared.unconfirmedUpload(identifier: identifier, version: usedBase), server: server) {
                return .delete
            }
            return OfflineReplay.deleteFile(base: usedBase, baseSize: journaled ? replay.baseSize : baseSize, server: server)
        }
        if !contentsChecked {
            do { _ = try OfflineChangeRecorder.serverState(remote: remote, path: path) } catch { return .cannotAsk }
            return .delete
        }
        let tree: [(relative: String, isDir: Bool, size: Int64, modTime: String)]
        do {
            tree = try await listTree(remote: remote, path: path, limit: replayDeleteTreeLimit + 1)
        } catch {
            // "No such folder" is an answer; anything else is no answer at all.
            let ns = error as NSError
            let gone = ns.domain == NSFileProviderErrorDomain && ns.code == NSFileProviderError.Code.noSuchItem.rawValue
                && !FileProviderLogic.isRemoteUnreachable(error)
            return gone ? .alreadyGone : .cannotAsk
        }
        return OfflineReplay.deleteFolder(firstAttempt: replay.firstAttempt,
                                          // Not the folder's stored listing: files created here since it
                                          // was listed are not in it, and would read as added on the service.
                                          knownChildren: nil,
                                          tree: tree.map { (relative: $0.relative, isDir: $0.isDir, modTime: $0.modTime) },
                                          truncated: tree.count > replayDeleteTreeLimit)
    }
}

extension FileProviderExtension {
    /// Native downloads allowed to run at once inside the extension (iOS).
    static let downloadLimiter = AsyncLimiter(limit: 2)
}
