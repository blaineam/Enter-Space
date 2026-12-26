//
//  MediaMirrorListings.swift
//  EnterSpaceShared
//
//  Listing wrappers that make a mirrored folder look like ONE folder to the
//  Photos and Theater scanners.
//
//  `listRecursive` on a group's primary lists EVERY mirror concurrently and
//  merges them (`MediaMirrorMerge`) into primary-side paths, so each file is
//  indexed once no matter how many copies exist, and items that only exist
//  on a mirror (the primary is the partial one) still show up.
//
//  A mirror that can't be listed right now (left the LAN) is replaced by its
//  LAST SUCCESSFUL listing — never by "empty". Treating an unreachable
//  mirror as empty would make the scanners prune every item only it holds,
//  and they'd flicker back in at home. Only when no root can be listed and
//  no snapshot exists does the listing throw, exactly as before.
//
//  Reads (`readPrefix` / `readFile`) go to the router's best candidate and
//  fail over to the next on error.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import CryptoKit

// MARK: - Snapshot store

/// Last successful listing per mirror root, compact JSON in the app-group
/// caches. Only kept for roots that belong to a mirror group.
nonisolated final class MediaMirrorSnapshotStore: @unchecked Sendable {

    static let shared = MediaMirrorSnapshotStore()

    private struct Row: Codable {
        var p: String       // relative path
        var s: Int64        // size
        var m: Double?      // modified, seconds since 1970
        var d: Bool?        // directory
    }

    private let directory: URL?
    private let lock = NSLock()

    init(directory: URL? = MediaMirrorRouter.defaultCacheDirectory()) {
        self.directory = directory
    }

    private func url(for root: MediaMirrorRoot) -> URL? {
        let digest = SHA256.hash(data: Data(root.id.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent("listing-\(digest).json")
    }

    func save(_ records: [MediaMirrorFileRecord], for root: MediaMirrorRoot) {
        guard let url = url(for: root) else { return }
        let rows = records.map {
            Row(p: $0.relativePath, s: $0.size, m: $0.modified?.timeIntervalSince1970,
                d: $0.isDirectory ? true : nil)
        }
        guard let data = try? JSONEncoder().encode(rows) else { return }
        lock.lock(); defer { lock.unlock() }
        try? data.write(to: url, options: .atomic)
    }

    func load(for root: MediaMirrorRoot) -> [MediaMirrorFileRecord]? {
        guard let url = url(for: root) else { return nil }
        lock.lock()
        let data = try? Data(contentsOf: url)
        lock.unlock()
        guard let data, let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return rows.map {
            MediaMirrorFileRecord(relativePath: $0.p, size: $0.s,
                                  modified: $0.m.map(Date.init(timeIntervalSince1970:)),
                                  isDirectory: $0.d ?? false)
        }
    }
}

// MARK: - Shared multi-root listing

nonisolated enum MediaMirrorListingCore {

    /// One root's contribution: fresh records (and the backend's own entries,
    /// for carrying extra fields through), or a snapshot, or nothing.
    struct RootListing<Entry: Sendable>: Sendable {
        var records: [MediaMirrorFileRecord]?
        /// Backend entries parallel to `records` (empty for a snapshot).
        var entries: [Entry]
        var error: Error?
    }

    /// List every root of `group` concurrently.
    static func listAll<Entry: Sendable>(
        group: MediaMirrorGroup,
        router: MediaMirrorRouter,
        snapshots: MediaMirrorSnapshotStore,
        list: @escaping @Sendable (MediaMirrorRoot) async throws -> [Entry],
        record: @escaping @Sendable (MediaMirrorRoot, Entry) -> MediaMirrorFileRecord?
    ) async -> [RootListing<Entry>] {
        let roots = group.roots
        var results = [RootListing<Entry>](repeating: RootListing(records: nil, entries: [], error: nil),
                                           count: roots.count)
        await withTaskGroup(of: (Int, RootListing<Entry>).self) { tasks in
            for (index, root) in roots.enumerated() {
                tasks.addTask {
                    // Quick reachability check first. A recursive listing of
                    // an unreachable LAN host can hang until the backend's own
                    // timeout (a minute or more); a stat probe gives up in
                    // seconds. A copy that can't be reached right now
                    // contributes its last known listing instead.
                    guard await router.ensureReachable(root) else {
                        return (index, RootListing(records: snapshots.load(for: root), entries: [],
                                                   error: URLError(.cannotConnectToHost)))
                    }
                    do {
                        let listed = try await list(root)
                        var records: [MediaMirrorFileRecord] = []
                        var entries: [Entry] = []
                        records.reserveCapacity(listed.count)
                        entries.reserveCapacity(listed.count)
                        for entry in listed {
                            guard let r = record(root, entry) else { continue }
                            records.append(r)
                            entries.append(entry)
                        }
                        router.reportSuccess(remote: root.remote, latency: nil)
                        snapshots.save(records, for: root)
                        return (index, RootListing(records: records, entries: entries, error: nil))
                    } catch {
                        if !(error is CancellationError) {
                            router.health.recordFailure(root.remote)
                        }
                        return (index, RootListing(records: snapshots.load(for: root), entries: [],
                                                   error: error))
                    }
                }
            }
            for await (index, listing) in tasks { results[index] = listing }
        }
        return results
    }

    /// Run `body` against each candidate location for (remote, path) until
    /// one succeeds; failures demote that remote.
    static func withFailover<T: Sendable>(
        remote: String, path: String, router: MediaMirrorRouter,
        _ body: @Sendable (MediaMirrorLocation) async throws -> T
    ) async throws -> T {
        let candidates = router.candidates(remote: remote, path: path)
        var lastError: Error = URLError(.cannotConnectToHost)
        for candidate in candidates {
            do {
                let value = try await body(candidate)
                if candidates.count > 1 { router.reportSuccess(remote: candidate.remote, latency: nil) }
                return value
            } catch {
                if error is CancellationError || Task.isCancelled { throw error }
                if candidates.count > 1 { router.reportFailure(remote: candidate.remote) }
                lastError = error
            }
        }
        throw lastError
    }
}

// MARK: - Photos

/// `MediaSourceListing` over a possibly-mirrored Photos folder.
nonisolated struct MirroredMediaSourceListing: MediaSourceListing {
    let base: MediaSourceListing
    var router: MediaMirrorRouter = .shared
    var config: MediaMirrorConfigStore = .shared
    var snapshots: MediaMirrorSnapshotStore = .shared
    var domain: MediaMirrorDomain = .photos

    func listRecursive(remote: String, path: String) async throws -> [MediaSourceListingEntry] {
        guard let group = config.group(primaryRemote: remote, path: path, domain: domain),
              !group.mirrors.isEmpty else {
            return try await base.listRecursive(remote: remote, path: path)
        }
        let base = self.base
        let roots = await MediaMirrorListingCore.listAll(
            group: group, router: router, snapshots: snapshots,
            list: { root in try await base.listRecursive(remote: root.remote, path: root.path) },
            record: { root, entry in
                guard !entry.isDir, let rel = root.relativePath(of: entry.path), !rel.isEmpty else { return nil }
                return MediaMirrorFileRecord(relativePath: rel, size: entry.size, modified: entry.modTime)
            })

        if roots.allSatisfy({ $0.records == nil }) {
            throw roots.first?.error ?? URLError(.cannotConnectToHost)
        }

        let merged = MediaMirrorMerge.merge(listings: roots.map(\.records),
                                            rootIDs: group.roots.map(\.id))
        router.updateAvailability(merged.availability, for: group)

        return merged.files.compactMap { file in
            guard !file.isDirectory else { return nil }
            let full = group.primary.fullPath(of: file.relativePath)
            let name = file.relativePath.split(separator: "/").last.map(String.init) ?? file.relativePath
            // Carry the backend's MIME type when the winning copy was fresh.
            let source = roots[file.rootIndex].entries
            let mime = source.indices.contains(file.entryIndex) ? source[file.entryIndex].mimeType : nil
            return MediaSourceListingEntry(path: full, name: name, size: file.size,
                                           modTime: file.modified, mimeType: mime, isDir: false)
        }
    }

    func readPrefix(remote: String, path: String, maxBytes: Int) async throws -> Data {
        let base = self.base
        return try await MediaMirrorListingCore.withFailover(remote: remote, path: path, router: router) { loc in
            try await base.readPrefix(remote: loc.remote, path: loc.path, maxBytes: maxBytes)
        }
    }
}

// MARK: - Theater

/// `TheaterSourceListing` over a possibly-mirrored Theater folder. Theater
/// listings are root-relative; reads take remote-root-relative paths.
nonisolated struct MirroredTheaterListing: TheaterSourceListing {
    let base: TheaterSourceListing
    var router: MediaMirrorRouter = .shared
    var config: MediaMirrorConfigStore = .shared
    var snapshots: MediaMirrorSnapshotStore = .shared
    var domain: MediaMirrorDomain = .theater
    #if os(tvOS)
    /// Called when a copy could be neither listed nor replaced by its last
    /// listing, so the result may be missing what only that copy holds.
    var onUnreadableCopy: (@Sendable (any Error) -> Void)?
    #endif

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        guard let group = config.group(primaryRemote: remote, path: path, domain: domain),
              !group.mirrors.isEmpty else {
            return try await base.listRecursive(remote: remote, path: path)
        }
        let base = self.base
        let roots = await MediaMirrorListingCore.listAll(
            group: group, router: router, snapshots: snapshots,
            list: { root in try await base.listRecursive(remote: root.remote, path: root.path) },
            record: { _, entry in
                MediaMirrorFileRecord(relativePath: MediaMirrorRoot.normalizedPath(entry.path),
                                      size: entry.size, modified: entry.modified,
                                      isDirectory: entry.isDirectory)
            })

        if roots.allSatisfy({ $0.records == nil }) {
            throw roots.first?.error ?? URLError(.cannotConnectToHost)
        }
        #if os(tvOS)
        if let unreadable = roots.first(where: { $0.records == nil }) {
            onUnreadableCopy?(unreadable.error ?? URLError(.cannotConnectToHost))
        }
        #endif

        let merged = MediaMirrorMerge.merge(listings: roots.map(\.records),
                                            rootIDs: group.roots.map(\.id))
        router.updateAvailability(merged.availability, for: group)

        return merged.files.map {
            TheaterListingEntry(path: $0.relativePath, size: $0.size,
                                isDirectory: $0.isDirectory, modified: $0.modified)
        }
    }

    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data {
        let base = self.base
        return try await MediaMirrorListingCore.withFailover(remote: remote, path: path, router: router) { loc in
            try await base.readFile(remote: loc.remote, path: loc.path, maximumSize: maximumSize)
        }
    }
}

#endif
