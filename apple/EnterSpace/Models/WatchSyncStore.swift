//
//  WatchSyncStore.swift
//  Enter Space
//
//  Encrypted phone-side registry for the watch media pipeline:
//    - selections: folders the user marked "Sync to Watch" (each must
//      be covered by a Keep Offline pin — the pin's encrypted mirror is
//      the transcode source, so nothing is ever downloaded twice),
//    - uploads:    what is actually sitting in CloudKit right now
//      (itemID → version + the published manifest entry), the baseline
//      WatchSyncReconciler diffs against.
//
//  Persistence is the standard EncryptedSQLiteStore envelope (same
//  rolling DEK/KEK pattern as OfflinePinStore): payloads are AES-GCM
//  sealed, plaintext key columns are content-free (UUIDs / SHA-256
//  itemIDs).
//

import Foundation
import SQLite3

// MARK: - Models

/// One "Sync to Watch" folder selection, including its per-selection
/// sync FILTERS: which media kinds go, an original-size cap, whether
/// subfolders are included, and the transcode quality tier.
struct WatchSyncSelection: Identifiable, Codable, Equatable {
    let id: UUID
    /// rclone remote (config section) name.
    var remote: String
    /// Folder path relative to the remote root, normalized like
    /// OfflinePin paths ("" = whole remote, no leading/trailing slash).
    var path: String
    var createdDate: Date
    var lastSyncedDate: Date?
    var lastErrorMessage: String?
    /// Media items published from this selection at the last sync.
    var itemCount: Int
    /// Sum of encrypted transcoded bytes published from this selection.
    var encryptedBytes: Int64

    // MARK: Sync filters (all default to "sync everything, balanced")

    /// Media kinds that sync. Photos/videos/audio individually togglable.
    var syncPhotos: Bool
    var syncVideos: Bool
    var syncAudio: Bool
    /// Skip originals larger than this many bytes (nil = no cap). The cap
    /// applies to the SOURCE file — it keeps hour-long 4K originals from
    /// monopolizing transcode + iCloud time.
    var maxSourceBytes: Int64?
    /// When false, only the folder's direct children sync (no recursion).
    var includeSubfolders: Bool
    /// Transcode quality tier for this selection.
    var quality: WatchSyncQuality
    /// How the watch BROWSES this selection's items: FLAT (every
    /// recursively-synced item in one list/grid) or STRUCTURED (a navigable
    /// folder hierarchy under the synced root). Only meaningful when
    /// `includeSubfolders` is true; a single-level selection has no tree to
    /// preserve. Defaults flat (the historical behaviour).
    var browseMode: WatchFolderBrowseMode

    // MARK: Music selections (an artist, an album or a playlist)

    /// Set when the selection is a LIST OF SONGS chosen in Music rather than
    /// a folder: "artist:<id>", "album:<id>" or "playlist:<id>". One key has
    /// one selection per remote its songs live on.
    var musicKey: String?
    /// What the selection is called in Settings (the artist, album or
    /// playlist name). Folder selections show their folder name.
    var title: String?
    /// The only files that sync, as normalized remote-relative paths. Nil for
    /// a folder selection (everything under `path`). For a music selection
    /// `path` is just the folder all of them share.
    var files: [String]?
    /// Single-file Keep Offline pins this selection created for its songs, so
    /// removing it from the watch can remove them again.
    var ownedPinPaths: [String]?

    var isMusic: Bool { musicKey != nil }

    /// Name shown in Settings > Apple Watch.
    var displayName: String { title ?? folderName }

    /// The deepest folder containing every path ("" = the remote root).
    static func commonFolder(of paths: [String]) -> String {
        var common: [Substring]?
        for path in paths {
            let parts = OfflinePin.normalize(path).split(separator: "/").dropLast()
            guard let current = common else { common = Array(parts); continue }
            var shared: [Substring] = []
            for (a, b) in zip(current, parts) { if a == b { shared.append(a) } else { break } }
            common = shared
        }
        return (common ?? []).joined(separator: "/")
    }

