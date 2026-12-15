//
//  OfflineChangeJournal.swift
//  EnterSpaceShared
//
//  The record of changes made in the Files app / Finder that have not reached
//  the service yet: a create, edit, rename, move or delete the File Provider
//  extension tried while the remote could not be reached (or that failed for
//  any reason the system retries).
//
//  WHO HOLDS WHAT
//  The SYSTEM holds the change itself: the edited file's bytes and the pending
//  operation live in its own database, and it runs the operation again until it
//  succeeds. This journal never holds file contents and is never the only copy
//  of anything. It holds what the system does not show and the extension needs:
//    - that the operation was tried before (so its next run is a REPLAY, and
//      gets the conflict checks a first attempt does not need);
//    - when it was first tried and against which version (the delete of a
//      folder is refused if something in it changed on the service since);
//    - how it ended when it did not simply succeed (kept both versions, refused),
//      so the app can say so.
//
//  A replay interrupted half-way (the extension is killed during the upload)
//  leaves the entry in place: the next run is still a replay.
//
//  Encrypted like the Keep Offline registry: an EncryptedSQLiteStore under the
//  stable offline-files key, rows sealed, the key column a SHA-256. The
//  extension is the only writer and opens the store per operation (no
//  connection stays open into suspension). The app reads it read-only.
//

import CryptoKit
import Foundation
import SQLite3

