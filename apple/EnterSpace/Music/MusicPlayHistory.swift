//
//  MusicPlayHistory.swift
//  Enter Space
//
//  Play counts shared between a person's devices, so the automatic
//  playlists (Most Played, Recently Played, Most Played <year>) are the same
//  on the iPhone, the Mac and the Apple TV.
//
//  Each device keeps its OWN counts and publishes them to its OWN file,
//  beside the music:
//
//      <music folder>/.enterspace/music/plays/<device id>.json
//
//  A device only ever writes its own file, so two devices can never
//  overwrite each other, and nothing is counted twice: a song's plays are
//  the sum of what each device counted. Reading is a merge that only moves
//  counts up (a count never goes down), so an old copy of a file can never
//  undo a newer one. A device that lost its local store (the Apple TV keeps
//  it in a cache the system may clear) gets its own counts back from its
//  own file.
//
//  Songs are named by their path below the music folder: remotes carry
//  different names on different devices.
//

import Foundation

/// One song's plays on one device in one calendar year.
nonisolated struct MusicPlayRecord: Codable, Equatable, Sendable {
    /// Path below the music folder.
    var path: String
    var year: Int
    var count: Int
    /// Seconds since 1970 of the latest play.
    var last: Double
}

/// What one device publishes for one music folder.
nonisolated struct MusicPlayHistoryFile: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    var device: String
    var plays: [MusicPlayRecord]
}

nonisolated enum MusicPlayHistory {
    /// Plays of one song in one year: how many, and the latest.
    typealias Tally = (count: Int, last: Date)
    /// Song (digest of its track id) → year → tally.
    typealias Counts = [String: [Int: Tally]]
    /// Song → device → year → tally.
    typealias PeerCounts = [String: [String: [Int: Tally]]]

    /// Folder, below a music folder, holding one file per device.
    static let folder = ".enterspace/music/plays"

    static func fileName(device: String) -> String {
        // Device ids are UUIDs; anything else is reduced to a safe name.
        let safe = device.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return String(safe) + ".json"
    }

    /// The device a file belongs to, from its name; nil for other files.
    static func device(fromFileName name: String) -> String? {
        guard name.hasSuffix(".json"), name.count > 5 else { return nil }
        return String(name.dropLast(5))
    }

    // MARK: - Totals

    /// What every device counted, added up. The latest play is the latest
    /// on any device.
    static func totals(own: Counts, peers: PeerCounts) -> Counts {
        var result = own
        for (song, devices) in peers {
            for years in devices.values {
                for (year, tally) in years {
                    let existing = result[song]?[year]
                    result[song, default: [:]][year] = (
                        (existing?.count ?? 0) + tally.count,
                        max(existing?.last ?? .distantPast, tally.last))
                }
            }
        }
        return result
    }

    // MARK: - Publishing

    /// The file this device publishes for one music folder: its own counts
    /// for the songs in that folder. `relativePath` maps a song to its path
    /// below the folder (nil for songs of other folders). Sorted, so the
    /// same counts always make the same file.
    static func file(device: String, own: Counts, relativePath: (String) -> String?) -> MusicPlayHistoryFile {
        var plays: [MusicPlayRecord] = []
        for (song, years) in own {
            guard let path = relativePath(song) else { continue }
            for (year, tally) in years where tally.count > 0 {
                plays.append(MusicPlayRecord(path: path, year: year, count: tally.count,
                                             last: tally.last.timeIntervalSince1970))
            }
        }
        plays.sort { ($0.path, $0.year) < ($1.path, $1.year) }
        return MusicPlayHistoryFile(version: MusicPlayHistoryFile.currentVersion, device: device, plays: plays)
    }

    static func encode(_ file: MusicPlayHistoryFile) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(file)
    }

    /// Nil for a file this version cannot read (damaged, or written by a
    /// newer version of the app).
    static func decode(_ data: Data) -> MusicPlayHistoryFile? {
        guard let file = try? JSONDecoder().decode(MusicPlayHistoryFile.self, from: data),
              file.version <= MusicPlayHistoryFile.currentVersion else { return nil }
        return file
    }

    #if os(tvOS)
    /// `file` with everything `old` (this device's published copy) holds:
    /// every song and year of either, the higher count and the later play.
    static func union(_ file: MusicPlayHistoryFile, with old: MusicPlayHistoryFile) -> MusicPlayHistoryFile {
        var rows: [String: MusicPlayRecord] = [:]
        for record in old.plays + file.plays {
            let key = "\(record.path)\u{1F}\(record.year)"
            var merged = record
            if let existing = rows[key] {
                merged.count = max(existing.count, record.count)
                merged.last = max(existing.last, record.last)
            }
            rows[key] = merged
        }
        var result = file
        result.plays = rows.values.sorted { ($0.path, $0.year) < ($1.path, $1.year) }
        return result
    }
    #endif

    // MARK: - Merging

    /// Result of merging one device's file.
    struct MergeResult: Equatable {
        /// Rows whose count or latest play moved, as (song, year).
        var changed: [(song: String, year: Int)] = []

        static func == (lhs: MergeResult, rhs: MergeResult) -> Bool {
            lhs.changed.map { "\($0.song)|\($0.year)" } == rhs.changed.map { "\($0.song)|\($0.year)" }
        }
    }

    /// Merge another device's file into what is known of that device.
    /// Counts only move up. `song` maps a path below the music folder to
    /// the song on this device (nil when this device does not have it).
    @discardableResult
    static func merge(_ file: MusicPlayHistoryFile, into peers: inout PeerCounts,
                      song: (String) -> String?) -> MergeResult {
        var result = MergeResult()
        for record in file.plays where record.count > 0 {
            guard let id = song(record.path) else { continue }
            let incoming: Tally = (record.count, Date(timeIntervalSince1970: record.last))
            let existing = peers[id]?[file.device]?[record.year]
            let merged: Tally = (max(existing?.count ?? 0, incoming.count),
                                 max(existing?.last ?? .distantPast, incoming.last))
            if existing == nil || existing!.count != merged.count || existing!.last != merged.last {
                peers[id, default: [:]][file.device, default: [:]][record.year] = merged
                result.changed.append((id, record.year))
            }
        }
        return result
    }

    /// Merge this device's OWN published file back into its own counts:
    /// what it gets back after losing its local store. Counts only move up.
    @discardableResult
    static func restore(_ file: MusicPlayHistoryFile, into own: inout Counts,
                        song: (String) -> String?) -> MergeResult {
        var result = MergeResult()
        for record in file.plays where record.count > 0 {
            guard let id = song(record.path) else { continue }
            let incoming: Tally = (record.count, Date(timeIntervalSince1970: record.last))
            let existing = own[id]?[record.year]
            let merged: Tally = (max(existing?.count ?? 0, incoming.count),
                                 max(existing?.last ?? .distantPast, incoming.last))
            if existing == nil || existing!.count != merged.count || existing!.last != merged.last {
                own[id, default: [:]][record.year] = merged
                result.changed.append((id, record.year))
            }
        }
        return result
    }
}