    init(
        id: UUID = UUID(),
        remote: String,
        path: String,
        createdDate: Date = Date(),
        lastSyncedDate: Date? = nil,
        lastErrorMessage: String? = nil,
        itemCount: Int = 0,
        encryptedBytes: Int64 = 0,
        syncPhotos: Bool = true,
        syncVideos: Bool = true,
        syncAudio: Bool = true,
        maxSourceBytes: Int64? = nil,
        includeSubfolders: Bool = true,
        quality: WatchSyncQuality = .balanced,
        browseMode: WatchFolderBrowseMode = .flat,
        musicKey: String? = nil,
        title: String? = nil,
        files: [String]? = nil,
        ownedPinPaths: [String]? = nil
    ) {
        self.id = id
        self.remote = remote
        self.path = OfflinePin.normalize(path)
        self.createdDate = createdDate
        self.lastSyncedDate = lastSyncedDate
        self.lastErrorMessage = lastErrorMessage
        self.itemCount = itemCount
        self.encryptedBytes = encryptedBytes
        self.syncPhotos = syncPhotos
        self.syncVideos = syncVideos
        self.syncAudio = syncAudio
        self.maxSourceBytes = maxSourceBytes
        self.includeSubfolders = includeSubfolders
        self.quality = quality
        self.browseMode = browseMode
        self.musicKey = musicKey
        self.title = title
        self.files = files?.map(OfflinePin.normalize)
        self.ownedPinPaths = ownedPinPaths
    }

    /// Backward-compatible decoding: selections persisted before the
    /// filter fields existed decode with the permissive defaults.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        remote = try c.decode(String.self, forKey: .remote)
        path = try c.decode(String.self, forKey: .path)
        createdDate = try c.decode(Date.self, forKey: .createdDate)
        lastSyncedDate = try c.decodeIfPresent(Date.self, forKey: .lastSyncedDate)
        lastErrorMessage = try c.decodeIfPresent(String.self, forKey: .lastErrorMessage)
        itemCount = try c.decode(Int.self, forKey: .itemCount)
        encryptedBytes = try c.decode(Int64.self, forKey: .encryptedBytes)
        syncPhotos = try c.decodeIfPresent(Bool.self, forKey: .syncPhotos) ?? true
        syncVideos = try c.decodeIfPresent(Bool.self, forKey: .syncVideos) ?? true
        syncAudio = try c.decodeIfPresent(Bool.self, forKey: .syncAudio) ?? true
        maxSourceBytes = try c.decodeIfPresent(Int64.self, forKey: .maxSourceBytes)
        includeSubfolders = try c.decodeIfPresent(Bool.self, forKey: .includeSubfolders) ?? true
        quality = try c.decodeIfPresent(WatchSyncQuality.self, forKey: .quality) ?? .balanced
        browseMode = try c.decodeIfPresent(WatchFolderBrowseMode.self, forKey: .browseMode) ?? .flat
        musicKey = try c.decodeIfPresent(String.self, forKey: .musicKey)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        files = try c.decodeIfPresent([String].self, forKey: .files)
        ownedPinPaths = try c.decodeIfPresent([String].self, forKey: .ownedPinPaths)
    }

    /// Path of `filePath` (full remote-relative) RELATIVE TO this selection's
    /// synced root. "Trip/Day1/a.jpg" under root "Photos/Trip" → "Day1/a.jpg";
    /// under the whole-remote root ("") it is the file path unchanged. Used to
    /// stamp `WatchManifestEntry.relativePath` so the watch can build the tree.
    func relativePath(forFilePath filePath: String) -> String {
        let cleanFile = OfflinePin.normalize(filePath)
        let base = path
        if base.isEmpty { return cleanFile }
        if cleanFile == base { return (cleanFile as NSString).lastPathComponent }
        if cleanFile.hasPrefix(base + "/") {
            return String(cleanFile.dropFirst(base.count + 1))
        }
        return cleanFile
    }

    var locationDescription: String {
        path.isEmpty ? "\(remote):" : "\(remote):\(path)"
    }

    var folderName: String {
        path.split(separator: "/").last.map(String.init) ?? remote
    }

    // MARK: Filter predicates (pure — unit tested)

    func allowsKind(_ kind: WatchMediaKind) -> Bool {
        switch kind {
        case .photo: return syncPhotos
        case .video: return syncVideos
        case .audio: return syncAudio
        }
    }

    /// Full filter check for one candidate source file. `filePath` is the
    /// full remote-relative path; `size` is the ORIGINAL's size.
    func includesFile(path filePath: String, size: Int64, kind: WatchMediaKind) -> Bool {
        guard allowsKind(kind) else { return false }
        if let cap = maxSourceBytes, size > cap { return false }
        if !includeSubfolders {
            let cleanFile = OfflinePin.normalize(filePath)
            let base = self.path
            let relative: String
            if base.isEmpty {
                relative = cleanFile
            } else if cleanFile.hasPrefix(base + "/") {
                relative = String(cleanFile.dropFirst(base.count + 1))
            } else {
                relative = cleanFile // direct child of a whole-remote selection
            }
            if relative.contains("/") { return false }
        }
        return true
    }
}