nonisolated struct OfflineChange: Codable, Equatable, Identifiable {

    enum Kind: String, Codable, CaseIterable {
        case create, modify, rename, move, delete
        /// Not a change waiting to upload: an upload that DID reach the service,
        /// whose version could not be read back because the service went away
        /// right after. The system was given a provisional version
        /// (`baseModTime`); `size` and `uploadedDate` say what was uploaded, so
        /// a later edit or delete can recognise the service's copy as that
        /// upload instead of someone else's change. Never shown in the app.
        case unconfirmedUpload

        /// The kinds a person made (everything but bookkeeping).
        static let userChanges: [Kind] = [.create, .modify, .rename, .move, .delete]
    }

    enum State: String, Codable {
        /// Not on the service yet. The system will run it again.
        case pending
        /// Finished, but not as asked: both versions were kept.
        case keptBoth
        /// Finished, but not as asked: the change was refused and the service's
        /// version was put back.
        case refused
    }

    /// Opaque row key: SHA-256 of kind + identifier.
    var id: String
    var kind: Kind
    /// The item's identifier, "<remote>/<path>".
    var identifier: String
    /// Where a rename or move was taking it.
    var targetIdentifier: String?
    var isFolder: Bool
    /// The version the change was based on (the service's modification time
    /// the system last knew), and that version's size.
    var baseModTime: String?
    var baseSize: Int64?
    /// Size of the new contents, for a create or modify.
    var size: Int64?
    var firstAttempt: Date
    var lastAttempt: Date
    var attempts: Int
    var lastError: String?
    var state: State
    /// For a resolved entry: what was done (the conflict copy's name, why it was refused).
    var note: String?
    var resolvedAt: Date?
    /// For `.unconfirmedUpload`: the uploaded file's own modification date.
    var uploadedDate: Date?

    var remote: String { String(identifier.split(separator: "/", maxSplits: 1).first ?? "") }
    var path: String {
        let parts = identifier.split(separator: "/", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : ""
    }
    var name: String { (identifier as NSString).lastPathComponent }
}

nonisolated final class OfflineChangeJournal: @unchecked Sendable {

    static let schema = """
    CREATE TABLE IF NOT EXISTS changes (
        id TEXT PRIMARY KEY,
        payload BLOB NOT NULL
    );
    """

    /// Resolved entries (kept both, refused) are kept this long for the record.
    static let resolvedLifetime: TimeInterval = 14 * 24 * 3600
    /// Error text is trimmed to this many characters.
    static let maxErrorLength = 300

    static func defaultDirectory() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library/Application Support/OfflineChanges", isDirectory: true)
    }

    /// The extension's journal: read-write, under whatever key the app already
    /// made (never a new one). With no key yet the journal does nothing.
    static let shared = OfflineChangeJournal(
        directory: defaultDirectory(),
        kekSource: { StableLocalDBKEK.existingKEKSource(for: .offlineFiles) })

    private let directory: URL?
    private let kekSource: () -> EncryptedSQLiteKEKSource?
    private let readOnly: Bool
    private let lock = NSLock()
    /// True once this process has seen the journal hold nothing: the common
    /// case, and then a successful operation costs no database access at all.
    private var knownEmpty = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(directory: URL?, kekSource: @escaping () -> EncryptedSQLiteKEKSource?, readOnly: Bool = false) {
        self.directory = directory
        self.kekSource = kekSource
        self.readOnly = readOnly
        encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970
    }

    var fileURL: URL? { directory?.appendingPathComponent("journal.sqlite") }

    static func key(kind: OfflineChange.Kind, identifier: String) -> String {
        SHA256.hash(data: Data("\(kind.rawValue)\u{0}\(identifier)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Store access

    /// Open, use, close. nil when there is no journal to open (and, for a
    /// reader, never creates one).
    private func withStore<T>(create: Bool, _ body: (EncryptedSQLiteStore) -> T) -> T? {
        guard let fileURL else { return nil }
        let exists = FileManager.default.fileExists(atPath: fileURL.path)
        if !exists && (readOnly || !create) { return nil }
        guard let source = kekSource(),
              let store = try? EncryptedSQLiteStore(at: fileURL, schema: Self.schema, kekSource: source,
                                                    releasesOnSuspension: false, readOnly: readOnly) else { return nil }
        defer { store.close() }
        return body(store)
    }

    private func read(_ store: EncryptedSQLiteStore, id: String) -> OfflineChange? {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM changes WHERE id = ?", &stmt) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ENC_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = sqlite3_column_blob(stmt, 0) else { return nil }
        let sealed = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
        guard let plain = store.decrypt(sealed) else { return nil }
        return try? decoder.decode(OfflineChange.self, from: plain)
    }

    private func readAll(_ store: EncryptedSQLiteStore) -> [OfflineChange] {
        var out: [OfflineChange] = []
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM changes", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blob = sqlite3_column_blob(stmt, 0) else { continue }
            let sealed = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 0)))
            guard let plain = store.decrypt(sealed),
                  let change = try? decoder.decode(OfflineChange.self, from: plain) else { continue }
            out.append(change)
        }
        return out
    }

    @discardableResult
    private func write(_ store: EncryptedSQLiteStore, _ change: OfflineChange) -> Bool {
        guard let plain = try? encoder.encode(change), let sealed = store.encrypt(plain) else { return false }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO changes(id, payload) VALUES (?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, change.id, -1, ENC_SQLITE_TRANSIENT)
        return sealed.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private func remove(_ store: EncryptedSQLiteStore, id: String) {
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM changes WHERE id = ?", &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ENC_SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    private func count(_ store: EncryptedSQLiteStore) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM changes", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    // MARK: - Reading

    /// Every entry, oldest first. Empty when there is no journal or no key.
    func all() -> [OfflineChange] {
        lock.lock()
        defer { lock.unlock() }
        let entries = withStore(create: false) { readAll($0) } ?? []
        if !readOnly { knownEmpty = entries.isEmpty }
        return entries.sorted { $0.firstAttempt < $1.firstAttempt }
    }

    /// Changes still waiting to reach the service.
    var pending: [OfflineChange] { all().filter { $0.state == .pending && $0.kind != .unconfirmedUpload } }

    /// The PENDING entry for this operation, if it was tried before and has not
    /// reached the service: its next run is a replay.
    func pendingEntry(kind: OfflineChange.Kind, identifier: String) -> OfflineChange? {
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return nil }
        guard let found = withStore(create: false, { store -> (entry: OfflineChange?, total: Int) in
            (read(store, id: Self.key(kind: kind, identifier: identifier)), count(store))
        }) else {
            knownEmpty = true
            return nil
        }
        knownEmpty = found.total == 0
        return found.entry?.state == .pending ? found.entry : nil
    }

    /// An upload reached the service but its version could not be read back.
    /// `provisionalVersion` is what the system was told instead.
    /// `started` is when the upload began; `now` is when it finished. A
    /// service that stamps files with the time they arrive (plain WebDAV
    /// does) will date its copy inside that window.
    func noteUnconfirmedUpload(identifier: String, provisionalVersion: String, size: Int64, uploadedDate: Date?,
                               started: Date, now: Date = Date()) {
        guard !readOnly else { return }
        lock.lock()
        defer { lock.unlock() }
        let change = OfflineChange(id: Self.key(kind: .unconfirmedUpload, identifier: identifier), kind: .unconfirmedUpload,
                                   identifier: identifier, targetIdentifier: nil, isFolder: false,
                                   baseModTime: provisionalVersion, baseSize: nil, size: size,
                                   firstAttempt: min(started, now), lastAttempt: now, attempts: 1, lastError: nil,
                                   state: .pending, note: nil, resolvedAt: nil, uploadedDate: uploadedDate)
        if withStore(create: true, { write($0, change) }) == true { knownEmpty = false }
    }

    /// The unconfirmed upload on record for `identifier`, if the system still
    /// holds the provisional version it was given (`version`).
    func unconfirmedUpload(identifier: String, version: String?) -> OfflineChange? {
        guard let version, let entry = entry(kind: .unconfirmedUpload, identifier: identifier),
              entry.baseModTime == version else { return nil }
        return entry
    }

    /// The entry for this operation in whatever state, nil when there is none.
    func entry(kind: OfflineChange.Kind, identifier: String) -> OfflineChange? {
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return nil }
        return withStore(create: false) { read($0, id: Self.key(kind: kind, identifier: identifier)) } ?? nil
    }

    /// Drop the entry for this operation whatever its state (the operation
    /// was since carried out as asked).
    func forget(kind: OfflineChange.Kind, identifier: String) {
        guard !readOnly else { return }
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return }
        let remaining = withStore(create: false) { store -> Int in
            remove(store, id: Self.key(kind: kind, identifier: identifier))
            return count(store)
        }
        knownEmpty = (remaining ?? 0) == 0
    }

    // MARK: - Writing (the extension)

    /// The operation failed and will be retried: remember it (first time), or
    /// count another attempt. The first attempt's time and base version are kept.
    @discardableResult
    func recordFailure(kind: OfflineChange.Kind, identifier: String, targetIdentifier: String? = nil, isFolder: Bool,
                       baseModTime: String?, baseSize: Int64?, size: Int64?, error: String, now: Date = Date()) -> OfflineChange? {
        guard !readOnly else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let id = Self.key(kind: kind, identifier: identifier)
        let written: OfflineChange? = withStore(create: true) { store -> OfflineChange? in
            var change: OfflineChange
            if let existing = read(store, id: id), existing.state == .pending {
                change = existing
                change.attempts += 1
                change.lastAttempt = now
            } else {
                change = OfflineChange(id: id, kind: kind, identifier: identifier, targetIdentifier: targetIdentifier, isFolder: isFolder,
                                       baseModTime: baseModTime, baseSize: baseSize, size: size,
                                       firstAttempt: now, lastAttempt: now, attempts: 1, lastError: nil,
                                       state: .pending, note: nil, resolvedAt: nil, uploadedDate: nil)
            }
            change.targetIdentifier = targetIdentifier ?? change.targetIdentifier
            change.size = size ?? change.size
            change.lastError = String(error.prefix(Self.maxErrorLength))
            return write(store, change) ? change : nil
        } ?? nil
        if written != nil { knownEmpty = false }
        return written
    }

    /// The operation reached the service as asked: forget it. An entry already
    /// marked kept-both or refused stays (that outcome is the record).
    func resolve(kind: OfflineChange.Kind, identifier: String) {
        guard !readOnly else { return }
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return }
        let id = Self.key(kind: kind, identifier: identifier)
        let remaining = withStore(create: false) { store -> Int in
            if read(store, id: id)?.state == .pending { remove(store, id: id) }
            return count(store)
        }
        knownEmpty = (remaining ?? 0) == 0
    }

    /// The operation is finished, but not as asked (both versions kept, or
    /// refused). Only recorded for a replay: a first attempt that ends this
    /// way was never an offline change.
    func recordOutcome(kind: OfflineChange.Kind, identifier: String, state: OfflineChange.State, note: String, now: Date = Date()) {
        guard !readOnly, state != .pending else { return }
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return }
        let id = Self.key(kind: kind, identifier: identifier)
        _ = withStore(create: false) { store in
            guard var change = read(store, id: id), change.state == .pending else { return }
            change.state = state
            change.note = note
            change.resolvedAt = now
            change.lastError = nil
            write(store, change)
        }
    }

    /// Drop resolved entries past their lifetime. Returns how many entries remain.
    @discardableResult
    func prune(now: Date = Date()) -> Int {
        guard !readOnly else { return all().count }
        lock.lock()
        defer { lock.unlock() }
        if knownEmpty { return 0 }
        let remaining = withStore(create: false) { store -> Int in
            for change in readAll(store) {
                if let resolvedAt = change.resolvedAt, now.timeIntervalSince(resolvedAt) > Self.resolvedLifetime {
                    remove(store, id: change.id)
                } else if change.kind == .unconfirmedUpload, now.timeIntervalSince(change.firstAttempt) > Self.resolvedLifetime {
                    remove(store, id: change.id)
                }
            }
            return count(store)
        } ?? 0
        knownEmpty = remaining == 0
        return remaining
    }

    /// The user dismissed a resolved entry in the app. (The app's own journal
    /// object, read-write.) A pending entry cannot be dismissed: the system
    /// still holds that change.
    func dismissResolved(id: String) {
        guard !readOnly else { return }
        lock.lock()
        defer { lock.unlock() }
        _ = withStore(create: false) { store in
            if let change = read(store, id: id), change.state != .pending { remove(store, id: id) }
        }
    }
}

