//
//  MediaMirrorMerge.swift
//  EnterSpaceShared
//
//  Pure merge of several mirror listings into ONE logical listing, plus the
//  per-mirror availability the router needs for partial mirrors.
//
//  Identity rules, in order:
//    1. Same path relative to each mirror's root = same item (the normal case:
//       the mirror is a sync/copy of the primary).
//    2. Otherwise, a file that exists on only ONE mirror collapses into an
//       item on another mirror with the same file name (case-insensitive) and
//       byte size, when that match is unambiguous. This catches a mirror whose
//       folder layout drifted (re-organised, different date folders) without
//       ever merging two genuinely different files: a name+size collision has
//       to be unique on both sides to count.
//
//  Which copy is "the" item: the LARGEST size wins (a truncated or
//  in-progress copy is smaller), then the newest modification time, then the
//  primary. A mirror whose copy has a different size is recorded as NOT
//  holding the item, so a stream is never routed to a partial file.
//
//  A mirror that could not be listed (offline, and no snapshot from an
//  earlier listing) contributes nothing and is recorded as UNKNOWN — the
//  router still tries it, ranked by health, instead of assuming it's empty.
//

import Foundation

nonisolated struct MediaMirrorFileRecord: Equatable, Sendable {
    /// Path relative to the mirror root.
    var relativePath: String
    var size: Int64
    var modified: Date?
    var isDirectory: Bool

    init(relativePath: String, size: Int64, modified: Date?, isDirectory: Bool = false) {
        self.relativePath = relativePath
        self.size = size
        self.modified = modified
        self.isDirectory = isDirectory
    }

    var lowercasedName: String {
        (relativePath.split(separator: "/").last.map(String.init) ?? relativePath).lowercased()
    }
}

/// Which mirrors hold which items, for routing. Keyed by mirror root id.
nonisolated struct MediaMirrorAvailability: Codable, Equatable, Sendable {
    /// Canonical relative paths each LISTED mirror does NOT hold (or holds at
    /// a different size). Small for a full mirror, so cheap to persist.
    var missing: [String: Set<String>] = [:]
    /// Per mirror: canonical relative path → that mirror's actual relative
    /// path, for items matched by name+size under a different layout.
    var remapped: [String: [String: String]] = [:]
    /// Mirrors whose contents are unknown (couldn't be listed this pass).
    var unknown: Set<String> = []

    /// Whether `rootID` is known to hold `relativePath`. nil = unknown.
    func holds(_ rootID: String, _ relativePath: String) -> Bool? {
        if unknown.contains(rootID) { return nil }
        guard let missingSet = missing[rootID] else { return nil }
        return !missingSet.contains(relativePath)
    }

    /// The path to read on `rootID` for canonical `relativePath`.
    func actualPath(_ rootID: String, _ relativePath: String) -> String {
        remapped[rootID]?[relativePath] ?? relativePath
    }
}

nonisolated struct MediaMirrorMergedFile: Equatable, Sendable {
    /// Canonical relative path (primary-side naming).
    var relativePath: String
    var size: Int64
    var modified: Date?
    var isDirectory: Bool
    /// Which mirror listing + entry index supplied the winning copy, so the
    /// caller can carry through backend-specific fields (MIME type…).
    var rootIndex: Int
    var entryIndex: Int
}

nonisolated struct MediaMirrorMergeResult: Sendable {
    var files: [MediaMirrorMergedFile]
    var availability: MediaMirrorAvailability
}

