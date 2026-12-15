//
//  FolderChangeStore.swift
//  EnterSpaceShared
//
//  Storage for the File Provider's FolderChangeTracker: the per-folder
//  tracking records (index.json) and the last listing of each folder
//  (<sha256 prefix>.json), in a directory the caller chooses (the app group's
//  Library/Application Support/fpe-folder-snapshots in the extension, a temp
//  directory in tests). The decisions are FolderChangeLogic's; the tracker
//  owns listing and the FileProvider types.
//

import CryptoKit
import Foundation

nonisolated final class FolderChangeStore: @unchecked Sendable {

    typealias Entry = FolderChangeLogic.Entry
    typealias Record = FolderChangeLogic.Record

    private struct Snapshot: Codable {
        var folder: String
        var entries: [String: Entry]
    }

    /// Larger listings are not remembered (and their records are dropped).
    let maxEntries: Int
    /// Least recently active folders past this are forgotten.
    let maxFolders: Int

    private let directory: URL?
    private let lock = NSLock()
    private var records: [String: Record] = [:]
    private var loaded = false

    init(directory: URL?, maxEntries: Int = 5_000, maxFolders: Int = 1_000) {
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        self.directory = directory
        self.maxEntries = maxEntries
        self.maxFolders = maxFolders
    }

    // MARK: - Records

    /// A complete listing: remember it and mark the folder checked.
    func recordListing(folder: String, entries: [String: Entry], openedByUser: Bool, now: Date) {
        guard entries.count <= maxEntries else { return }
        writeSnapshot(folder: folder, entries: entries)
        withRecords { records in
            records[folder] = FolderChangeLogic.recordAfterListing(existing: records[folder], now: now, openedByUser: openedByUser)
        }
    }

    /// The user asked for a refresh: check it at the next opportunity.
    func requestRefresh(folder: String, now: Date) {
        withRecords { records in
            records[folder] = FolderChangeLogic.recordAfterRefreshRequest(existing: records[folder], now: now)
        }
    }

    /// Check the most recently active folders at the next opportunity.
    @discardableResult
    func requestRefreshAll(now: Date, cap: Int = 50) -> Int {
        var marked = 0
        withRecords { records in
            marked = FolderChangeLogic.forceRecentlyActive(records: &records, now: now, cap: cap)
        }
        return marked
    }

    /// Track a folder the system already holds but we never listed.
    func adopt(folder: String, now: Date) {
        withRecords { records in
            if records[folder] == nil {
                records[folder] = Record(scannedAt: .distantPast, activeAt: now.addingTimeInterval(FolderChangeLogic.idleActivity), forced: false, hasSnapshot: false)
            }
        }
    }

    func isTracked(_ folder: String) -> Bool {
        withRecords { $0[folder] != nil }
    }

    func hasSnapshot(_ folder: String) -> Bool {
        withRecords { $0[folder]?.hasSnapshot == true }
    }

    func record(_ folder: String) -> Record? {
        withRecords { $0[folder] }
    }

    func dueFolders(now: Date, limit: Int) -> [String] {
        let snapshot = withRecords { $0 }
        return FolderChangeLogic.dueFolders(records: snapshot, now: now, limit: limit)
    }

    /// A re-list failed: not forced any more, and not due again until its interval passes.
    func listingFailed(_ folder: String, now: Date) {
        withRecords { records in
            records[folder]?.forced = false
            records[folder]?.scannedAt = now
        }
    }

    /// The tracker's records live in the app group and outlive the system's own
    /// database: after the Files domain is removed and added again the system holds
    /// none of these folders, yet the tracker kept reporting changes inside them.
    /// The system could not place such an item (no parent) and kept it pending
    /// forever, which showed as endless syncing. Call this when the domain is removed.
    static func clearAllOnDisk(directory: URL?) {
        guard let directory else { return }
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: url)
        }
    }

    func forget(_ folder: String) {
        withRecords { $0[folder] = nil }
        removeSnapshot(folder)
    }

    /// Stop tracking every folder of a remote that no longer exists.
    func forget(remote: String) {
        let folders: [String] = withRecords { records in
            records.keys.filter { $0 == remote || $0.hasPrefix("\(remote)/") }
        }
        for folder in folders { forget(folder) }
    }

    /// Apply a re-list's result: keep the new listing (unless too big) and move
    /// the records (deleted folders stop being tracked, with their subtrees).
    func commit(folder: String, entries: [String: Entry], diffIsEmpty: Bool, deletedIdentifiers: [String], now: Date) {
        let tooBig = entries.count > maxEntries
        if !tooBig { writeSnapshot(folder: folder, entries: entries) }
        let untracked: [String] = withRecords { records in
            FolderChangeLogic.applyCommit(records: &records, folder: folder, now: now,
                                          diffIsEmpty: diffIsEmpty, tooBig: tooBig,
                                          deletedIdentifiers: deletedIdentifiers)
        }
        if tooBig { removeSnapshot(folder) }
        for folder in untracked { removeSnapshot(folder) }
    }

    // MARK: - Folders the system holds a listing of
    //
    // Serving a folder from the Keep Offline mirrors gives the system a PARTIAL
    // listing: only what is pinned. A complete enumeration replaces whatever
    // the system held for that folder, so handing a partial one to a folder it
    // already knows would make it drop every unpinned child (and its downloaded
    // copy). A partial listing is therefore only allowed for a folder the system
    // has never been given a listing of.
    //
    // `listed-folders.bin` is that knowledge: 8 bytes (a SHA-256 prefix) per
    // folder whose complete listing was handed to the system, append-only.
    // `listed-folders.seeded` says the file is COMPLETE: it was seeded from the
    // system's own list of materialized folders (or the domain was new). Until
    // the marker exists every folder is assumed held. Both files live in the
    // tracker's directory, so removing the domain (`clearAllOnDisk`) clears
    // them with everything else.

    /// Past this many folders the set stops being trusted rather than growing.
    static let maxListedFolders = 500_000

    private var listedURL: URL? { directory?.appendingPathComponent("listed-folders.bin") }
    private var listedSeededURL: URL? { directory?.appendingPathComponent("listed-folders.seeded") }
    private let listedLock = NSLock()

    static func listedKey(_ folder: String) -> UInt64 {
        SHA256.hash(data: Data(folder.utf8)).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    /// Calls `body` with each stored key until it returns false.
    private func forEachListedKey(_ body: (UInt64) -> Bool) {
        guard let url = listedURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return }
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset + 8 <= raw.count {
                if !body(UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))) { return }
                offset += 8
            }
        }
    }

    private func listedContains(_ key: UInt64) -> Bool {
        var found = false
        forEachListedKey { stored in
            found = stored == key
            return !found
        }
        return found
    }

    /// A complete listing of `folder` was handed to the system.
    func markListed(_ folder: String) {
        markListed([folder])
    }

    func markListed(_ folders: [String]) {
        guard let url = listedURL else { return }
        listedLock.lock()
        defer { listedLock.unlock() }
        // One folder (every listing): scan the file. Many (the seed): read the
        // keys once, rather than scanning the file once per folder.
        var known = Set<UInt64>()
        if folders.count > 4 {
            forEachListedKey { known.insert($0); return true }
        }
        var addition = Data()
        var adding = Set<UInt64>()
        for folder in folders {
            let key = Self.listedKey(folder)
            guard adding.insert(key).inserted else { continue }   // twice in this batch
            let isNew = folders.count > 4 ? !known.contains(key) : !listedContains(key)
            if isNew { withUnsafeBytes(of: key.bigEndian) { addition.append(contentsOf: $0) } }
        }
        guard !addition.isEmpty else { return }
        let fm = FileManager.default
        let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        if (size + addition.count) / 8 > Self.maxListedFolders {
            // Too many to keep checking: stop trusting the set (every folder is
            // then assumed held, the safe answer).
            if let marker = listedSeededURL { try? fm.removeItem(at: marker) }
            return
        }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: addition)
    }

    /// The listed set is complete from here on: `held` is every folder the
    /// system holds right now (nothing, for a new domain).
    func seedListed(held: [String]) {
        markListed(held)
        guard let marker = listedSeededURL else { return }
        FileManager.default.createFile(atPath: marker.path, contents: nil)
    }

    var listedSetIsSeeded: Bool {
        guard let marker = listedSeededURL else { return false }
        return FileManager.default.fileExists(atPath: marker.path)
    }

    /// False only when it is KNOWN that the system was never given a listing of
    /// `folder`. Unknown (not seeded, no storage) answers true.
    func systemMayHoldListing(_ folder: String) -> Bool {
        listedLock.lock()
        defer { listedLock.unlock() }
        guard listedSetIsSeeded else { return true }
        return listedContains(Self.listedKey(folder))
    }

    /// See FolderChangeTracker.noteServedOffline.
    func noteServedOffline(folder: String, name: String, entry: Entry, now: Date) {
        if var entries = snapshot(folder) {
            guard entries[name] != entry else { return }
            entries[name] = entry
            writeSnapshot(folder: folder, entries: entries)
            // Check it soon: the service very likely has something newer.
            withRecords { records in
                records[folder]?.scannedAt = .distantPast
            }
        } else {
            adopt(folder: folder, now: now)
        }
    }

    // MARK: - Snapshots

    /// The last listing of `folder`, if one is stored (and really is that folder's).
    func snapshot(_ folder: String) -> [String: Entry]? {
        guard let url = snapshotURL(folder),
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.folder == folder else { return nil }
        return snapshot.entries
    }

    func snapshotURL(_ folder: String) -> URL? {
        let digest = SHA256.hash(data: Data(folder.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent("\(digest).json")
    }

    private func writeSnapshot(folder: String, entries: [String: Entry]) {
        guard let url = snapshotURL(folder), let data = try? JSONEncoder().encode(Snapshot(folder: folder, entries: entries)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func removeSnapshot(_ folder: String) {
        guard let url = snapshotURL(folder) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Index

    private var indexURL: URL? { directory?.appendingPathComponent("index.json") }

    /// Every record change goes through here: loads the index once, applies
    /// `body`, evicts the least recently active folders past `maxFolders`
    /// (snapshots included), and writes the index back.
    private func withRecords<T>(_ body: (inout [String: Record]) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            loaded = true
            if let url = indexURL,
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
                records = decoded
            }
        }
        let result = body(&records)
        if records.count > maxFolders {
            let evicted = records.sorted { $0.value.activeAt < $1.value.activeAt }.prefix(records.count - maxFolders).map(\.key)
            for key in evicted {
                records[key] = nil
                if let url = snapshotURL(key) { try? FileManager.default.removeItem(at: url) }
            }
        }
        if let url = indexURL, let data = try? JSONEncoder().encode(records) {
            try? data.write(to: url, options: .atomic)
        }
        return result
    }
}
