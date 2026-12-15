//
//  OfflineServing.swift
//  EnterSpaceFiles
//
//  Serving the Files app / Finder from the Keep Offline mirrors when a remote
//  cannot be reached. Read-only: listings and file contents.
//
//  The rules (the decisions themselves are FileProviderLogic's, unit tested):
//    - Only after the remote was tried and could not be REACHED. A remote
//      that answers "not found" or "sign in again" is believed. (There is no
//      "the device looks offline, skip the remote" shortcut: a remote on the
//      local network or on this device works with no internet path.)
//    - Identifiers are the ones the online listing uses: the container's own
//      identifier plus the child's name, so the system sees the same items.
//    - A folder the system already holds is answered with its last complete
//      listing plus what the mirror adds. A PARTIAL listing (mirror only) is
//      given only for a folder the system has never been given a listing of;
//      otherwise the listing fails as before and the system keeps what it has.
//      See FolderChangeStore, "Folders the system holds a listing of".
//    - File contents are decrypted chunk by chunk into the provider's temp
//      file, one file at a time on iOS.
//

@preconcurrency import FileProvider
import Network
import os.log

private typealias OSLogger = os.Logger

/// Stands between a folder's remote listing and the system while the Keep
/// Offline mirrors could answer instead. Whichever side speaks first owns the
/// enumeration; the other is dropped. An unreachable remote can take minutes to
/// give up (rclone retries), far longer than anyone waits on a folder.
final class OfflineRaceObserver: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    enum Side { case remote, offline }

    let real: NSFileProviderEnumerationObserver
    private let lock = NSLock()
    private var owner: Side?

    init(real: NSFileProviderEnumerationObserver) {
        self.real = real
    }

    /// Take the enumeration for `side` if nobody has it. True when `side` owns it.
    func claim(_ side: Side) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if owner == nil { owner = side }
        return owner == side
    }

    var servedOffline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return owner == .offline
    }

    // The remote listing talks through these.
    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) {
        if claim(.remote) { real.didEnumerate(updatedItems) }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if claim(.remote) { real.finishEnumerating(upTo: nextPage) }
    }

    func finishEnumeratingWithError(_ error: Error) {
        if claim(.remote) { real.finishEnumeratingWithError(error) }
    }
}

enum OfflineServing {

    /// How long a remote gets to start answering before a folder or file that
    /// is kept offline is served from its mirror instead. Short when the device
    /// has no network path at all: only a remote on this device or the local
    /// network can still answer then, and those answer at once.
    static var remoteGrace: TimeInterval {
        NetworkPath.shared.hasNoPath ? 1.5 : 8
    }

    /// Whether the device reports no usable network path. False until the
    /// monitor has reported, so an unknown state gets the long grace.
    final class NetworkPath: @unchecked Sendable {
        static let shared = NetworkPath()
        private let monitor = NWPathMonitor()
        private let lock = NSLock()
        private var unsatisfied = false

        private init() {
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                self.lock.lock()
                self.unsatisfied = path.status == .unsatisfied
                self.lock.unlock()
            }
            monitor.start(queue: DispatchQueue(label: "es.fpe.network-path", qos: .utility))
        }