nonisolated enum MediaMirrorMerge {

    /// rclone writes in-progress transfers as `<name>.partial` on local/SFTP
    /// style backends. Never a library item.
    static func isTransientName(_ relativePath: String) -> Bool {
        relativePath.lowercased().hasSuffix(".partial")
    }

    /// - Parameters:
    ///   - listings: one per root, primary first. nil = root unavailable.
    ///   - rootIDs: matching root ids (same order) for the availability map.
    static func merge(listings: [[MediaMirrorFileRecord]?], rootIDs: [String]) -> MediaMirrorMergeResult {
        precondition(listings.count == rootIDs.count)

        // Holders of every exact relative path: rel → [(root, entry)].
        struct Holder { var root: Int; var entry: Int }
        var holdersByRel: [String: [Holder]] = [:]
        var orderedRels: [String] = []
        var directoryRels: [String: Holder] = [:]
        var orderedDirs: [String] = []

        for (rootIndex, listing) in listings.enumerated() {
            guard let listing else { continue }
            for (entryIndex, record) in listing.enumerated() {
                if record.isDirectory {
                    if directoryRels[record.relativePath] == nil {
                        directoryRels[record.relativePath] = Holder(root: rootIndex, entry: entryIndex)
                        orderedDirs.append(record.relativePath)
                    }
                    continue
                }
                if isTransientName(record.relativePath) { continue }
                if holdersByRel[record.relativePath] == nil { orderedRels.append(record.relativePath) }
                holdersByRel[record.relativePath, default: []].append(Holder(root: rootIndex, entry: entryIndex))
            }
        }

        func record(_ h: Holder) -> MediaMirrorFileRecord { listings[h.root]![h.entry] }

        // Winner per rel: largest, then newest, then lowest root index.
        func winner(of holders: [Holder]) -> Holder {
            holders.min { a, b in
                let ra = record(a), rb = record(b)
                if ra.size != rb.size { return ra.size > rb.size }
                let ma = ra.modified ?? .distantPast, mb = rb.modified ?? .distantPast
                if ma != mb { return ma > mb }
                return a.root < b.root
            }!
        }

        var winnerByRel: [String: Holder] = [:]
        for rel in orderedRels { winnerByRel[rel] = winner(of: holdersByRel[rel]!) }

        // Roots that hold each rel at the WINNING size (exact path).
        func validHolders(_ rel: String) -> Set<Int> {
            let size = record(winnerByRel[rel]!).size
            return Set(holdersByRel[rel]!.filter { record($0).size == size }.map(\.root))
        }

        // Pass 2: name+size collapse for single-holder files. Walk roots from
        // the LAST mirror back to the primary so, when two single-holder
        // copies match each other, the primary-side naming survives.
        var remapped: [String: [String: String]] = [:]
        var dropped: Set<String> = []
        var keyIndex: [String: [String]] = [:]   // "name\u{1F}size" → canonical rels
        func key(_ r: MediaMirrorFileRecord) -> String { r.lowercasedName + "\u{1F}" + String(r.size) }
        for rel in orderedRels {
            keyIndex[key(record(winnerByRel[rel]!)), default: []].append(rel)
        }
        let rootCount = listings.count
        if rootCount > 1 {
            for rootIndex in stride(from: rootCount - 1, through: 0, by: -1) {
                guard listings[rootIndex] != nil else { continue }
                let rootID = rootIDs[rootIndex]
                for rel in orderedRels where !dropped.contains(rel) {
                    let holders = holdersByRel[rel]!
                    guard holders.count == 1, holders[0].root == rootIndex else { continue }
                    let mine = record(holders[0])
                    let candidates = (keyIndex[key(mine)] ?? []).filter { other in
                        other != rel && !dropped.contains(other)
                            && !validHolders(other).contains(rootIndex)
                            && remapped[rootID]?[other] == nil
                    }
                    guard candidates.count == 1 else { continue }
                    // Unique on the other side too: no OTHER single-holder
                    // file on this root claims the same key.
                    let rivals = (keyIndex[key(mine)] ?? []).filter { other in
                        other != rel && !dropped.contains(other)
                            && holdersByRel[other]!.count == 1 && holdersByRel[other]![0].root == rootIndex
                    }
                    guard rivals.isEmpty else { continue }
                    remapped[rootID, default: [:]][candidates[0]] = rel
                    dropped.insert(rel)
                }
            }
        }

        // Output + availability.
        var files: [MediaMirrorMergedFile] = []
        files.reserveCapacity(orderedRels.count + orderedDirs.count)
        for rel in orderedDirs {
            let h = directoryRels[rel]!
            let r = record(h)
            files.append(MediaMirrorMergedFile(relativePath: rel, size: r.size, modified: r.modified,
                                               isDirectory: true, rootIndex: h.root, entryIndex: h.entry))
        }
        var availability = MediaMirrorAvailability()
        for (rootIndex, listing) in listings.enumerated() where listing == nil {
            availability.unknown.insert(rootIDs[rootIndex])
        }
        for (rootIndex, listing) in listings.enumerated() where listing != nil {
            availability.missing[rootIDs[rootIndex]] = []
        }
        for rel in orderedRels where !dropped.contains(rel) {
            let h = winnerByRel[rel]!
            let r = record(h)
            files.append(MediaMirrorMergedFile(relativePath: rel, size: r.size, modified: r.modified,
                                               isDirectory: false, rootIndex: h.root, entryIndex: h.entry))
            let holders = validHolders(rel)
            for (rootIndex, listing) in listings.enumerated() where listing != nil {
                let rootID = rootIDs[rootIndex]
                if holders.contains(rootIndex) { continue }
                if let actual = remapped[rootID]?[rel],
                   let actualHolder = holdersByRel[actual]?.first(where: { $0.root == rootIndex }),
                   record(actualHolder).size == r.size {
                    continue
                }
                availability.missing[rootID, default: []].insert(rel)
            }
        }
        availability.remapped = remapped
        return MediaMirrorMergeResult(files: files, availability: availability)
    }
}
