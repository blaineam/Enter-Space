//
//  MusicIndexStore.swift
//  Enter Space
//
//  The Music library's on-device index: one row per indexed song plus one
//  cover thumbnail per album, in an `EncryptedSQLiteStore`. Everything that
//  describes the user's files is encrypted at rest — the track record and the
//  cover are AES-GCM blobs, and the key columns are SHA-256 digests of the
//  remote path rather than the path itself. The only cleartext is the
//  "size|modified" version stamp used to skip unchanged files on a rescan.
//
//  Never synced: each device scans for itself (the list of chosen folders
//  does roam, see `MusicLibrary`).
//

import CryptoKit
import Foundation
import SQLite3

nonisolated enum MusicIndexError: Error {
    /// The stable key could not be confidently resolved (locked keychain).
    /// The existing database is left untouched; try again later.
    case keyUnavailable
    case database(String)
    /// The app is moving to the background; the write stopped at a chunk
    /// boundary and the next scan picks up where it left off.
    case suspended
}

actor MusicIndexStore {
    private static let schema = """
    CREATE TABLE IF NOT EXISTS tracks (
        id TEXT PRIMARY KEY NOT NULL,
        source TEXT NOT NULL,
        version TEXT NOT NULL,
        payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS tracks_source ON tracks(source);
    CREATE TABLE IF NOT EXISTS artwork (
        id TEXT PRIMARY KEY NOT NULL,
        data BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS playlists (
        id TEXT PRIMARY KEY NOT NULL,
        payload BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS plays (
        id TEXT NOT NULL,
        year INTEGER NOT NULL,
        count INTEGER NOT NULL,
        last REAL NOT NULL,
        PRIMARY KEY (id, year)
    );
    CREATE TABLE IF NOT EXISTS peer_plays (
        id TEXT NOT NULL,
        device TEXT NOT NULL,
        year INTEGER NOT NULL,
        count INTEGER NOT NULL,
        last REAL NOT NULL,
        PRIMARY KEY (id, device, year)
    );
    """

    /// Rows per transaction, so a suspension never waits on a long write.
    private static let writeChunk = 300

    private let store: EncryptedSQLiteStore

    init(at url: URL, kekSource: EncryptedSQLiteKEKSource) throws {
        self.store = try EncryptedSQLiteStore(at: url, schema: Self.schema, kekSource: kekSource)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path)
        #endif
    }

    nonisolated static func defaultURL() -> URL {
        #if os(tvOS)
        // On a real Apple TV only Library/Caches is writable. The index is
        // purgeable there: the TV reads the tags again on its next scan.
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
        let directory = base.appendingPathComponent("MusicIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("music-index.sqlite")
    }

    @MainActor
    static func defaultKEKSource() throws -> EncryptedSQLiteKEKSource {
        guard let source = StableLocalDBKEK.durableKEKSource(for: .musicIndex) else {
            throw MusicIndexError.keyUnavailable
        }
        return source
    }

    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Tracks

    func allTracks() -> [MusicTrack] {
        var statement: OpaquePointer?
        guard store.prepare("SELECT payload FROM tracks", &statement) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var tracks: [MusicTrack] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let blob = Self.blob(statement, 0), let plain = store.decrypt(blob),
                  let track = try? decoder.decode(MusicTrack.self, from: plain) else { continue }
            tracks.append(track)
        }
        return tracks
    }

    /// Makes the stored rows of one source equal `tracks`: new and changed
    /// songs are written, songs no longer on the remote are dropped.
    func replaceTracks(ofSource sourceID: String, with tracks: [MusicTrack]) throws {
        let source = Self.digest(sourceID)
        var stored: [String: String] = [:]
        var statement: OpaquePointer?
        if store.prepare("SELECT id, version FROM tracks WHERE source = ?", &statement) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, source, -1, ENC_SQLITE_TRANSIENT)
            while sqlite3_step(statement) == SQLITE_ROW {
                if let id = sqlite3_column_text(statement, 0), let version = sqlite3_column_text(statement, 1) {
                    stored[String(cString: id)] = String(cString: version)
                }
            }
        }
        sqlite3_finalize(statement)

        let encoder = JSONEncoder()
        var keep: Set<String> = []
        var pending: [(id: String, version: String, payload: Data)] = []
        for track in tracks {
            let id = Self.digest(track.id)
            keep.insert(id)
            let version = Self.rowVersion(track)
            guard stored[id] != version else { continue }
            guard let plain = try? encoder.encode(track), let sealed = store.encrypt(plain) else {
                throw MusicIndexError.database("could not seal a track record")
            }
            pending.append((id, version, sealed))
        }

        var start = 0
        while start < pending.count {
            if AppSuspensionGate.isSuspending { throw MusicIndexError.suspended }
            let chunk = pending[start..<min(start + Self.writeChunk, pending.count)]
            var failure: String?
            store.withTransaction {
                var insert: OpaquePointer?
                guard store.prepare(
                    "INSERT OR REPLACE INTO tracks (id, source, version, payload) VALUES (?, ?, ?, ?)",
                    &insert) == SQLITE_OK else {
                    failure = store.lastErrorMessage
                    return
                }
                defer { sqlite3_finalize(insert) }
                for row in chunk {
                    sqlite3_reset(insert)
                    sqlite3_bind_text(insert, 1, row.id, -1, ENC_SQLITE_TRANSIENT)
                    sqlite3_bind_text(insert, 2, source, -1, ENC_SQLITE_TRANSIENT)
                    sqlite3_bind_text(insert, 3, row.version, -1, ENC_SQLITE_TRANSIENT)
                    Self.bind(row.payload, to: insert, at: 4)
                    if sqlite3_step(insert) != SQLITE_DONE { failure = store.lastErrorMessage; return }
                }
            }
            if let failure { throw MusicIndexError.database(failure) }
            start += Self.writeChunk
        }

        let stale = stored.keys.filter { !keep.contains($0) }
        var index = 0
        while index < stale.count {
            if AppSuspensionGate.isSuspending { throw MusicIndexError.suspended }
            let chunk = stale[index..<min(index + Self.writeChunk, stale.count)]
            store.withTransaction {
                var delete: OpaquePointer?
                guard store.prepare("DELETE FROM tracks WHERE id = ?", &delete) == SQLITE_OK else { return }
                defer { sqlite3_finalize(delete) }
                for id in chunk {
                    sqlite3_reset(delete)
                    sqlite3_bind_text(delete, 1, id, -1, ENC_SQLITE_TRANSIENT)
                    sqlite3_step(delete)
                }
            }
            index += Self.writeChunk
        }
    }

    func removeTracks(ofSource sourceID: String) {
        var statement: OpaquePointer?
        guard store.prepare("DELETE FROM tracks WHERE source = ?", &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(sourceID), -1, ENC_SQLITE_TRANSIENT)
        sqlite3_step(statement)
    }

    /// The stamp that decides whether a stored row is still current. Includes
    /// whether the tags were actually read, so a song indexed from its file
    /// name during an outage is rewritten once its tags arrive.
    private static func rowVersion(_ track: MusicTrack) -> String {
        "\(track.version)|\(track.tagsRead ? 1 : 0)"
    }

    // MARK: Artwork

    func artwork(forAlbum albumID: String) -> Data? {
        var statement: OpaquePointer?
        guard store.prepare("SELECT data FROM artwork WHERE id = ?", &statement) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(albumID), -1, ENC_SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW, let blob = Self.blob(statement, 0) else { return nil }
        return store.decrypt(blob)
    }

    func setArtwork(_ data: Data, forAlbum albumID: String) {
        guard !AppSuspensionGate.isSuspending, let sealed = store.encrypt(data) else { return }
        var statement: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO artwork (id, data) VALUES (?, ?)", &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(albumID), -1, ENC_SQLITE_TRANSIENT)
        Self.bind(sealed, to: statement, at: 2)
        sqlite3_step(statement)
    }

    /// Drops covers of albums that are no longer in the library.
    func pruneArtwork(keepingAlbums albumIDs: [String]) {
        let keep = Set(albumIDs.map(Self.digest))
        var stored: [String] = []
        var statement: OpaquePointer?
        if store.prepare("SELECT id FROM artwork", &statement) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                if let id = sqlite3_column_text(statement, 0) { stored.append(String(cString: id)) }
            }
        }
        sqlite3_finalize(statement)
        let stale = stored.filter { !keep.contains($0) }
        guard !stale.isEmpty, !AppSuspensionGate.isSuspending else { return }
        store.withTransaction {
            var delete: OpaquePointer?
            guard store.prepare("DELETE FROM artwork WHERE id = ?", &delete) == SQLITE_OK else { return }
            defer { sqlite3_finalize(delete) }
            for id in stale {
                sqlite3_reset(delete)
                sqlite3_bind_text(delete, 1, id, -1, ENC_SQLITE_TRANSIENT)
                sqlite3_step(delete)
            }
        }
    }

    // MARK: Playlists

    /// Every stored playlist, tombstones included.
    func allPlaylists() -> [MusicPlaylist] {
        var statement: OpaquePointer?
        guard store.prepare("SELECT payload FROM playlists", &statement) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        let decoder = JSONDecoder()
        var playlists: [MusicPlaylist] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let blob = Self.blob(statement, 0), let plain = store.decrypt(blob),
                  let playlist = try? decoder.decode(MusicPlaylist.self, from: plain) else { continue }
            playlists.append(playlist)
        }
        return playlists
    }

    func savePlaylist(_ playlist: MusicPlaylist) {
        guard !AppSuspensionGate.isSuspending, let plain = try? JSONEncoder().encode(playlist),
              let sealed = store.encrypt(plain) else { return }
        var statement: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO playlists (id, payload) VALUES (?, ?)", &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(playlist.id), -1, ENC_SQLITE_TRANSIENT)
        Self.bind(sealed, to: statement, at: 2)
        sqlite3_step(statement)
    }

    func removePlaylist(id: String) {
        var statement: OpaquePointer?
        guard store.prepare("DELETE FROM playlists WHERE id = ?", &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(id), -1, ENC_SQLITE_TRANSIENT)
        sqlite3_step(statement)
    }

    // MARK: Play counts

    /// One song's plays in one calendar year. `id` is the digest of the track id.
    nonisolated struct PlayCount: Equatable, Sendable {
        var id: String
        var year: Int
        var count: Int
        var last: Date
    }

    /// Adds one play of `trackID` to `year`. Kept per year so "Most Played
    /// 2026" stays exactly as it was once 2027 begins.
    func recordPlay(trackID: String, year: Int, at date: Date) {
        guard !AppSuspensionGate.isSuspending else { return }
        var statement: OpaquePointer?
        let sql = """
        INSERT INTO plays (id, year, count, last) VALUES (?, ?, 1, ?)
        ON CONFLICT(id, year) DO UPDATE SET count = count + 1, last = excluded.last
        """
        guard store.prepare(sql, &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, Self.digest(trackID), -1, ENC_SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 2, Int64(year))
        sqlite3_bind_double(statement, 3, date.timeIntervalSince1970)
        sqlite3_step(statement)
    }

    func allPlayCounts() -> [PlayCount] {
        var statement: OpaquePointer?
        guard store.prepare("SELECT id, year, count, last FROM plays", &statement) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var counts: [PlayCount] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_text(statement, 0) else { continue }
            counts.append(PlayCount(id: String(cString: id), year: Int(sqlite3_column_int64(statement, 1)),
                                    count: Int(sqlite3_column_int64(statement, 2)),
                                    last: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3))))
        }
        return counts
    }

    /// Sets this device's own count for a song and year to what its
    /// published file says, when that is higher (what a device gets back
    /// after losing its store). `id` is already the digest.
    func restorePlay(id: String, year: Int, count: Int, last: Date) {
        guard !AppSuspensionGate.isSuspending else { return }
        var statement: OpaquePointer?
        let sql = """
        INSERT INTO plays (id, year, count, last) VALUES (?, ?, ?, ?)
        ON CONFLICT(id, year) DO UPDATE SET count = MAX(count, excluded.count), last = MAX(last, excluded.last)
        """
        guard store.prepare(sql, &statement) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, ENC_SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 2, Int64(year))
        sqlite3_bind_int64(statement, 3, Int64(count))
        sqlite3_bind_double(statement, 4, last.timeIntervalSince1970)
        sqlite3_step(statement)
    }

    // MARK: Play counts from the user's other devices

    /// One song's plays on ANOTHER device in one year, as that device
    /// published them. `id` is the digest of the track id on this device.
    nonisolated struct PeerPlayCount: Equatable, Sendable {
        var id: String
        var device: String
        var year: Int
        var count: Int
        var last: Date
    }

    /// Counts only move up, so an older copy of a device's file is harmless.
    func savePeerPlays(_ rows: [PeerPlayCount]) {
        guard !AppSuspensionGate.isSuspending, !rows.isEmpty else { return }
        let sql = """
        INSERT INTO peer_plays (id, device, year, count, last) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(id, device, year) DO UPDATE SET count = MAX(count, excluded.count), last = MAX(last, excluded.last)
        """
        for row in rows {
            var statement: OpaquePointer?
            guard store.prepare(sql, &statement) == SQLITE_OK else { return }
            sqlite3_bind_text(statement, 1, row.id, -1, ENC_SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 2, row.device, -1, ENC_SQLITE_TRANSIENT)
            sqlite3_bind_int64(statement, 3, Int64(row.year))
            sqlite3_bind_int64(statement, 4, Int64(row.count))
            sqlite3_bind_double(statement, 5, row.last.timeIntervalSince1970)
            sqlite3_step(statement)
            sqlite3_finalize(statement)
        }
    }

    func allPeerPlays() -> [PeerPlayCount] {
        var statement: OpaquePointer?
        guard store.prepare("SELECT id, device, year, count, last FROM peer_plays", &statement) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [PeerPlayCount] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = sqlite3_column_text(statement, 0), let device = sqlite3_column_text(statement, 1) else { continue }
            rows.append(PeerPlayCount(id: String(cString: id), device: String(cString: device),
                                      year: Int(sqlite3_column_int64(statement, 2)),
                                      count: Int(sqlite3_column_int64(statement, 3)),
                                      last: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))))
        }
        return rows
    }

    // MARK: SQLite helpers

    private static func blob(_ statement: OpaquePointer?, _ column: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private static func bind(_ data: Data, to statement: OpaquePointer?, at index: Int32) {
        _ = data.withUnsafeBytes { buffer in
            sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(buffer.count), ENC_SQLITE_TRANSIENT)
        }
    }
}