        var hasNoPath: Bool {
            lock.lock()
            defer { lock.unlock() }
            return unsatisfied
        }
    }

    private static let logger = OSLogger(subsystem: "com.blainemiller.ReSpace.FPE", category: "OfflineServing")

    /// One mirror decrypt at a time on iOS: each holds a 4 MiB plaintext chunk,
    /// and the extension is killed at 21 MB.
    private static let decryptGate = DispatchSemaphore(value: 1)

    /// Where the grace timers and the mirror work run. Deliberately NOT Swift
    /// concurrency: the extension's blocking rclone calls sit on the
    /// cooperative pool's threads, and with enough of them stuck on an
    /// unreachable remote a `Task.sleep` there does not wake up until they give
    /// up, minutes later (seen in the end-to-end suite).
    static let queue = DispatchQueue(label: "es.fpe.offline-serving", qos: .userInitiated, attributes: .concurrent)

    // MARK: - Remotes that did not answer (see FileProviderLogic.ReachabilityMemory)

    private static let memoryLock = NSLock()
    private static var memory = FileProviderLogic.ReachabilityMemory()

    static func noteUnreachable(_ remote: String) {
        memoryLock.withLock { memory.noteUnreachable(remote, now: Date()) }
    }

    static func noteSlow(_ remote: String) {
        memoryLock.withLock { memory.noteSlow(remote, now: Date()) }
    }

    static func noteReachable(_ remote: String) {
        memoryLock.withLock { memory.noteReachable(remote) }
    }

    static func answeredRecently(_ remote: String) -> Bool {
        memoryLock.withLock { memory.answeredRecently(remote, now: Date()) }
    }

    static func isUnreachable(_ remote: String) -> Bool {
        memoryLock.withLock { memory.isUnreachable(remote, now: Date()) }
    }

    static func isSuspect(_ remote: String) -> Bool {
        memoryLock.withLock { memory.isSuspect(remote, now: Date()) }
    }

    /// Run `body` on `queue` once the remote's grace period has passed.
    static func afterGrace(_ body: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + remoteGrace, execute: body)
    }

    // MARK: - Listing

    /// The folder's offline listing, or nil when it must fail as before.
    /// `container` is the folder's item identifier ("<remote>/<path>").
    static func folderEntries(container: String, remote: String, path: String,
                              reader: OfflineMirrorReader = .shared,
                              tracker: FolderChangeTracker = .shared) -> [String: FolderChangeLogic.Entry]? {
        guard reader.mayServe(remote: remote, path: path) else { return nil }
        guard let listed = reader.listing(remote: remote, folderPath: path) else {
            logger.notice("📴 no offline listing: a pin covers or sits below this folder but its mirror has nothing readable")
            return nil
        }
        var mirror: [String: FolderChangeLogic.Entry] = [:]
        for item in listed where !item.name.isEmpty && !FileProviderLogic.isInternalFile(item.name) {
            mirror[item.name] = FolderChangeLogic.Entry(isDir: item.isDir, modTime: item.modTime, size: item.size)
        }
        let snapshot = tracker.snapshot(container)
        let mayHold = tracker.systemMayHoldListing(container)
        let entries = FileProviderLogic.offlineFolderListing(mirror: mirror, snapshot: snapshot, systemMayHoldListing: mayHold)
        if entries == nil {
            logger.notice("📴 no offline listing: \(LogRedaction.text(mirror.count), privacy: .public) mirrored children, no stored listing, and the system may already hold this folder")
        }
        return entries
    }

    /// Hand the system the offline listing of `container`. False when there is
    /// none to give (the caller then reports the original failure).
    static func enumerate(container: String, remote: String, path: String,
                          observer: NSFileProviderEnumerationObserver,
                          startOffset: Int, pageSize: Int, openedByUser: Bool,
                          pageToken: (Int) -> NSFileProviderPage) -> Bool {
        guard let entries = folderEntries(container: container, remote: remote, path: path) else { return false }

        var cursor = FileProviderLogic.PageCursor(startOffset: startOffset, pageSize: pageSize)
        var pending: [FileProviderItem] = []
        pending.reserveCapacity(100)
        nameLoop: for name in entries.keys.sorted() {
            switch cursor.step(name: name) {
            case .skip: continue
            case .pageFull: break nameLoop
            case .emit: break
            }
            guard let entry = entries[name] else { continue }
            let identifier = FileProviderLogic.childIdentifier(container: container, name: name)
            // What the system is told is what later lookups must answer.
            FileProviderExtension.cacheItem(identifier: identifier, isDir: entry.isDir, modTime: entry.modTime, size: entry.size)
            pending.append(FileProviderItem(identifier: NSFileProviderItemIdentifier(identifier), isDirectory: entry.isDir,
                                            modificationDate: entry.modTime, size: entry.size))
            if pending.count >= 100 {
                observer.didEnumerate(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        if !pending.isEmpty { observer.didEnumerate(pending) }

        if let next = cursor.nextOffset {
            observer.finishEnumerating(upTo: pageToken(next))
        } else {
            // The system now holds exactly this listing: remember it, so the
            // next check against the service reports what differs (including
            // what the service has that the mirror did not).
            // Recorded as recently active whoever asked: the folder is checked
            // against the service every 30 seconds for a while, so what the
            // mirrors do not hold shows up soon after the remote is back.
            if startOffset == 0 {
                FolderChangeTracker.shared.recordListing(folder: container, entries: entries, openedByUser: true)
            }
            FolderChangeTracker.shared.markListed(container)
            observer.finishEnumerating(upTo: nil)
        }
        logger.notice("📴 served \(LogRedaction.text(cursor.emitted), privacy: .public) items offline for a folder (offset \(LogRedaction.text(startOffset), privacy: .public))")
        return true
    }

    // MARK: - Items

    /// The item for a mirrored file, for lookups the listing cache cannot answer.
    static func item(for identifier: NSFileProviderItemIdentifier, remote: String, path: String,
                     reader: OfflineMirrorReader = .shared) -> FileProviderItem? {
        guard let file = reader.file(remote: remote, path: path) else { return nil }
        return FileProviderItem(identifier: identifier, isDirectory: false,
                                modificationDate: file.entry.modTime, size: file.entry.size)
    }

    // MARK: - Contents

    /// Decrypt the mirrored copy of (remote, path) into `destination`. nil when
    /// the mirrors hold no such file. The returned item describes the bytes
    /// written (the mirror's version, which may be older than the one listed).
    static func fetch(identifier: NSFileProviderItemIdentifier, remote: String, path: String,
                      destination: URL, progress: Progress,
                      reader: OfflineMirrorReader = .shared) throws -> FileProviderItem? {
        guard let file = reader.file(remote: remote, path: path) else { return nil }
        #if os(iOS)
        decryptGate.wait()
        defer { decryptGate.signal() }
        #endif
        let total = max(file.entry.size, 1)
        let written = try reader.write(file, to: destination) { done in
            progress.completedUnitCount = min(progress.totalUnitCount, progress.totalUnitCount * done / total)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)

        let modTime = file.entry.modTime
        let raw = identifier.rawValue
        // The system is about to hold the MIRROR's version of this file. If
        // that is not the version last listed, the folder's stored listing must
        // say so too: otherwise the next check finds "nothing changed" against
        // the service and the older copy stays for good.
        let previous = FileProviderExtension.getCachedItem(identifier: raw)
        if previous?.modTime != modTime, let parent = FileProviderLogic.parentIdentifier(of: raw) {
            let name = (raw as NSString).lastPathComponent
            FolderChangeTracker.shared.noteServedOffline(folder: parent, name: name,
                                                         entry: FolderChangeLogic.Entry(isDir: false, modTime: modTime, size: written))
        }
        FileProviderExtension.cacheItem(identifier: raw, isDir: false, modTime: modTime, size: written)
        logger.notice("📴 served a file offline from its mirror (\(LogRedaction.text(written), privacy: .public) bytes)")
        return FileProviderItem(identifier: identifier, isDirectory: false, modificationDate: modTime, size: written)
    }
}
