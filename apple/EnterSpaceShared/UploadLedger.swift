//
//  UploadLedger.swift
//  EnterSpaceShared
//
//  A record of what the File Provider extension has really stored on the
//  remote, readable by other apps in the shared App Group (Sami uses it to
//  decide whether a backup written through Files may be trusted).
//
//  Written to be safe in a suspended extension: NO SQLite and no lock held
//  across calls (a held WAL connection in an App Group container is what
//  RunningBoard kills with 0xdead10cc). Each entry is its own small JSON file,
//  replaced atomically (temp file + rename), so writers never contend and a
//  reader sees either the old entry or the new one, never half of one. Size
//  is bounded: entries are pruned by age and count.
//
//  The same file is mirrored into Sami (Sami/Services/UploadLedger.swift);
//  keep the two byte-compatible.
//

import Foundation
import CryptoKit

struct UploadLedgerEntry: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        /// The upload started and hasn't been reported finished.
        case pending
        /// The remote has the file, at `size` (and `sha256`, when recorded).
        case uploaded
        /// The upload failed; `error` says why.
        case failed
    }

    /// The File Provider item identifier: "<remote>/<path inside it>".
    var key: String
    var state: State
    /// Bytes on the remote once uploaded; bytes being sent while pending.
    var size: Int64
    /// The remote's own modification time, as it reported it.
    var remoteModTime: String?
    /// SHA-256 of the bytes uploaded, when it was cheap to take.
    var sha256: String?
    var updatedAt: Date
    var error: String?
}

enum UploadLedger {
    /// The App Group shared by the extension, the app and Sami.
    static let appGroupIdentifier = "group.com.blainemiller.ReSpace.uploadledger"
    static let maxEntries = 1000
    static let maxAge: TimeInterval = 30 * 24 * 3600
    static let maxErrorLength = 200

    /// The ledger folder inside the App Group container; nil when this
    /// process isn't in the group.
    static func defaultDirectory() -> URL? {
        #if os(tvOS)
        return TVStorage.url(.uploadLedger)
        #else
        return FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent("UploadLedger", isDirectory: true)
        #endif
    }

    static func fileName(forKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Records `entry`, replacing any earlier one for its key. Best effort:
    /// a ledger that can't be written must never fail an upload.
    @discardableResult
    static func record(_ entry: UploadLedgerEntry, in directory: URL?, now: Date = Date()) -> Bool {
        guard let directory else { return false }
        var entry = entry
        if let error = entry.error, error.count > maxErrorLength {
            entry.error = String(error.prefix(maxErrorLength))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder.encode(entry)
            // .atomic writes a temp file and renames it into place.
            try data.write(to: directory.appendingPathComponent(fileName(forKey: entry.key)), options: .atomic)
        } catch {
            return false
        }
        pruneIfDue(in: directory, now: now)
        return true
    }

    /// `prune` lists and stats every entry (up to `maxEntries`); doing that on each of the two
    /// writes a create makes cost a used install tens of milliseconds per file. The ledger only
    /// needs to stay bounded, so it runs at most once per `pruneInterval` per directory.
    static let pruneInterval: TimeInterval = 300
    private static let pruneLock = NSLock()
    nonisolated(unsafe) private static var lastPrune: [String: Date] = [:]

    static func pruneIfDue(in directory: URL, now: Date = Date()) {
        pruneLock.lock()
        let due = lastPrune[directory.path].map { now.timeIntervalSince($0) >= pruneInterval || now < $0 } ?? true
        if due { lastPrune[directory.path] = now }
        pruneLock.unlock()
        if due { prune(in: directory, now: now) }
    }

    /// The entry for `key`, or nil when none (or it can't be read).
    static func entry(forKey key: String, in directory: URL?) -> UploadLedgerEntry? {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent(fileName(forKey: key)))
        else { return nil }
        return try? decoder.decode(UploadLedgerEntry.self, from: data)
    }

    static func entries(in directory: URL?) -> [UploadLedgerEntry] {
        guard let directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
        else { return [] }
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            (try? Data(contentsOf: directory.appendingPathComponent(name)))
                .flatMap { try? decoder.decode(UploadLedgerEntry.self, from: $0) }
        }
    }

    /// Drops entries older than `maxAge`, then the oldest beyond `maxEntries`.
    static func prune(in directory: URL, now: Date = Date()) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        var dated: [(url: URL, date: Date)] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard name.hasSuffix(".json") else {
                // Leftover temp files from an interrupted write.
                if let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   now.timeIntervalSince(modified) > 3600 {
                    try? fileManager.removeItem(at: url)
                }
                continue
            }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(date) > maxAge {
                try? fileManager.removeItem(at: url)
            } else {
                dated.append((url, date))
            }
        }
        if dated.count > maxEntries {
            for stale in dated.sorted(by: { $0.date < $1.date }).prefix(dated.count - maxEntries) {
                try? fileManager.removeItem(at: stale.url)
            }
        }
    }

    // MARK: - Recording helpers for the extension

    static func recordPending(key: String, size: Int64, in directory: URL? = defaultDirectory()) {
        record(UploadLedgerEntry(key: key, state: .pending, size: size, remoteModTime: nil,
                                 sha256: nil, updatedAt: Date(), error: nil), in: directory)
    }

    static func recordUploaded(
        key: String, size: Int64, remoteModTime: String?, sha256: String?,
        in directory: URL? = defaultDirectory()
    ) {
        record(UploadLedgerEntry(key: key, state: .uploaded, size: size, remoteModTime: remoteModTime,
                                 sha256: sha256, updatedAt: Date(), error: nil), in: directory)
    }

    static func recordFailed(key: String, size: Int64, error: String, in directory: URL? = defaultDirectory()) {
        record(UploadLedgerEntry(key: key, state: .failed, size: size, remoteModTime: nil,
                                 sha256: nil, updatedAt: Date(), error: error), in: directory)
    }

    /// Streaming SHA-256 of a local file, skipped (nil) above `maxBytes` so a
    /// big video doesn't delay the upload's completion.
    static func sha256(ofFileAt url: URL, maxBytes: Int64 = 128 * 1024 * 1024) -> String? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              Int64(size) <= maxBytes,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        // The extension has ~5-7 MB to work in (iOS kills it near 20 MB): small chunks, and a pool
        // per chunk so a large file's reads are freed as they go instead of piling up until the
        // loop ends.
        var more = true
        while more {
            more = autoreleasepool {
                guard let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