/// One item currently published to CloudKit: the reconciliation
/// baseline plus the manifest entry as published (so unchanged items
/// keep their measured encryptedBytes without re-transcoding).
struct WatchUploadedItem: Codable, Equatable {
    let entry: WatchManifestEntry
    var version: String { entry.version }
}

// MARK: - Store

/// CRUD persistence for selections + the uploaded-item index.
/// Thread-safe via the same lock discipline as OfflinePinStore.
final class WatchSyncStore: @unchecked Sendable {

    static let schema = """
    CREATE TABLE IF NOT EXISTS selections (
        id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS uploads (
        item_id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS manifest_meta (
        k TEXT PRIMARY KEY,
        v INTEGER NOT NULL
    );
    """

    private let store: EncryptedSQLiteStore
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var url: URL { store.url }

    init(at url: URL, kekSource: EncryptedSQLiteKEKSource) throws {
        self.store = try EncryptedSQLiteStore(at: url, schema: Self.schema, kekSource: kekSource)
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: Selections

    func loadSelections() -> [WatchSyncSelection] {
        lock.lock()
        defer { lock.unlock() }
        var out: [WatchSyncSelection] = []
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM selections", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 0) else { continue }
            let sealed = Data(bytes: blobPtr, count: Int(sqlite3_column_bytes(stmt, 0)))
            guard let plain = store.decrypt(sealed),
                  let sel = try? decoder.decode(WatchSyncSelection.self, from: plain) else { continue }
            out.append(sel)
        }
        return out.sorted { $0.createdDate < $1.createdDate }
    }

    @discardableResult
    func upsertSelection(_ selection: WatchSyncSelection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? encoder.encode(selection),
              let sealed = store.encrypt(plain) else { return false }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO selections(id, payload) VALUES (?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, selection.id.uuidString, -1, ENC_SQLITE_TRANSIENT)
        return sealed.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    @discardableResult
    func deleteSelection(id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM selections WHERE id = ?", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, ENC_SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: Uploaded-item index

    func loadUploads() -> [String: WatchUploadedItem] {
        lock.lock()
        defer { lock.unlock() }
        var out: [String: WatchUploadedItem] = [:]
        var stmt: OpaquePointer?
        guard store.prepare("SELECT item_id, payload FROM uploads", &stmt) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let blobPtr = sqlite3_column_blob(stmt, 1) else { continue }
            let id = String(cString: idPtr)
            let sealed = Data(bytes: blobPtr, count: Int(sqlite3_column_bytes(stmt, 1)))
            guard let plain = store.decrypt(sealed),
                  let item = try? decoder.decode(WatchUploadedItem.self, from: plain) else { continue }
            out[id] = item
        }
        return out
    }

    @discardableResult
    func upsertUpload(_ item: WatchUploadedItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? encoder.encode(item),
              let sealed = store.encrypt(plain) else { return false }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO uploads(item_id, payload) VALUES (?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, item.entry.id, -1, ENC_SQLITE_TRANSIENT)
        return sealed.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    @discardableResult
    func deleteUpload(itemId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM uploads WHERE item_id = ?", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, itemId, -1, ENC_SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: Manifest revision

    var manifestRev: Int {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT v FROM manifest_meta WHERE k = 'rev'", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    func setManifestRev(_ rev: Int) {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO manifest_meta(k, v) VALUES ('rev', ?)", &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(rev))
        _ = sqlite3_step(stmt)
    }

    func close() {
        store.close()
    }
}
