//
//  FolderChangeTracker.swift
//  EnterSpaceFiles
//
//  Finds what changed on the service in folders the system already holds.
//
//  The system lists a folder once. After that the Finder shows it from disk,
//  a folder enumerator's enumerateChanges is not called on macOS, and
//  signalEnumerator(folder) does nothing. So a file deleted on the service
//  stayed in the Finder forever, and "Refresh" couldn't clear it. Changes reach
//  the system only through the working set.
//
//  So every folder listing is remembered here. Folders listed recently (and
//  folders the user refreshes) are listed again on a schedule, and the
//  difference — new, changed and deleted children — is reported through the
//  working set's enumerateChanges.
//

@preconcurrency import FileProvider
import os.log

private typealias OSLogger = os.Logger

final class FolderChangeTracker: @unchecked Sendable {
    static let shared = FolderChangeTracker()

    private static let logger = OSLogger(subsystem: "com.blainemiller.ReSpace.FPE", category: "FolderChanges")

    typealias Entry = FolderChangeLogic.Entry

    /// What changed in one folder. Applied with `commit` once the system has it.
    struct Diff {
        let folder: String
        let updated: [FileProviderItem]
        let deleted: [NSFileProviderItemIdentifier]
        fileprivate let entries: [String: Entry]
        var isEmpty: Bool { updated.isEmpty && deleted.isEmpty }
    }

    /// Folders bigger than this aren't tracked; they take pages to list.
    static let maxEntries = 5_000

    /// Records and listings, in the app group (the system ends idle extension processes).
    private let store = FolderChangeStore(
        directory: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library/Application Support/fpe-folder-snapshots", isDirectory: true),
        maxEntries: FolderChangeTracker.maxEntries,
        maxFolders: 1_000)

    // MARK: - Recording

    /// A complete listing handed to the system by the folder's enumerator.
    /// The system lists thousands of folders on its own (after a folder is
    /// downloaded, say); only a folder opened by the user counts as active.
    func recordListing(folder: String, entries: [String: Entry], openedByUser: Bool) {
        store.recordListing(folder: folder, entries: entries, openedByUser: openedByUser, now: Date())
    }

    /// The user asked for this folder to be refreshed.
    func requestRefresh(folder: String) {
        store.requestRefresh(folder: folder, now: Date())
    }

    /// Folders the app changed itself (see FileProviderChangeNotifier): check
    /// them at the next opportunity. Returns how many were queued.
    @discardableResult
    func takeAppReportedChanges() -> Int {
        let queued = SharedData.fileProviderChangedFolders
        guard !queued.isEmpty else { return 0 }
        SharedData.fileProviderChangedFolders = SharedData.fileProviderChangedFolders.filter { !queued.contains($0) }
        for folder in queued { store.requestRefresh(folder: folder, now: Date()) }
        return queued.count
    }

    /// App group key the app and the Shortcuts intent stamp (seconds since
    /// 1970) to ask the extension for an immediate check. Same string as
    /// `FileProviderNudge.requestKey` in the app.
    static let externalRequestKey = "fpeCheckForChangesRequestedAt"

    /// Check the most recently active folders now, instead of on their idle
    /// schedule (5 to 15 minutes).
    func requestRefreshAll() {
        store.requestRefreshAll(now: Date())
    }

    /// If the app asked for a check since the last one handled here, mark the
    /// folders. Called at the start of every working-set change round.
    func consumeExternalRequest() {
        guard let defaults = SharedData.defaultsGroup else { return }
        let requested = defaults.double(forKey: Self.externalRequestKey)
        let handledKey = Self.externalRequestKey + ".handled"
        guard requested > defaults.double(forKey: handledKey) else { return }
        defaults.set(requested, forKey: handledKey)
        requestRefreshAll()
    }

    /// Track a folder the system already holds (listed by an earlier build).
    /// Its first check only records the listing and reports what it holds.
    func adopt(folder: String) {
        store.adopt(folder: folder, now: Date())
    }