// MARK: - Replay decisions

/// What a REPLAYED operation (one with a pending journal entry) does when the
/// service may have changed since it was first tried. Pure, so unit tested.
/// The rule throughout: never overwrite or delete a version nobody chose to lose.
nonisolated enum OfflineReplay {

    typealias ServerState = FileProviderVersioning.ServerState

    /// The version the system is given for an upload whose real version could
    /// not be read back: the uploaded file's own date, to the second (what a
    /// service that keeps whole seconds will report; any other is recognised
    /// through the journal's record of the upload).
    static func provisionalVersion(uploadedDate: Date?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: uploadedDate ?? Date())
    }

    /// How far the service's clock may be from this device's when matching a
    /// copy to the upload that made it.
    static let uploadWindowSlack: TimeInterval = 5

    /// The service's copy differs from the base version, but the base is the
    /// provisional version of an upload on record, and the service's copy IS
    /// that upload: nothing changed.
    static func isTheUnconfirmedUpload(_ record: OfflineChange?, server: ServerState?) -> Bool {
        guard let record, record.kind == .unconfirmedUpload, let size = record.size,
              let server, server.size == size else { return false }
        // The service kept the uploaded file's own date...
        if isOwnFinishedUpload(localSize: size, localDates: [record.uploadedDate], server: server) { return true }
        // ...or stamped it with the time it arrived (plain WebDAV and others
        // cannot be told a date): then it is dated while the upload ran, give
        // or take the two clocks.
        guard let serverDate = server.modTime.parseRcloneModTime() else { return false }
        return serverDate >= record.firstAttempt.addingTimeInterval(-uploadWindowSlack)
            && serverDate <= record.lastAttempt.addingTimeInterval(uploadWindowSlack)
    }

    /// The service already holds exactly what this upload would send: an
    /// earlier run of the same replay got the bytes there and was interrupted
    /// before it could say so. Same size, and the service's date is the local
    /// file's date (rclone carries it over) to within the precision services
    /// keep. `localDates` are the dates the upload may have been stamped with.
    static func isOwnFinishedUpload(localSize: Int64, localDates: [Date?], server: ServerState?) -> Bool {
        guard let server, localSize >= 0, server.size == localSize,
              let serverDate = server.modTime.parseRcloneModTime() else { return false }
        return localDates.compactMap { $0 }.contains { abs($0.timeIntervalSince(serverDate)) <= 1 }
    }

    enum Create: Equatable {
        /// Nothing on the service under that name: upload.
        case upload
        /// An interrupted earlier run already put it there: report success.
        case alreadyUploaded
        /// Someone else's file is there: upload beside it under a conflict name.
        case keepBoth
    }

    static func create(localSize: Int64, localDates: [Date?], server: ServerState?) -> Create {
        guard server != nil else { return .upload }
        return isOwnFinishedUpload(localSize: localSize, localDates: localDates, server: server) ? .alreadyUploaded : .keepBoth
    }

    enum Modify: Equatable {
        /// Run the ordinary upload path (which has its own conflict check).
        case proceed
        /// An interrupted earlier run already uploaded this save.
        case alreadyUploaded
    }

    static func modify(localSize: Int64, localDates: [Date?], server: ServerState?) -> Modify {
        isOwnFinishedUpload(localSize: localSize, localDates: localDates, server: server) ? .alreadyUploaded : .proceed
    }

    enum Delete: Equatable {
        case delete
        /// Already gone on the service: nothing to do.
        case alreadyGone
        /// Changed on the service since the delete was asked: keep it.
        case refuse(String)
        /// The service could not be asked what it holds: do nothing yet. (A
        /// delete started "to see if it works" keeps retrying inside rclone
        /// and can go through minutes later, after the service is back and
        /// over whatever changed there.)
        case cannotAsk
    }

    /// A file: refused when the service's copy is no longer the version the
    /// delete was based on.
    static func deleteFile(base: String?, baseSize: Int64?, server: ServerState?) -> Delete {
        guard let server else { return .alreadyGone }
        return FileProviderVersioning.serverChanged(base: base, baseSize: baseSize, server: server)
            ? .refuse("changed on the service after it was deleted here") : .delete
    }

    /// A folder: refused when it holds something that was not there when the
    /// delete was asked, or something modified since. `knownChildren` is the
    /// last listing the system was given (nil when none is kept: then only
    /// dates can tell). `truncated` means the folder was too large to check.
    static func deleteFolder(firstAttempt: Date, knownChildren: Set<String>?,
                             tree: [(relative: String, isDir: Bool, modTime: String)], truncated: Bool) -> Delete {
        if truncated { return .refuse("too large to check for changes made on the service; delete it again while connected") }
        for entry in tree {
            if !entry.relative.contains("/"), let knownChildren, !knownChildren.contains(entry.relative) {
                return .refuse("something was added to it on the service after it was deleted here")
            }
            if !entry.isDir, let date = entry.modTime.parseRcloneModTime(), date > firstAttempt {
                return .refuse("something in it changed on the service after it was deleted here")
            }
        }
        return .delete
    }

    enum Rename: Equatable {
        case rename
        /// The source is gone and the destination is there: already done.
        case alreadyDone
        /// Something else already has the new name: use a conflict name.
        case keepBoth
    }

    static func rename(sourceExists: Bool, destinationExists: Bool) -> Rename {
        if destinationExists { return sourceExists ? .keepBoth : .alreadyDone }
        return .rename
    }

    /// Errors that end an operation rather than leave it pending: a refusal the
    /// system does not retry is not a change waiting to upload.
    static func leavesChangePending(domain: String, code: Int) -> Bool {
        if domain == FileProviderLogic.fileProviderErrorDomain {
            // serverUnreachable / cannotSynchronize / insufficientQuota / notAuthenticated are retried.
            return [-1004, -2005, -1003, -1000].contains(code)
        }
        if domain == "com.blainemiller.ReSpace" { return false }   // our own refusals with a message
        if domain == NSPOSIXErrorDomain && code == Int(EBUSY) { return false }   // locked by another device
        return true
    }
}
