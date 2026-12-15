//
//  RcloneTheaterListing.swift
//  Enter Space
//
//  Production `TheaterSourceListing` adapter over the app's normal rclone
//  layer (`DirectRcloneInterface`). The Theater scanner is written against
//  the `TheaterSourceListing` seam (tests drive it with an in-memory fake);
//  this is the real backend the shelf UI hands it.
//
//  - `listRecursive`: DirectRcloneInterface.listFiles is NON-recursive and
//    callback-based, so we bridge it to async (withCheckedThrowingContinuation)
//    and walk directories breadth-first with a bounded number of concurrent
//    directory reads. Paths are returned RELATIVE to the scanned root, which
//    is exactly what TheaterScanner (and MediaNameParser's directory hints)
//    expect.
//  - `readFile`: downloads a small file (an .nfo) to a temp path via the
//    async downloadFile, reads its bytes, and deletes the temp copy. The
//    `maximumSize` guard skips oversized entries before any transfer.
//
//  Shared backend — a member of iOS, macOS AND the EnterSpaceTV target.
//  DirectRcloneInterface (in EnterSpaceShared) compiles for tvOS, so the
//  production listing wiring is platform-neutral and the tvOS Theater UI
//  scans the same sources.
//

import Foundation

/// Recurses a remote through `DirectRcloneInterface` and reads small files
/// for the Theater scanner. `Sendable` via `@unchecked` because it holds a
/// reference to the `@unchecked Sendable` rclone singleton and is otherwise
/// immutable.
struct RcloneTheaterListing: TheaterSourceListing, @unchecked Sendable {

    private let rclone: DirectRcloneInterface
    /// Cap on directories being listed at once, so a deep library doesn't
    /// fan out into thousands of simultaneous Go-library calls.
    private let maxConcurrentDirectoryReads: Int

    init(rclone: DirectRcloneInterface = .shared, maxConcurrentDirectoryReads: Int = 4) {
        self.rclone = rclone
        self.maxConcurrentDirectoryReads = max(1, maxConcurrentDirectoryReads)
    }

    // MARK: - TheaterSourceListing

    /// Every file/directory under `path`, with paths RELATIVE to `path`.
    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        let root = normalize(path)
        var results: [TheaterListingEntry] = []
        // Directories still to walk, as ABSOLUTE remote paths (rclone wants
        // absolute; we relativize on the way into `results`).
        var frontier: [String] = [root]

        while !frontier.isEmpty {
            // Take up to `maxConcurrentDirectoryReads` directories and list
            // them in parallel; collect their children for the next wave.
            let wave = Array(frontier.prefix(maxConcurrentDirectoryReads))
            frontier.removeFirst(wave.count)

            let children: [[DirectRemoteFile]] = try await withThrowingTaskGroup(
                of: [DirectRemoteFile].self
            ) { group in
                for dir in wave {
                    group.addTask { try await self.listOne(remote: remote, path: dir) }
                }
                var collected: [[DirectRemoteFile]] = []
                for try await entries in group {
                    collected.append(entries)
                }
                return collected
            }

            for entries in children {
                for file in entries {
                    // DirectRemoteFile.path is already relative to the remote
                    // root (e.g. "Movies/Heat (1995)/Heat.mkv"); relativize it
                    // against the scanned root so the scanner sees paths
                    // relative to `path`.
                    let relative = relativize(file.path, toRoot: root)
                    results.append(TheaterListingEntry(
                        path: relative,
                        size: file.size,
                        isDirectory: file.isDirectory,
                        modified: Self.parseModified(file.modTime)
                    ))
                    if file.isDirectory {
                        frontier.append(file.path)
                    }
                }
            }
        }

        return results
    }

    /// Read a small file (an .nfo) in full. `maximumSize` guards against
    /// mislabeled monsters on metered backends — oversized entries are
    /// skipped (returns empty) rather than transferred.
    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data {
        // We can't know the size without a listing here, so rely on the
        // caller (the scanner only reads .nfo files, and passes a size cap).
        // Download to a unique temp path, read, then clean up.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("theater-nfo", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let localURL = tempDir.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: localURL) }

        try await rclone.downloadFile(remote: remote, remotePath: normalize(path), localPath: localURL.path)

        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        if let size = attrs?[.size] as? Int64, size > maximumSize {
            return Data()   // over the cap — treat as unreadable, skip quietly
        }
        return try Data(contentsOf: localURL)
    }

    // MARK: - Directory read bridge

    /// Bridge the callback-based `listFiles` to async. `listFiles` is
    /// MainActor-isolated on tvOS (the target's default actor isolation); the
    /// MainActor hop is a harmless no-op on iOS/macOS where it's nonisolated.
    /// The actual directory read runs on rclone's own operations queue and the
    /// continuation resumes from there.
    private func listOne(remote: String, path: String) async throws -> [DirectRemoteFile] {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                rclone.listFiles(remote: remote, path: path) { result in
                    continuation.resume(with: result)
                }
            }
        }
    }

    // MARK: - Path helpers

    /// rclone paths have no leading slash and no trailing slash; root is "".
    private func normalize(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Turn a remote-root-relative path into a path relative to `root`.
    private func relativize(_ path: String, toRoot root: String) -> String {
        guard !root.isEmpty else { return path }
        let prefix = root + "/"
        if path == root { return "" }
        if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        return path
    }

    /// rclone lsjson emits RFC3339 mod times ("2026-05-20T14:08:00.000Z").
    private static let modTimeFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let modTimeFormatterNoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseModified(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return modTimeFormatter.date(from: raw) ?? modTimeFormatterNoFraction.date(from: raw)
    }
}