    func isTracked(_ folder: String) -> Bool {
        store.isTracked(folder)
    }

    func hasSnapshot(_ folder: String) -> Bool {
        store.hasSnapshot(folder)
    }

    // MARK: - Serving offline (see OfflineServing)

    /// The last complete listing handed to the system for `folder`, if kept.
    func snapshot(_ folder: String) -> [String: Entry]? {
        store.snapshot(folder)
    }

    /// A complete listing of `folder` was handed to the system.
    func markListed(_ folder: String) {
        store.markListed(folder)
    }

    /// False only when the system is known never to have listed `folder`.
    func systemMayHoldListing(_ folder: String) -> Bool {
        store.systemMayHoldListing(folder)
    }

    /// A file was handed to the system from its Keep Offline mirror at a
    /// version other than the one last listed. Record that in the folder's
    /// stored listing (or start tracking the folder), so the next check against
    /// the service sees the difference and the newer copy is fetched.
    func noteServedOffline(folder: String, name: String, entry: Entry) {
        store.noteServedOffline(folder: folder, name: name, entry: entry, now: Date())
    }

    /// Once per domain: learn which folders the system already holds a listing
    /// of, from its own list of materialized items. Until this has succeeded no
    /// folder is ever given a partial (mirror-only) listing.
    func seedListedFolders(domain: NSFileProviderDomain) async {
        guard !store.listedSetIsSeeded, let manager = NSFileProviderManager(for: domain) else { return }
        let enumerator = manager.enumeratorForMaterializedItems()
        let collector = MaterializedFolderCollector()
        var page: NSFileProviderPage? = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        var pages = 0
        while let current = page, pages < 5_000 {
            page = await collector.enumerate(enumerator, page: current)
            pages += 1
        }
        enumerator.invalidate()
        // An incomplete list would leave held folders looking unlisted.
        guard collector.succeeded, page == nil else { return }
        store.seedListed(held: collector.folders)
        Self.logger.info("🔎 [folder changes] the system holds \(LogRedaction.text(collector.folders.count), privacy: .public) listed folders")
    }

    // MARK: - Scheduling

    /// Folders due for a check, most urgent first.
    func dueFolders(now: Date = Date(), limit: Int = 16) -> [String] {
        store.dueFolders(now: now, limit: limit)
    }

    var hasDueFolders: Bool { !dueFolders(limit: 1).isEmpty }

    // MARK: - Scanning

