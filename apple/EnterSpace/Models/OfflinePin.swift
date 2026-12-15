//
//  OfflinePin.swift
//  Enter Space
//
//  "Keep Offline" pin model + encrypted pin registry.
//
//  A pin marks one folder of one rclone remote as "keep a local,
//  encrypted, continuously-refreshed mirror of this subtree". The
//  registry persists pins in an EncryptedSQLiteStore using the same
//  rolling DEK/KEK + rotating-password envelope pattern as
//  BandwidthStore / DoppelHashStore / EncryptedDiskList:
//    - each pin row's payload is AES-GCM sealed under a per-store DEK,
//    - the DEK is wrapped under a KEK derived from the rolling app
//      password and re-wrapped (O(1)) on EnterSpacePasswordRolled.
//  The plaintext `id` column is a UUID — content-free, needed for
//  upsert/delete by primary key.
//

import Foundation
import SQLite3

// MARK: - Pin model

/// Result of the most recent mirror sync for a pin.
enum OfflinePinSyncStatus: String, Codable, CaseIterable {
    case never = "Never Synced"
    case syncing = "Syncing"
    case upToDate = "Up to Date"
    case failed = "Failed"
    case skippedNetwork = "Waiting for Wi-Fi"
    case paused = "Paused"
}

struct OfflinePin: Identifiable, Codable, Equatable {
    let id: UUID
    /// rclone remote name (config section name).
    var remote: String
    /// Folder path relative to the remote root. "" pins the whole
    /// remote. Never has a leading or trailing slash.
    var path: String
    /// Only mirror over non-expensive, non-constrained networks.
    /// DEFAULT ON — cellular users shouldn't pay for a movie folder.
    var wifiOnly: Bool
    var createdDate: Date
    var lastSyncedDate: Date?
    var lastSyncStatus: OfflinePinSyncStatus
    var lastErrorMessage: String?
    /// Mirrored file count from the last completed sync.
    var fileCount: Int
    /// Logical (plaintext) byte total from the last completed sync.
    /// The encrypted on-disk footprint is slightly larger (AES-GCM
    /// nonce+tag per chunk); OfflineMirrorStore reports actual usage.
    var totalBytes: Int64

    // MARK: Media-kind sync filters (all default ON = mirror everything)

    /// Which media kinds this pin mirrors. "Documents" is the catch-all
    /// bucket for everything that isn't a photo/video/audio file (PDFs,
    /// text, office docs, archives, code, …). Toggling a kind off also
    /// PRUNES its already-mirrored files on the next sync pass.
    var syncPhotos: Bool
    var syncVideos: Bool
    var syncAudio: Bool
    var syncDocuments: Bool

    init(
        id: UUID = UUID(),
        remote: String,
        path: String,
        wifiOnly: Bool = true,
        createdDate: Date = Date(),
        lastSyncedDate: Date? = nil,
        lastSyncStatus: OfflinePinSyncStatus = .never,
        lastErrorMessage: String? = nil,
        fileCount: Int = 0,
        totalBytes: Int64 = 0,
        syncPhotos: Bool = true,
        syncVideos: Bool = true,
        syncAudio: Bool = true,
        syncDocuments: Bool = true
    ) {
        self.id = id
        self.remote = remote
        self.path = Self.normalize(path)
        self.wifiOnly = wifiOnly
        self.createdDate = createdDate
        self.lastSyncedDate = lastSyncedDate
        self.lastSyncStatus = lastSyncStatus
        self.lastErrorMessage = lastErrorMessage
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.syncPhotos = syncPhotos
        self.syncVideos = syncVideos
        self.syncAudio = syncAudio
        self.syncDocuments = syncDocuments
    }

