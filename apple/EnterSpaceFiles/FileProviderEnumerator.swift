//
//  FileProviderEnumerator.swift
//  Enter SpaceFiles
//
//  Created by Blaine Miller on 5/21/25.
//

import os.log
import FileProvider

// Thread-safe state for streaming enumeration
actor EnumerationState {
    private var complete = false
    private var error: Error?
    private var batchCount = 0

    func markComplete() {
        complete = true
    }

    func setError(_ error: Error) {
        self.error = error
        complete = true
    }

    func isComplete() -> Bool {
        return complete
    }

    func getError() -> Error? {
        return error
    }

    func incrementBatchCount() -> Int {
        batchCount += 1
        return batchCount
    }

    func getBatchCount() -> Int {
        return batchCount
    }
}

class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private weak var extensionInstance: FileProviderExtension?
    /// Listed because someone opened it in the Finder/Files, not by the system.
    private let openedByUser: Bool
    /// Asked for by the sync system itself.
    private let askedBySystem: Bool

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier, domain: NSFileProviderDomain, extensionInstance: FileProviderExtension, openedByUser: Bool = false, askedBySystem: Bool = true) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.extensionInstance = extensionInstance
        self.openedByUser = openedByUser
        self.askedBySystem = askedBySystem
        super.init()
    }

    func invalidate() {
    }

    private static let offlineLogger = os.Logger(subsystem: "com.blainemiller.ReSpace.FPE", category: "OfflineServing")

    /// Hard cap on the number of items handed to a single enumeration page.
    /// The File Provider framework keeps an internal counter of items passed to
    /// `didEnumerate(_:)` between `finishEnumerating(upTo:)` calls and aborts the
    /// extension with `__FILEPROVIDER_OBSERVER_TOO_MANY_ITEMS__` once a page grows
    /// too large. Large remote folders (thousands of entries) used to stream every
    /// item in a single un-paginated page and crash here, so we now break the
    /// listing into pages of this size and let the system pull the next page.
    /// Kept well under the framework's limit with margin to spare.
    private static let maxItemsPerPage = 5_000

    /// Decode a continuation page back into the item offset it represents.
    /// System sentinel pages (`initialPageSortedByName` / `...ByDate`) and anything
    /// we didn't mint ourselves decode to 0 — i.e. start from the top.
    private func pageOffset(_ page: NSFileProviderPage) -> Int {
        FileProviderLogic.pageOffset(page.rawValue)
    }

    /// Mint a continuation page that points at `offset` items into the listing.
    private func pageToken(_ offset: Int) -> NSFileProviderPage {
        NSFileProviderPage(FileProviderLogic.pageToken(offset: offset))
    }

    /// Signal that any previous errors are resolved.
    /// Must be called on ALL successful enumeration paths (including early exits)
    /// to prevent the persistent "Syncing is Paused" state in Files app.
    private func signalSyncHealthy() {
        guard let ext = self.extensionInstance else { return }
        FPEDomainHealth.markHealthy(domain: ext.domain, minInterval: 30)
    }

    private func performAsyncEnumeration(remote: String, path: String, observer: NSFileProviderEnumerationObserver, startOffset: Int) async {
        let currentPath = enumeratedItemIdentifier.rawValue

        // A listing can arrive in the first instant of a freshly launched
        // extension, before its config has loaded. It then failed ("didn't find
        // section in config file"), was reported as .notAuthenticated, and the
        // system paused the whole domain and relaunched the extension — killing
        // every download in flight ("Couldn't communicate with a helper
        // application"), over and over.
        await extensionInstance?.waitForConfigReady()

        // A folder the Keep Offline mirrors can answer for: the remote gets a
        // few seconds to start answering, then the mirrors answer instead. An
        // unreachable remote otherwise holds the folder for minutes (rclone
        // retries) before it fails. Whichever side speaks first owns the
        // listing; see OfflineRaceObserver.
        let systemObserver = observer
        // This remote did not answer moments ago: don't queue up behind it.
        if OfflineServing.isSuspect(remote),
           serveOffline(remote: remote, path: path, observer: systemObserver, startOffset: startOffset) {
            return
        }
        if OfflineServing.isUnreachable(remote) {
            systemObserver.finishEnumeratingWithError(FileProviderLogic.transientItemError(underlying: nil))
            return
        }
        var race: OfflineRaceObserver?
        if OfflineServing.folderEntries(container: currentPath, remote: remote, path: path) != nil {
            let racing = OfflineRaceObserver(real: systemObserver)
            race = racing
            OfflineServing.afterGrace { [self] in
                guard racing.claim(.offline) else { return }
                OfflineServing.noteSlow(remote)
                if !self.serveOffline(remote: remote, path: path, observer: systemObserver, startOffset: startOffset) {
                    systemObserver.finishEnumeratingWithError(FileProviderLogic.transientItemError(underlying: nil))
                }
            }
        }
        let listingObserver: NSFileProviderEnumerationObserver = race ?? systemObserver

        do {
            try await self.performEnumerationWithRetries(remote: remote, path: path, observer: listingObserver, startOffset: startOffset)
            OfflineChangeRecorder.remoteAnswered(remote)
            if let defaults = SharedData.defaultsGroup,
               var failures = defaults.dictionary(forKey: FPEDomainHealth.authFailuresKey) as? [String: String],
               failures[remote] != nil {
                failures[remote] = nil
                defaults.set(failures, forKey: FPEDomainHealth.authFailuresKey)
            }
        } catch {
            // The mirrors already answered while the remote was failing.
            if let race, !race.claim(.remote) {
                if FileProviderLogic.isRemoteUnreachable(error) { OfflineServing.noteUnreachable(remote) }
                return
            }
            let unreachable = FileProviderLogic.isRemoteUnreachable(error)
            if unreachable { OfflineServing.noteUnreachable(remote) }
            let said = ((error as NSError).userInfo[FileProviderLogic.rcloneErrorTextKey] as? String) ?? String(describing: error)
            Self.offlineLogger.notice("listing failed (unreachable: \(LogRedaction.text(unreachable), privacy: .public)): \(LogRedaction.text(String(said.prefix(200))), privacy: .public)")
            // The remote could not be reached: a folder kept offline (or leading
            // to one) is served from the Keep Offline mirrors instead.
            if FileProviderLogic.isRemoteUnreachable(error),
               serveOffline(remote: remote, path: path, observer: systemObserver, startOffset: startOffset) {
                return
            }
            print("❌ FP: Enumeration failed for \(remote):\(path) after all retries")
            print("❌ FP: Error details: \(error)")
            if let nsError = error as NSError? {
                print("❌ FP: Domain: \(nsError.domain), Code: \(nsError.code)")
            }

            SharedData.pendingCrashedPath = currentPath

            // Check ALL string representations of the error — localizedDescription
            // may not contain the underlying rclone error text.
            let nsError = error as NSError
            let nsErrorDescription = nsError.userInfo[NSLocalizedDescriptionKey] as? String ?? ""
            let underlyingDescription = (nsError.userInfo[NSUnderlyingErrorKey] as? Error).map { String(describing: $0) } ?? ""
            let allErrorText = "\(error.localizedDescription) \(String(describing: error)) \(nsErrorDescription) \(underlyingDescription)"
            print("🔍 [FPE] Error classification: \(allErrorText)")

            let reason = FileProviderLogic.listingFailureReason(allErrorText)
            SharedData.pendingAuthReason = SharedData.FPEAuthReason(rawValue: reason.rawValue) ?? .unknown

            // A failing listing is about ONE remote's folder. Even a real auth failure
            // there (a revoked token, say) must not be a domain-level error: that put
            // the whole Files location on "Paused" while every other remote worked.
            // Report it against this folder only (item-level) and remember which remote
            // needs signing in again so the app can offer "Re-authorize".
            let isAuth = FileProviderLogic.isAuthFailure(allErrorText)
            if isAuth, let defaults = SharedData.defaultsGroup {
                let existing = defaults.dictionary(forKey: FPEDomainHealth.authFailuresKey) as? [String: String] ?? [:]
                defaults.set(FileProviderLogic.recordRemoteAuthFailure(existing, remote: remote, now: Date()),
                             forKey: FPEDomainHealth.authFailuresKey)
            }
            _ = FPEDomainHealth.make(.serverUnreachable, "enumerateItems")   // logged as item-level
            let itemError: Error = isAuth
                ? NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired,
                          userInfo: [NSUnderlyingErrorKey: error])
                : FileProviderLogic.transientItemError(underlying: error)
            listingObserver.finishEnumeratingWithError(itemError)
        }
    }

    /// Answer this listing from the Keep Offline mirrors. False when they have
    /// nothing safe to give; the caller then reports the failure as before.
    private func serveOffline(remote: String, path: String, observer: NSFileProviderEnumerationObserver, startOffset: Int) -> Bool {
        OfflineServing.enumerate(container: enumeratedItemIdentifier.rawValue, remote: remote, path: path,
                                 observer: observer, startOffset: startOffset, pageSize: Self.maxItemsPerPage,
                                 openedByUser: openedByUser, pageToken: { self.pageToken($0) })
    }

    private func performEnumerationWithRetries(remote: String, path: String, observer: NSFileProviderEnumerationObserver, startOffset: Int) async throws {
        let maxRetries = 2
        let baseDelay: TimeInterval = 0.1
        let pageCap = Self.maxItemsPerPage
        let containerID = enumeratedItemIdentifier.rawValue

        for attempt in 1...maxRetries {
            do {
                let state = EnumerationState()
                let stream = AsyncStream<Result<[RemoteFile], Error>> { continuation in
                    RemoteFiles.loadStreaming(remote: remote, path: URL(string: path)) { error, files in
                        if let error = error {
                            continuation.yield(.failure(error))
                            continuation.finish()
                        } else {
                            if files.isEmpty {
                                continuation.finish()
                            } else {
                                continuation.yield(.success(files))
                            }
                        }
                    }
                }

                // Pagination cursor. The listing order from rclone is stable across
                // re-lists, so we skip `startOffset` items, emit up to `pageCap`,
                // and hand the system a continuation page if more remain. This keeps
                // any single page under the File Provider observer's item ceiling.
                var cursor = FileProviderLogic.PageCursor(startOffset: startOffset, pageSize: pageCap)
                var batchCount = 0
                var pending: [FileProviderItem] = []
                pending.reserveCapacity(100)
                // The whole listing, kept when it fits on one page, so later
                // checks can tell what was deleted on the service.
                var listed: [String: FolderChangeTracker.Entry]? = startOffset == 0 ? [:] : nil

                func flushPending() {
                    guard !pending.isEmpty else { return }
                    let items = pending
                    pending.removeAll(keepingCapacity: true)
                    autoreleasepool {
                        observer.didEnumerate(items)
                    }
                    batchCount += 1
                    if batchCount % 2 == 0 { autoreleasepool { } }
                }

                streamLoop: for await result in stream {
                    switch result {
                    case .failure(let error):
                        await state.setError(error)
                    case .success(let files):
                        for file in files {
                            // Skip the prefix already delivered on earlier pages (and
                            // what is never shown); stop when the page is full.
                            switch cursor.step(name: file.name) {
                            case .skip: continue
                            case .pageFull: break streamLoop
                            case .emit: break
                            }
                            // Child identifiers extend the container's OWN identifier, byte for
                            // byte. `file.path` is built from the NFC-normalized path we listed,
                            // so for a folder whose server name is decomposed (NFD) its children
                            // named a parent that is not this container, and the system filed
                            // none of them under it: the folder showed empty in Finder.
                            listed?[file.name] = FolderChangeTracker.Entry(isDir: file.isDir, modTime: file.modTime, size: file.size)
                            let identifierStr = FileProviderLogic.childIdentifier(container: containerID, name: file.name)
                            var modTime = file.modTime
                            if file.isDir, FileProviderItem.isPackageName(file.name),
                               let packageVersion = await FileProviderExtension.packageVersion(remote: remote, path: identifierStr.path) {
                                // Same version createItem/modifyItem report for a package.
                                modTime = packageVersion
                            }
                            autoreleasepool {
                                pending.append(FileProviderItem(
                                    identifier: NSFileProviderItemIdentifier(identifierStr),
                                    isDirectory: file.isDir,
                                    modificationDate: modTime,
                                    size: file.size
                                ))
                                // Cache for fast item(for:) lookups - prevents terminal deadlocks
                                FileProviderExtension.cacheItem(
                                    identifier: identifierStr,
                                    isDir: file.isDir,
                                    modTime: modTime,
                                    size: file.size
                                )
                            }
                            if pending.count >= 100 { flushPending() }
                        }
                        _ = await state.incrementBatchCount()
                    }
                }
                flushPending()

                if let error = await state.getError() {
                    let isNetworkError = self.isNetworkError(error)
                    let shouldRetry = isNetworkError && attempt < maxRetries
                    if shouldRetry {
                        let delay = baseDelay * Double(attempt)
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    } else {
                        throw error
                    }
                }
                if let nextOffset = cursor.nextOffset {
                    print("✅ [FPE] Page full at offset \(startOffset) (\(cursor.emitted) items); requesting next page at \(nextOffset)")
                    observer.finishEnumerating(upTo: pageToken(nextOffset))
                } else {
                    print("✅ [FPE] Enumeration complete at offset \(startOffset) (\(cursor.emitted) items)")
                    // The mirrors answered first and the system holds THEIR
                    // listing: this one must not be recorded as what it holds.
                    if (observer as? OfflineRaceObserver)?.servedOffline == true { return }
                    if let listed { FolderChangeTracker.shared.recordListing(folder: containerID, entries: listed, openedByUser: openedByUser) }
                    // The system now holds a complete listing of this folder.
                    FolderChangeTracker.shared.markListed(containerID)
                    observer.finishEnumerating(upTo: nil)
                }

                signalSyncHealthy()

                return
            } catch {
                print("❌ Unexpected error in enumeration attempt \(attempt): \(error)")
                throw error
            }
        }
    }

    private func processFileBatch(_ files: [RemoteFile], remote: String, observer: NSFileProviderEnumerationObserver) {
        // Use autoreleasepool to immediately release temporary objects
        autoreleasepool {
            let items = files.filter { !FileProviderItem.isInternalFile($0.name) }.map { file -> FileProviderItem in
                let fullPath = "\(remote)/\(file.path)"
                let identifier = NSFileProviderItemIdentifier(fullPath)

                return FileProviderItem(
                    identifier: identifier,
                    isDirectory: file.isDir,
                    modificationDate: file.modTime,
                    size: file.size
                )
            }

            // Immediately send this batch to Finder
            observer.didEnumerate(items)
        }
    }





    private func isNetworkError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return FileProviderLogic.isRetryableListingError(domain: nsError.domain, code: nsError.code, description: error.localizedDescription)
    }

    private func processAllFiles(_ files: [RemoteFile], remote: String, observer: NSFileProviderEnumerationObserver) {
        // Process files in chunks to reduce memory usage
        let chunkSize = 50 // Process 50 files at a time
        var processedCount = 0

        while processedCount < files.count {
            let endIndex = min(processedCount + chunkSize, files.count)
            let chunk = files[processedCount..<endIndex]

            // Create items for this chunk
            let items = chunk.compactMap { file -> FileProviderItem? in
                guard !file.path.isEmpty, !FileProviderItem.isInternalFile(file.name) else { return nil }

                let identifier = NSFileProviderItemIdentifier("\(remote)/\(file.path)")
                let item = FileProviderItem(
                    identifier: identifier,
                    isDirectory: file.isDir,
                    modificationDate: file.modTime,
                    size: file.size
                )

                return item
            }

            // Send chunk to observer
            observer.didEnumerate(Array(items))

            // Spotlight indexing disabled - it hammers CoreSpotlight during enumeration
            // and causes high CPU usage. The File Provider framework provides its own
            // search integration without needing explicit Spotlight indexing.

            processedCount = endIndex

            // Yield control to prevent blocking the main thread for too long
            if processedCount < files.count {
                Thread.sleep(forTimeInterval: 0.001) // 1ms yield
            }
        }

        // Complete enumeration - no more pages
        observer.finishEnumerating(upTo: nil)
    }


    



    
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        print("🔄 enumerateChanges called for: \(self.enumeratedItemIdentifier.rawValue)")
        NSLog("[FPE-ENUM] enumerateChanges for: %@", self.enumeratedItemIdentifier.rawValue)

        // For workingSet and rootContainer: expire anchor to force full re-enumeration
        // when remotes have changed. This is the only reliable way to get iOS Files
        // to pick up newly enabled/disabled remotes.
        if enumeratedItemIdentifier == .workingSet {
            // Remotes the user deleted: say so outright. Expiring the anchor only asks
            // the system to list again, and it can keep showing a folder after that.
            let queued = SharedData.fileProviderRemovedRemotes
            if !queued.isEmpty {
                let gone = FileProviderLogic.rootItemsToDelete(removed: queued, enabled: SharedData.enabledRemotes)
                NSLog("[FPE-ENUM] workingSet: %d deleted remotes", gone.count)
                if !gone.isEmpty { observer.didDeleteItems(withIdentifiers: gone.map { NSFileProviderItemIdentifier($0) }) }
                gone.forEach(FolderChangeTracker.shared.forget(remote:))
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Self.workingSetAnchor().data(using: .utf8)!), moreComing: false)
                // Only what was read here: the app may have queued more since.
                SharedData.fileProviderRemovedRemotes = SharedData.fileProviderRemovedRemotes.filter { !queued.contains($0) }
                return
            }
            // "<remotes anchor>#<generation>": the remotes part changing still means a
            // full re-enumeration; a new generation only means items to report (the
            // contents of a renamed or moved folder).
            let current = Self.workingSetAnchor()
            if !FileProviderLogic.workingSetAnchorIsCurrent(anchor.rawValue, remotesAnchor: Self.computeEnabledRemotesAnchor()) {
                NSLog("[FPE-ENUM] workingSet anchor mismatch, expiring")
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                return
            }
            let appChanged = FolderChangeTracker.shared.takeAppReportedChanges()
            if appChanged > 0 { NSLog("[FPE-ENUM] workingSet: %d folders changed in the app", appChanged) }
            let items = FileProviderExtension.takePendingWorkingSetItems()
            if !items.isEmpty {
                NSLog("[FPE-ENUM] workingSet: reporting %d moved items", items.count)
                observer.didUpdate(items)
            }
            // Folders the system already holds are never listed again, so what
            // changed in them on the service is reported here.
            Task.detached(priority: .utility) { [weak self] in
                await self?.extensionInstance?.waitForConfigReady()
                FolderChangeTracker.shared.consumeExternalRequest()
                let diffs = await FolderChangeTracker.shared.scanDueFolders()
                var anchor = current
                if diffs.contains(where: { !$0.isEmpty }) {
                    let deleted = diffs.flatMap(\.deleted)
                    let updated = diffs.flatMap(\.updated)
                    NSLog("[FPE-ENUM] workingSet: %d new/changed, %d deleted in %d folders", updated.count, deleted.count, diffs.count)
                    if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
                    if !updated.isEmpty { observer.didUpdate(updated) }
                    FileProviderExtension.bumpWorkingSetGeneration()
                    anchor = FileProviderEnumerator.workingSetAnchor()
                }
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(anchor.data(using: .utf8)!), moreComing: false)
                diffs.forEach(FolderChangeTracker.shared.commit)
            }
            return
        }
        if enumeratedItemIdentifier == .rootContainer {
            let currentAnchorStr = Self.computeEnabledRemotesAnchor()
            let currentAnchorData = currentAnchorStr.data(using: .utf8)!
            let currentAnchor = NSFileProviderSyncAnchor(currentAnchorData)
            if anchor != currentAnchor {
                NSLog("[FPE-ENUM] %@ anchor mismatch, expiring", self.enumeratedItemIdentifier.rawValue)
                observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            } else {
                observer.finishEnumeratingChanges(upTo: currentAnchor, moreComing: false)
            }
            return
        }

        // For non-root items, check if a refresh was explicitly requested
        let needsRefresh = SharedData.checkAndClearRefreshNeeded(for: enumeratedItemIdentifier.rawValue)
        if needsRefresh {
            print("✅ [EnumerateChanges] Per-item refresh detected - expiring anchor for: \(enumeratedItemIdentifier.rawValue)")
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }

        // A folder listed by an earlier build is listed again: 7.0.2 filed the
        // children of decomposed-name folders under the wrong parent, and those
        // folders only heal by being re-enumerated.
        let stableAnchor = NSFileProviderSyncAnchor(Self.stableAnchor.data(using: .utf8)!)
        if anchor != stableAnchor {
            observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            return
        }
        // Where the system does ask a folder for changes (Files on iOS), list it
        // and report what differs from the last listing — deletions included.
        let folder = enumeratedItemIdentifier.rawValue
        guard FolderChangeTracker.shared.hasSnapshot(folder) else {
            observer.finishEnumeratingChanges(upTo: stableAnchor, moreComing: false)
            signalSyncHealthy()
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.extensionInstance?.waitForConfigReady()
            let diff = await FolderChangeTracker.shared.scan(folder: folder)
            if let diff {
                if !diff.deleted.isEmpty { observer.didDeleteItems(withIdentifiers: diff.deleted) }
                if !diff.updated.isEmpty { observer.didUpdate(diff.updated) }
            }
            observer.finishEnumeratingChanges(upTo: stableAnchor, moreComing: false)
            if let diff { FolderChangeTracker.shared.commit(diff) }
            self?.signalSyncHealthy()
        }
    }

    /// List the direct children of the write-routing destination and turn them
    /// into FileProviderItems addressable by their real identifier
    /// (`<remote>/<destPath>/<filename>`). Collision-filters against the enabled
    /// remote names so a routed item never shadows a real remote at root.
    ///
    /// This is called from the root enumeration overlay path. It is intentionally
    /// non-streaming — the user's "saved at root" folder is expected to hold a
    /// small number of files, not the contents of a whole drive — so we collect
    /// everything before returning. If that assumption is wrong in practice we
    /// can switch to the same streaming + didEnumerate-per-batch pattern used
    /// for regular folder enumeration above.
    private static func listRoutingDestination(
        remote: String,
        path: String,
        enabledRemoteNames: [String]
    ) async -> [FileProviderItem] {
        guard !FileProviderExtension.isClosed(remote) else { return [] }
        return await withCheckedContinuation { continuation in
            let pathArg = path.isEmpty ? nil : URL(string: path)
            var collected: [RemoteFile] = []
            RemoteFiles.loadStreaming(remote: remote, path: pathArg) { error, files in
                if error != nil {
                    NSLog("[FPE-ENUM] routing list error: %@", String(describing: error))
                    continuation.resume(returning: [])
                    return
                }
                if files.isEmpty {
                    // Streaming sentinel: empty batch means done.
                    let blocked = Set(enabledRemoteNames)
                    let items: [FileProviderItem] = collected.compactMap { file in
                        // file.path is relative to the remote root, not the listed
                        // folder; the leaf is file.name.
                        let filename = file.name
                        // Collision rule — remote names always win.
                        guard FileProviderLogic.showsRoutedChild(name: filename, remoteNames: blocked) else { return nil }

                        // Real identifier: prepend the routing destination path so
                        // every routed item is addressable at its true location.
                        let identifierStr = FileProviderLogic.routedChildIdentifier(remote: remote, destinationPath: path, name: filename)
                        // Cache for fast lookup, same pattern as ordinary folder enum
                        FileProviderExtension.cacheItem(
                            identifier: identifierStr,
                            isDir: file.isDir,
                            modTime: file.modTime,
                            size: file.size
                        )
                        return FileProviderItem(
                            identifier: NSFileProviderItemIdentifier(identifierStr),
                            isDirectory: file.isDir,
                            modificationDate: file.modTime,
                            size: file.size
                        )
                    }
                    continuation.resume(returning: items)
                } else {
                    collected.append(contentsOf: files)
                }
            }
        }
    }

    /// Compute a deterministic anchor string from the current enabled remotes list
    /// AND the write-routing config. The anchor needs to change whenever either
    /// would change the visible root shape — flipping routing on/off, swapping
    /// the destination remote, or editing the destination path all need to push
    /// a fresh enumeration through the system.
    ///
    /// We deliberately do NOT include the routing destination's CONTENTS in this
    /// anchor. Re-listing the destination on every anchor call would defeat the
    /// purpose of anchoring; we lean on the existing per-item refresh mechanism
    /// (itemIdentifiersNeedingRefresh) to flag the root when routed contents
    /// change. If that proves insufficient in practice, this is the place to add
    /// a "destination signature" hash on top of the current pieces.
    /// Changes with every build, so a new build re-lists what an old one listed.
    static let stableAnchor = FileProviderLogic.stableAnchor(build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)

    private static func workingSetAnchor() -> String {
        let generation = SharedData.defaultsGroup?.integer(forKey: FileProviderExtension.workingSetGenerationKey) ?? 0
        return FileProviderLogic.workingSetAnchor(remotesAnchor: computeEnabledRemotesAnchor(), generation: generation)
    }

    private static func computeEnabledRemotesAnchor() -> String {
        let defaults = UserDefaults(suiteName: ESAppGroup.id)
        defaults?.synchronize()
        let enabled = ESLockdown.open(defaults?.array(forKey: "enabledRemotes") as? [String] ?? [])
        let routingOn = defaults?.bool(forKey: "writeRoutingEnabled") ?? false
        let routingRemote = defaults?.string(forKey: "writeRoutingRemote") ?? ""
        let routingPath = defaults?.string(forKey: "writeRoutingPath") ?? ""
        // Routing fields are part of it, so toggling them invalidates the anchor.
        return FileProviderLogic.remotesAnchor(enabledRemotes: enabled, routingEnabled: routingOn, routingRemote: routingRemote,
                                               routingPath: routingPath, stableAnchor: stableAnchor)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        // Root container and working set: anchor based on enabled remotes hash.
        // Changes only when remotes are toggled, preventing infinite loops.
        if enumeratedItemIdentifier == .workingSet {
            completionHandler(NSFileProviderSyncAnchor(Self.workingSetAnchor().data(using: .utf8)!))
            return
        }
        if enumeratedItemIdentifier == .rootContainer {
            let anchor = Self.computeEnabledRemotesAnchor()
            completionHandler(NSFileProviderSyncAnchor(anchor.data(using: .utf8)!))
            return
        }

        // For other items, check if a refresh was explicitly requested
        let needsRefresh = SharedData.itemIdentifiersNeedingRefresh.contains(enumeratedItemIdentifier.rawValue)
        if needsRefresh {
            let refreshAnchor = "refresh-\(UUID().uuidString)"
            print("🔄 [CurrentSyncAnchor] Item needs refresh, returning unique anchor for: \(enumeratedItemIdentifier.rawValue)")
            completionHandler(NSFileProviderSyncAnchor(refreshAnchor.data(using: .utf8)!))
        } else {
            completionHandler(NSFileProviderSyncAnchor(Self.stableAnchor.data(using: .utf8)!))
        }
    }





    // Enhanced enumeration with sync signaling
    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        print("📋 enumerateItems called for: \(self.enumeratedItemIdentifier.rawValue)")
        NSLog("[FPE-ENUM] enumerateItems for: %@", self.enumeratedItemIdentifier.rawValue)

        // Check for per-item refresh - this ensures refresh works even if enumerateChanges isn't called
        let needsRefresh = SharedData.checkAndClearRefreshNeeded(for: enumeratedItemIdentifier.rawValue)
        if needsRefresh {
            print("✅ [EnumerateItems] Per-item refresh detected for: \(enumeratedItemIdentifier.rawValue)")
        }

        if enumeratedItemIdentifier == .trashContainer {
            observer.didEnumerate([])
            observer.finishEnumerating(upTo: nil)
            return
        }

        // Working set: return the same root items so they appear in the Browse sidebar
        if enumeratedItemIdentifier == .workingSet {
            let defaults = UserDefaults(suiteName: ESAppGroup.id)
            defaults?.synchronize()
            let enabledRemotes = ESLockdown.open(defaults?.array(forKey: "enabledRemotes") as? [String] ?? [])
            let hiddenRemotes = Set(defaults?.array(forKey: "hiddenRemoteNames") as? [String] ?? [])
            let supported = FileProviderLogic.visibleRootRemotes(enabled: enabledRemotes, hidden: hiddenRemotes,
                                                                 isUnsupported: DirectRcloneInterface.shared.isUnsupportedFPERemote)
            let items: [FileProviderItem] = supported.map {
                FileProviderItem(identifier: NSFileProviderItemIdentifier($0), isDirectory: true, modificationDate: FileProviderExtension.getLatestCachedModTime(forRemote: $0), size: -1)
            }
            NSLog("[FPE-ENUM] workingSet: returning %d items", items.count)
            observer.didEnumerate(items)
            observer.finishEnumerating(upTo: nil)
            return
        }

        if enumeratedItemIdentifier == .rootContainer {
            // CRITICAL: Force sync from disk to ensure we have latest data from main app
            // Without this, FPE may see stale/empty data due to cross-process caching
            let defaults = UserDefaults(suiteName: ESAppGroup.id)
            defaults?.synchronize()

            // Step-by-step diagnostics written to shared defaults for cross-process debugging
            let ts = ISO8601DateFormatter().string(from: Date())
            let enabledRemotes = ESLockdown.open(defaults?.array(forKey: "enabledRemotes") as? [String] ?? [])
            defaults?.set("[\(ts)] step1: enabledRemotes=\(enabledRemotes.count) items: \(enabledRemotes)", forKey: "fpe_diag_step1")

            let hiddenRemotesArray = defaults?.array(forKey: "hiddenRemoteNames") as? [String] ?? []
            let hiddenRemotes = Set(hiddenRemotesArray)
            defaults?.set("[\(ts)] step2: hidden=\(hiddenRemotesArray)", forKey: "fpe_diag_step2")

            print("📋 enabledRemotes=\(enabledRemotes), hidden=\(hiddenRemotesArray)")
            let visibleEnabledRemotes = enabledRemotes.filter { !hiddenRemotes.contains($0) }
            defaults?.set("[\(ts)] step3: visibleEnabled=\(visibleEnabledRemotes.count) items: \(visibleEnabledRemotes)", forKey: "fpe_diag_step3")
            print("📋 visibleEnabled=\(visibleEnabledRemotes)")

            // Filter out unsupported remotes (e.g., Filen) that don't work in File Provider
            var filterLog: [String] = []
            let supportedRemotes = visibleEnabledRemotes.filter { remoteName in
                let isUnsupported = DirectRcloneInterface.shared.isUnsupportedFPERemote(remoteName)
                filterLog.append("\(remoteName):\(isUnsupported ? "UNSUPPORTED" : "ok")")
                print("📋 remote '\(remoteName)' isUnsupported=\(isUnsupported)")
                return !isUnsupported
            }
            defaults?.set("[\(ts)] step4: filter=[\(filterLog.joined(separator: ", "))]", forKey: "fpe_diag_step4")

            NSLog("[FPE-ENUM] rootContainer: returning %d items: %@", supportedRemotes.count, supportedRemotes.description)
            defaults?.set("enumerated \(supportedRemotes.count) items at \(ts): \(supportedRemotes)", forKey: "fpe_last_enum_result")
            defaults?.synchronize()
            print("📋 supportedRemotes=\(supportedRemotes), returning \(supportedRemotes.count) items")
            let rootItems: [FileProviderItem] = supportedRemotes.map { FileProviderItem(identifier: NSFileProviderItemIdentifier($0), isDirectory: true, modificationDate: FileProviderExtension.getLatestCachedModTime(forRemote: $0), size: -1) }

            // Emit the remote-folder roots immediately so the user sees the familiar
            // shape even if the routing listing below is slow.
            observer.didEnumerate(rootItems)

            // Write-routing overlay: if the user has configured a default write
            // location, list its contents and surface them as additional items at
            // root. Direct children of the routing destination are the ones that
            // get the parent-override treatment in FileProviderItem; deeper items
            // continue to live at their real path.
            let routing = WriteRoutingConfig.current
            if routing.isFullyConfigured,
               let destRemote = routing.remoteName,
               supportedRemotes.contains(destRemote) {
                // Kick off the async listing. We can't await inline (enumerateItems
                // isn't async), so wrap in a Task and call finishEnumerating from
                // inside the completion. Any error here is non-fatal — we still
                // want the remote-folder roots to show, just without the overlay.
                let destPath = routing.path  // e.g. "Inbox/iOS Saves" or "" for remote root
                let enabledForCollisionFilter = enabledRemotes
                let supportedSet = Set(supportedRemotes)

                Task {
                    let routedItems = await Self.listRoutingDestination(
                        remote: destRemote,
                        path: destPath,
                        enabledRemoteNames: enabledForCollisionFilter
                    )
                    if !routedItems.isEmpty {
                        // Final sanity filter: drop any that would collide with a
                        // remote name we just emitted. The resolver already filtered
                        // against enabledRemotes; this re-checks against the actually-
                        // visible (supported) remote names that ended up in rootItems.
                        let safe = routedItems.filter { item in
                            let name = item.itemIdentifier.rawValue.split(separator: "/").last.map(String.init) ?? ""
                            return !supportedSet.contains(name)
                        }
                        NSLog("[FPE-ENUM] rootContainer: routing overlay added %d items", safe.count)
                        observer.didEnumerate(safe)
                    }
                    observer.finishEnumerating(upTo: nil)
                }
                return
            }

            observer.finishEnumerating(upTo: nil)
            return
        }

        // Handle disabled/hidden remotes and unsupported remotes
        let potentialRemote = String(enumeratedItemIdentifier.rawValue.split(separator: "/").first ?? "")
        // A locked remote's folder is refused, not listed as empty: an empty
        // listing would tell the system everything in it was deleted.
        if !potentialRemote.isEmpty, FileProviderExtension.isClosed(potentialRemote) {
            observer.finishEnumeratingWithError(FileProviderExtension.lockedReadError(
                identifier: enumeratedItemIdentifier.rawValue, askedBySystem: askedBySystem,
                askedByFileViewer: openedByUser))
            return
        }
        if !potentialRemote.isEmpty {
            let isDisabled = !SharedData.enabledRemotes.contains(potentialRemote)
            let isHidden = SharedData.hiddenRemoteNames.contains(potentialRemote)
            let isUnsupported = DirectRcloneInterface.shared.isUnsupportedFPERemote(potentialRemote)
            if isDisabled || isHidden || isUnsupported {
                if isUnsupported {
                    #if os(iOS)
                    print("⚠️ [FPE] Blocking access to unsupported remote '\(potentialRemote)' - not available in Files")
                    #else
                    print("⚠️ [FPE] Blocking access to unsupported remote '\(potentialRemote)' - not available in Finder")
                    #endif
                }
                observer.didEnumerate([])
                observer.finishEnumerating(upTo: nil)
                return
            }
        }

        guard let remote = enumeratedItemIdentifier.rawValue.remote else {
            observer.finishEnumeratingWithError(NSFileProviderError(.noSuchItem))
            return
        }

        let path = enumeratedItemIdentifier.rawValue.path

        // Use the raw identifier value directly for crash detection
        // This preserves the exact format: "RemoteName/path/to/folder"
        let identifierPath = enumeratedItemIdentifier.rawValue

        // MARK: - Crash Detection Logic - DISABLED
        // Previous crash detection was too aggressive and incorrectly marked folders as crashed
        // when they were just slow to enumerate or when rapid navigation occurred.
        // This caused folders to disappear and be cached as unavailable.

        // Clean up any stale crash detection state
        SharedData.mostRecentEnumerationPath = nil
        SharedData.clearCrashedPath(identifierPath)

        let startOffset = pageOffset(page)
        Task.detached(priority: .high) {
            await self.performAsyncEnumeration(remote: remote, path: path, observer: observer, startOffset: startOffset)
        }
    }

}