    /// Lists `folder` and compares it with the stored listing.
    /// nil when the listing failed: a folder that can't be listed says nothing
    /// about what was deleted.
    func scan(folder: String) async -> Diff? {
        guard let remote = folder.remote else {
            forget(folder)
            return nil
        }
        // Never ask a locked remote. The snapshot stays for after the unlock.
        if ESLockdown.isLocked(remote) || FreeAccess.isLocked(remote) { return nil }
        let path = folder.path
        let previous = store.snapshot(folder)
        var files: [RemoteFile]
        // The remote failed as unreachable moments ago: don't ask it again yet.
        if OfflineServing.isUnreachable(remote) {
            if let diff = offlineAdditions(folder: folder, remote: remote, path: path, previous: previous) { return diff }
            listingFailed(folder)
            return nil
        }
        switch await Self.list(remote: remote, path: path) {
        case .success(let listed):
            files = listed
            OfflineChangeRecorder.remoteAnswered(remote)
        case .failure(let error):
            if FileProviderLogic.isRemoteUnreachable(error) { OfflineServing.noteUnreachable(remote) }
            // Unreachable: the Keep Offline mirrors may still know of children
            // the system has not seen (pinned after this folder was listed).
            if FileProviderLogic.isRemoteUnreachable(error),
               let diff = offlineAdditions(folder: folder, remote: remote, path: path, previous: previous) {
                return diff
            }
            listingFailed(folder)
            return nil
        }
        if FolderChangeLogic.needsConfirmation(listedCount: files.count, previous: previous) {
            // Everything gone at once: make sure before deleting it all.
            guard case .success(let again) = await Self.list(remote: remote, path: path) else {
                listingFailed(folder)
                return nil
            }
            files = again
        }

        var entries: [String: Entry] = [:]
        for file in files where !file.name.isEmpty && !FileProviderLogic.isInternalFile(file.name) {
            entries[file.name] = Entry(isDir: file.isDir, modTime: file.modTime, size: file.size)
        }

        let changes = FolderChangeLogic.changes(previous: previous, current: entries)
        var updated: [FileProviderItem] = []
        for name in changes.updated {
            guard let entry = entries[name] else { continue }
            let identifier = FileProviderLogic.childIdentifier(container: folder, name: name)
            var modTime = entry.modTime
            if entry.isDir, FileProviderItem.isPackageName(name),
               let packageVersion = await FileProviderExtension.packageVersion(remote: remote, path: identifier.path) {
                // Same version the enumerator reports for a package.
                modTime = packageVersion
            }
            FileProviderExtension.cacheItem(identifier: identifier, isDir: entry.isDir, modTime: modTime, size: entry.size)
            updated.append(FileProviderItem(identifier: NSFileProviderItemIdentifier(identifier), isDirectory: entry.isDir, modificationDate: modTime, size: entry.size))
        }
        let deleted = changes.deleted
            .map { NSFileProviderItemIdentifier("\(folder)/\($0)") }

        if !updated.isEmpty || !deleted.isEmpty {
            Self.logger.info("🔎 [folder changes] \(LogRedaction.name(folder), privacy: .public): \(LogRedaction.text(updated.count), privacy: .public) new/changed, \(LogRedaction.text(deleted.count), privacy: .public) deleted\(LogRedaction.text(previous == nil ? " (first check)" : ""), privacy: .public)")
        }
        return Diff(folder: folder, updated: updated, deleted: deleted, entries: entries)
    }

    /// With the remote unreachable: children the Keep Offline mirrors hold that
    /// are not in the folder's stored listing. Only ever additions: the stored
    /// listing is kept whole, so nothing is reported deleted or changed. nil
    /// when there is no stored listing to add to, or nothing to add.
    private func offlineAdditions(folder: String, remote: String, path: String, previous: [String: Entry]?) -> Diff? {
        guard let previous,
              let entries = OfflineServing.folderEntries(container: folder, remote: remote, path: path, tracker: self) else { return nil }
        let added = entries.keys.filter { previous[$0] == nil }
        guard !added.isEmpty else { return nil }
        var updated: [FileProviderItem] = []
        for name in added {
            guard let entry = entries[name] else { continue }
            let identifier = FileProviderLogic.childIdentifier(container: folder, name: name)
            FileProviderExtension.cacheItem(identifier: identifier, isDir: entry.isDir, modTime: entry.modTime, size: entry.size)
            updated.append(FileProviderItem(identifier: NSFileProviderItemIdentifier(identifier), isDirectory: entry.isDir,
                                            modificationDate: entry.modTime, size: entry.size))
        }
        Self.logger.info("📴 [folder changes] \(LogRedaction.text(updated.count), privacy: .public) children added from the Keep Offline mirrors")
        return Diff(folder: folder, updated: updated, deleted: [], entries: entries)
    }

    /// The system has the diff: store the new listing.
    func commit(_ diff: Diff) {
        store.commit(folder: diff.folder, entries: diff.entries, diffIsEmpty: diff.isEmpty,
                     deletedIdentifiers: diff.deleted.map(\.rawValue), now: Date())
    }

    /// Try again on the normal schedule rather than every round.
    private func listingFailed(_ folder: String) {
        store.listingFailed(folder, now: Date())
    }

    func forget(_ folder: String) {
        store.forget(folder)
    }