    /// Backward-compatible decoding: pins persisted before the media
    /// filter fields existed decode with the permissive defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        remote = try c.decode(String.self, forKey: .remote)
        path = try c.decode(String.self, forKey: .path)
        wifiOnly = try c.decode(Bool.self, forKey: .wifiOnly)
        createdDate = try c.decode(Date.self, forKey: .createdDate)
        lastSyncedDate = try c.decodeIfPresent(Date.self, forKey: .lastSyncedDate)
        lastSyncStatus = try c.decode(OfflinePinSyncStatus.self, forKey: .lastSyncStatus)
        lastErrorMessage = try c.decodeIfPresent(String.self, forKey: .lastErrorMessage)
        fileCount = try c.decode(Int.self, forKey: .fileCount)
        totalBytes = try c.decode(Int64.self, forKey: .totalBytes)
        syncPhotos = try c.decodeIfPresent(Bool.self, forKey: .syncPhotos) ?? true
        syncVideos = try c.decodeIfPresent(Bool.self, forKey: .syncVideos) ?? true
        syncAudio = try c.decodeIfPresent(Bool.self, forKey: .syncAudio) ?? true
        syncDocuments = try c.decodeIfPresent(Bool.self, forKey: .syncDocuments) ?? true
    }

    /// All four kind toggles ON (the default — no filtering).
    var syncsAllMediaKinds: Bool {
        syncPhotos && syncVideos && syncAudio && syncDocuments
    }

    /// Pure media-kind predicate (unit tested): does this pin's filter
    /// selection include the file? Classification reuses the app-wide
    /// RemoteFile logic — mime type first, extension fallback (rclone
    /// often reports application/octet-stream for media).
    func includesFile(relPath: String, mimeType: String) -> Bool {
        let kind = RemoteFile(
            path: relPath,
            name: (relPath as NSString).lastPathComponent,
            size: 0,
            mimeType: mimeType,
            modTime: "",
            isDir: false
        ).fileType
        switch kind {
        case .image: return syncPhotos
        case .video: return syncVideos
        case .audio: return syncAudio
        default: return syncDocuments
        }
    }

    /// Canonical pin-path form: no leading/trailing slashes ("" = root).
    static func normalize(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// "Drive:Documents/Reports" style description for UI.
    var locationDescription: String {
        path.isEmpty ? "\(remote):" : "\(remote):\(path)"
    }

    /// Last path component for compact display ("Reports").
    var folderName: String {
        path.split(separator: "/").last.map(String.init) ?? remote
    }

    /// True when `candidatePath` (remote-relative) is the pinned folder
    /// itself or anything underneath it on the same remote.
    func covers(remote candidateRemote: String, path candidatePath: String) -> Bool {
        guard candidateRemote == remote else { return false }
        let normalized = Self.normalize(candidatePath)
        if path.isEmpty { return true } // whole-remote pin
        return normalized == path || normalized.hasPrefix(path + "/")
    }

    /// True when this pin sits strictly BELOW `folder` (a normalized
    /// remote-relative path, "" = remote root) — i.e. `folder` is one of
    /// the pin's ancestors. The pin's own path is not beneath itself.
    func isStrictlyBeneath(folder: String) -> Bool {
        if folder.isEmpty { return !path.isEmpty }
        return path.hasPrefix(folder + "/")
    }

    /// Remote-relative path of `candidatePath` inside the pinned subtree,
    /// or nil when not covered. The pin root itself maps to "".
    func relativePath(forRemotePath candidatePath: String) -> String? {
        let normalized = Self.normalize(candidatePath)
        if path.isEmpty { return normalized }
        if normalized == path { return "" }
        guard normalized.hasPrefix(path + "/") else { return nil }
        return String(normalized.dropFirst(path.count + 1))
    }
}

// MARK: - Encrypted registry

/// CRUD persistence for offline pins. Thread-safe; all SQLite access is
/// serialized by EncryptedSQLiteStore's own handle plus a local lock for
/// the prepared-statement-free simple queries used here.
final class OfflinePinStore: @unchecked Sendable {

    static let schema = """
    CREATE TABLE IF NOT EXISTS pins (
        id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    """

    private let store: EncryptedSQLiteStore
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var url: URL { store.url }

    /// Open (or create) the registry at `url`. `kekSource` defaults to
    /// the rolling app password exactly like BandwidthStore; tests pass
    /// a fixed-string provider so they never touch the Keychain.
    ///
    /// `readOnly` is for a process that does not own the registry (the Files
    /// extension): nothing is created or written, and an absent file throws.
    init(at url: URL, kekSource: EncryptedSQLiteKEKSource, readOnly: Bool = false) throws {
        self.store = try EncryptedSQLiteStore(at: url, schema: Self.schema, kekSource: kekSource, readOnly: readOnly)
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func loadAll() -> [OfflinePin] {
        lock.lock()
        defer { lock.unlock() }
        var out: [OfflinePin] = []
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM pins", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let sealed = Data(bytes: blobPtr, count: n)
            guard let plain = store.decrypt(sealed),
                  let pin = try? decoder.decode(OfflinePin.self, from: plain) else { continue }
            out.append(pin)
        }
        return out.sorted { $0.createdDate < $1.createdDate }
    }

    @discardableResult
    func upsert(_ pin: OfflinePin) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? encoder.encode(pin),
              let sealed = store.encrypt(plain) else { return false }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO pins(id, payload) VALUES (?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, pin.id.uuidString, -1, ENC_SQLITE_TRANSIENT)
        let ok = sealed.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
        return ok
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM pins WHERE id = ?", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, ENC_SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    func close() {
        store.close()
    }
}