extension NSFileProviderManager {
    /// Tell the system every kind of domain-level error we ever report is over.
    ///
    /// `signalErrorResolved` only clears the error CODE it is given. We used to
    /// pass `.notAuthenticated` alone, but the extension also reports
    /// `.serverUnreachable` and `.cannotSynchronize` (a remote that timed out,
    /// a write that couldn't upload). Those were never resolved, so iOS kept
    /// the Files location on "Paused" for good, even while the app's own
    /// scheduled syncs ran fine. Resolving all of them is harmless when none
    /// is pending.
    func resolveAllDomainErrors() async {
        for code: NSFileProviderError.Code in [.notAuthenticated, .serverUnreachable, .cannotSynchronize, .insufficientQuota] {
            try? await signalErrorResolved(NSFileProviderError(code))
        }
    }
}

/// The extension's one place for domain-level health: raising the errors that put
/// the Files location on "Paused", and clearing them again.
enum FPEDomainHealth {
    private static let lock = NSLock()
    private static var lastHealthy = Date.distantPast
    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "fpe-domain-error")
    static let logKey = "fpeDomainErrorLog"
    static let successKey = "fpeLastSuccess"
    static let authFailuresKey = "fpeRemoteAuthFailures"

    /// A domain-level error, recorded with the call site that raised it. Nothing
    /// about WHEN these appear was visible before: a "paused" Files location could
    /// not be traced to a cause. Read it back with
    /// `log show --predicate 'category == "fpe-domain-error"'`, or the app-group
    /// default `fpeDomainErrorLog`.
    static func make(_ code: NSFileProviderError.Code, _ site: String = #function) -> Error {
        let domainLevel = FileProviderLogic.isDomainLevel(code)
        let level = domainLevel ? "domain" : "item"
        logger.error("\(LogRedaction.text(level), privacy: .public)-level error \(LogRedaction.text(code.rawValue), privacy: .public) from \(LogRedaction.text(site), privacy: .public)")
        if let defaults = SharedData.defaultsGroup {
            let lines = FileProviderLogic.appendDomainErrorLog(
                defaults.stringArray(forKey: logKey) ?? [], code: code.rawValue, site: FileProviderLogic.redactedSite(site), now: Date(), level: level)
            defaults.set(lines, forKey: logKey)
        }
        // Transient trouble fails ONE operation (retried by the system); it must not
        // leave the whole location on "Paused", so it is never a domain-level code.
        if FileProviderLogic.isTransient(code) { return FileProviderLogic.transientItemError(underlying: nil) }
        return NSFileProviderError(code)
    }

    /// Route any error an operation is about to report. Real auth/quota errors stay
    /// File Provider errors (logged); transient ones (unreachable, cannot synchronize,
    /// anything non-File-Provider) become item-level so they cannot pause the domain.
    static func report(_ error: Error, _ site: String = #function) -> Error {
        let ns = error as NSError
        if ns.domain == NSFileProviderErrorDomain, let code = NSFileProviderError.Code(rawValue: ns.code) {
            if FileProviderLogic.isTransient(code) {
                _ = make(code, site)
                return FileProviderLogic.transientItemError(underlying: error, timedOut: false)
            }
            if FileProviderLogic.isDomainLevel(code) { _ = make(code, site) }
            return error
        }
        _ = make(.serverUnreachable, site)
        return FileProviderLogic.transientItemError(underlying: error, timedOut: ns.code == NSURLErrorTimedOut)
    }

    /// Something worked: say so, at most once per `minInterval`. Called on every
    /// successful operation, not once per process, so an error raised later is
    /// cleared by the next success instead of waiting for the app to be opened.
    static func markHealthy(domain: NSFileProviderDomain, minInterval: TimeInterval = 20, op: String = #function) {
        if let defaults = SharedData.defaultsGroup {
            let existing = defaults.dictionary(forKey: successKey) as? [String: String] ?? [:]
            if let updated = FileProviderLogic.recordSuccess(existing, op: op, now: Date()) { defaults.set(updated, forKey: successKey) }
        }
        lock.lock()
        let due = FileProviderLogic.healthySignalDue(last: lastHealthy, now: Date(), minInterval: minInterval)
        if due { lastHealthy = Date() }
        lock.unlock()
        guard due, let manager = NSFileProviderManager(for: domain) else { return }
        Task.detached { await manager.resolveAllDomainErrors() }
    }
}