    func forget(remote: String) {
        store.forget(remote: remote)
    }

    /// Checks the due folders, a few at a time, within `budget` seconds.
    func scanDueFolders(budget: TimeInterval = 20, itemLimit: Int = 4_000) async -> [Diff] {
        let deadline = Date().addingTimeInterval(budget)
        let folders = dueFolders()
        guard !folders.isEmpty else { return [] }
        var diffs: [Diff] = []
        var reported = 0
        var index = 0
        while index < folders.count, Date() < deadline, reported < itemLimit {
            let batch = folders[index..<min(index + 4, folders.count)]
            index += batch.count
            let results = await withTaskGroup(of: Diff?.self) { group in
                for folder in batch { group.addTask { await self.scan(folder: folder) } }
                var out: [Diff] = []
                for await diff in group { if let diff { out.append(diff) } }
                return out
            }
            for diff in results {
                diffs.append(diff)
                reported += diff.updated.count + diff.deleted.count
            }
        }
        return diffs
    }

    // MARK: - Adopting folders listed by earlier builds

    private static let adoptedBuildKey = "fpeFolderTrackerAdoptedBuild"

    /// Once per build: track the shallowest folders the system already holds,
    /// so their future changes are caught without the user refreshing them.
    func adoptMaterializedFolders(domain: NSFileProviderDomain, limit: Int = 200) async {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        guard SharedData.defaultsGroup?.string(forKey: Self.adoptedBuildKey) != build,
              let manager = NSFileProviderManager(for: domain) else { return }
        let enumerator = manager.enumeratorForMaterializedItems()
        let collector = MaterializedFolderCollector()
        var page = NSFileProviderPage.initialPageSortedByName as NSFileProviderPage
        for _ in 0..<200 {
            let next = await collector.enumerate(enumerator, page: page)
            guard let next else { break }
            page = next
        }
        enumerator.invalidate()
        guard collector.succeeded else { return }
        let folders = collector.folders
            .filter { $0.remote != nil }
            .sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }
            .prefix(limit)
        for folder in folders { adopt(folder: folder) }
        SharedData.defaultsGroup?.set(build, forKey: Self.adoptedBuildKey)
        Self.logger.info("🔎 [folder changes] tracking \(LogRedaction.text(folders.count), privacy: .public) of \(LogRedaction.text(collector.folders.count), privacy: .public) folders already on this Mac")
    }

    // MARK: - Listing

    private static func list(remote: String, path: String) async -> Result<[RemoteFile], Error> {
        await withCheckedContinuation { continuation in
            var collected: [RemoteFile] = []
            var resumed = false
            RemoteFiles.loadStreaming(remote: remote, path: URL(string: path)) { error, files in
                guard !resumed else { return }
                if let error {
                    resumed = true
                    continuation.resume(returning: .failure(error))
                } else if files.isEmpty {
                    resumed = true
                    continuation.resume(returning: .success(collected))
                } else {
                    collected.append(contentsOf: files)
                }
            }
        }
    }
}

/// Collects the folder identifiers from the materialized-items enumerator.
private final class MaterializedFolderCollector: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    private(set) var folders: [String] = []
    private(set) var succeeded = true
    private var continuation: CheckedContinuation<NSFileProviderPage?, Never>?

    func enumerate(_ enumerator: NSFileProviderEnumerator, page: NSFileProviderPage) async -> NSFileProviderPage? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            enumerator.enumerateItems(for: self, startingAt: page)
        }
    }

    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) {
        for item in updatedItems where item.contentType?.conforms(to: .folder) == true {
            let id = item.itemIdentifier
            if id != .rootContainer && id != .workingSet && id != .trashContainer {
                folders.append(id.rawValue)
            }
        }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        continuation?.resume(returning: nextPage)
        continuation = nil
    }

    func finishEnumeratingWithError(_ error: Error) {
        succeeded = false
        continuation?.resume(returning: nil)
        continuation = nil
    }
}
