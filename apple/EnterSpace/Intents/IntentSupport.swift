//
//  IntentSupport.swift
//  Enter Space
//
//  Shared plumbing for the App Intents catalog:
//  - EnterSpaceIntentError, the user-facing intent error type,
//  - RemoteEntity / FolderEntity (+ queries) used across intents,
//  - IntentServices: injectable seams so unit tests can drive intents
//    against mocks (file operations, offline pins) without rclone, the
//    network, or the Keychain,
//  - LiveIntentFileOperations: the production implementation routed
//    through the SAME app-side layers the UI uses (RemoteFiles.* over
//    the embedded rclone RC server / native librclone calls), so
//    versioning backups and Spotlight bookkeeping behave identically.
//
//  Privacy: none of the entities defined here conform to IndexedEntity.
//  FileEntity (the only Spotlight-donated entity) is populated solely
//  from SpotlightIndexManager's catalog, which routes every item through
//  SpotlightIndexPolicy.shouldIndex — intents never widen what reaches
//  the Spotlight index.
//

import Foundation
import AppIntents

// MARK: - Error

enum EnterSpaceIntentError: Error, CustomLocalizedStringResourceConvertible {
    case message(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .message(let text): return "\(text)"
        }
    }
}

// MARK: - Service seams (test injection)

/// File operations the intents need, expressed as a protocol so tests can
/// substitute an in-memory mock. The live implementation talks to the
/// embedded rclone server through the same RemoteFiles/DirectRclone layers
/// the UI uses.
protocol IntentFileOperating: Sendable {
    /// Make sure the backend is reachable (starts the RC server if needed).
    func ensureReady() async throws
    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws
    /// Move/rename — handles same-remote renames and cross-remote moves.
    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws
    func deleteFile(remote: String, path: String) async throws
    func mkdir(remote: String, path: String) async throws
    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws
    func download(remote: String, path: String, to destination: URL) async throws
    func publicLink(remote: String, path: String, expire: String?) async throws -> String
    func writeText(remote: String, path: String, text: String) async throws
    /// Recursive size of a subtree: (fileCount, totalBytes).
    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64)
    /// Stat a single file; nil when it doesn't exist.
    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)?
    /// Flat per-item size map for the Space Inspector intent: every file AND
    /// every folder under `path`, keyed by its path RELATIVE to the scan root,
    /// with the value being that item's total bytes (a folder's value is the sum
    /// of everything inside it). Lets Shortcuts consume a flat path→size table.
    func flatSizeTree(remote: String, path: String) async throws -> [(path: String, bytes: Int64)]
    /// SHA-256 of the file as the remote holds it (computed from its bytes
    /// when the backend has no native SHA-256); nil when it can't be had.
    func remoteSHA256(remote: String, path: String) async throws -> String?
    /// Immediate subfolders of `path` (full paths from the remote's root).
    func listFolders(remote: String, path: String) async throws -> [String]
}

extension IntentFileOperating {
    func listFolders(remote: String, path: String) async throws -> [String] { [] }
    func remoteSHA256(remote: String, path: String) async throws -> String? { nil }
    // Default so test mocks that don't implement it still compile.
    func flatSizeTree(remote: String, path: String) async throws -> [(path: String, bytes: Int64)] { [] }
}

/// Offline-pin operations the pin intents need. OfflinePinManager conforms
/// directly; tests use a mock that never touches disk or the Keychain.
@MainActor
protocol OfflinePinIntentManaging: AnyObject {
    var pins: [OfflinePin] { get }
    /// Reason the most recent pin attempt could not proceed (encryption
    /// locked / db / network gate), so Shortcuts surfaces a real message
    /// instead of a generic failure.
    var lastPinError: String? { get }
    @discardableResult
    func pin(remote: String, path: String, wifiOnly: Bool) -> OfflinePin?
    func unpin(id: UUID)
    func syncNow(pinId: UUID, manual: Bool) async
}

extension OfflinePinManager: OfflinePinIntentManaging {}

/// Central injection point. Production values by default; tests swap them.
enum IntentServices {
    /// File ops backend. Nonisolated static var is fine here: it is only
    /// reassigned by tests before driving an intent.
    nonisolated(unsafe) static var fileOps: any IntentFileOperating =
        LockdownFileOperations(base: LiveIntentFileOperations())

    @MainActor static var pinManager: any OfflinePinIntentManaging = OfflinePinManager.shared

    /// Best-effort warm-up for entity QUERIES (picker population), not intent
    /// execution. App Intent queries can run in a freshly-launched background
    /// process where the rclone engine isn't started. For users with rclone
    /// config encryption, `SpotlightIndexManager.discoverSources()` must
    /// decrypt `rclone.conf` through the Go layer — which only works once the
    /// config is loaded — so the Storage Source / Folder pickers come up EMPTY
    /// until the backend is up. This loads it on demand. Unlike `ensureReady()`
    /// it never throws: a picker should degrade to "what we can enumerate"
    /// rather than fail, and plaintext-conf users don't need it at all.
    static func warmSourcesForQuery() async {
        try? await fileOps.ensureReady()
    }
}

// MARK: - Free plan

/// Shortcuts and Siri are automation, which needs a plan. Every intent that
/// does work asks this first; opening and searching do not.
enum IntentPlan {
    static func require() throws {
        if !FreeAccess.automationAllowed {
            throw EnterSpaceIntentError.message(
                String(localized: "Shortcuts are part of a paid plan. Paid plans are optional."))
        }
    }
}

// MARK: - Lockdown

/// A Shortcut reaches storage without showing the app, so it does not get past
/// Lockdown: it fails until the person has unlocked the storage in the app.
enum IntentLockdown {
    /// Replaced by tests.
    nonisolated(unsafe) static var isLocked: @Sendable (String) -> Bool = defaultIsLocked

    static let defaultIsLocked: @Sendable (String) -> Bool = { remote in
        #if os(tvOS)
        return false
        #else
        return ESLockdown.isLocked(remote)
        #endif
    }

    static func require(_ remotes: String...) throws {
        let names = remotes.map { $0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? $0 }
        if names.contains(where: { isLocked($0) }) {
            throw EnterSpaceIntentError.message(
                String(localized: "This storage is locked. Unlock it in Enter Space and try again."))
        }
    }
}

/// `base`, refused for locked storage.
struct LockdownFileOperations: IntentFileOperating {
    let base: any IntentFileOperating

    func ensureReady() async throws { try await base.ensureReady() }
    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        try IntentLockdown.require(srcRemote, dstRemote)
        try await base.copy(srcRemote: srcRemote, srcPath: srcPath, dstRemote: dstRemote, dstPath: dstPath)
    }
    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        try IntentLockdown.require(srcRemote, dstRemote)
        try await base.move(srcRemote: srcRemote, srcPath: srcPath, dstRemote: dstRemote, dstPath: dstPath)
    }
    func deleteFile(remote: String, path: String) async throws {
        try IntentLockdown.require(remote)
        try await base.deleteFile(remote: remote, path: path)
    }
    func mkdir(remote: String, path: String) async throws {
        try IntentLockdown.require(remote)
        try await base.mkdir(remote: remote, path: path)
    }
    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws {
        try IntentLockdown.require(remote)
        try await base.upload(remote: remote, destinationPath: destinationPath, sourceFile: sourceFile)
    }
    func download(remote: String, path: String, to destination: URL) async throws {
        try IntentLockdown.require(remote)
        try await base.download(remote: remote, path: path, to: destination)
    }
    func publicLink(remote: String, path: String, expire: String?) async throws -> String {
        try IntentLockdown.require(remote)
        return try await base.publicLink(remote: remote, path: path, expire: expire)
    }
    func writeText(remote: String, path: String, text: String) async throws {
        try IntentLockdown.require(remote)
        try await base.writeText(remote: remote, path: path, text: text)
    }
    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) {
        try IntentLockdown.require(remote)
        return try await base.sizeOf(remote: remote, path: path)
    }
    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? {
        try IntentLockdown.require(remote)
        return try await base.fileInfo(remote: remote, path: path)
    }
    func flatSizeTree(remote: String, path: String) async throws -> [(path: String, bytes: Int64)] {
        try IntentLockdown.require(remote)
        return try await base.flatSizeTree(remote: remote, path: path)
    }
    func remoteSHA256(remote: String, path: String) async throws -> String? {
        try IntentLockdown.require(remote)
        return try await base.remoteSHA256(remote: remote, path: path)
    }
    func listFolders(remote: String, path: String) async throws -> [String] {
        try IntentLockdown.require(remote)
        return try await base.listFolders(remote: remote, path: path)
    }
}

// MARK: - Live file operations

struct LiveIntentFileOperations: IntentFileOperating {

    func ensureReady() async throws {
        let ready = await Rclone.getInstance().ensureServerRunning()
        guard ready else {
            throw EnterSpaceIntentError.message(
                "Enter Space's storage engine couldn't start. Open the app once and try again.")
        }
    }

    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.copyWithStringPaths(
                srcRemote: srcRemote, srcPath: srcPath,
                dstRemote: dstRemote, dstPath: dstPath
            ) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.rename(srcRemote: srcRemote, srcPath: srcPath, dstRemote: dstRemote, dstPath: dstPath) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func deleteFile(remote: String, path: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.delete(remote: remote, path: path, progressHandler: nil) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
        // Keep Spotlight in sync, exactly like the file browser's delete.
        await MainActor.run {
            SpotlightIndexManager.shared.fileWasDeleted(remote: remote, path: path)
        }
    }

    func mkdir(remote: String, path: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.mkdir(remote: remote, path: URL.remotePath(path)) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.upload(
                remote: remote,
                path: destinationPath,
                source: sourceFile,
                progress: Progress(),
                preserveSource: true
            ) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func download(remote: String, path: String, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(
                remote: remote,
                path: URL.remotePath(path),
                destination: destination,
                progress: Progress()
            ) { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
        }
    }

    func publicLink(remote: String, path: String, expire: String?) async throws -> String {
        let link = try await DirectRcloneInterface.shared.createPublicLink(
            remote: remote, path: path, expire: expire, unlink: false)
        // Persist alongside the links the in-app UI generates so it shows in
        // (and can be revoked from) the Public Links screen.
        let createdAt = Date()
        let stored = StoredPublicLink(
            url: link,
            remote: remote,
            path: path,
            createdAt: createdAt,
            expiresAt: PublicLinkStorage.parseExpiration(expire, from: createdAt)
        )
        PublicLinkStorage.shared.saveLink(stored)
        return link
    }

    func writeText(remote: String, path: String, text: String) async throws {
        // Match the code editor's save path: versioning backup first (when
        // configured for the remote), then a native streaming write.
        if SharedData.isVersioningEnabled(for: remote) {
            _ = try? await DirectRcloneInterface.shared.backupBeforeModify(remote: remote, path: path)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-write-\(UUID().uuidString)")
        try text.write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let progressPath = FileManager.default.temporaryDirectory
            .appendingPathComponent(".upload_progress_\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: progressPath) }
        if let error = Rclone.getInstance().writeFileNative(
            sourcePath: tempURL.path,
            remotePath: "\(remote):\(path)",
            progressPath: progressPath
        ) {
            throw error
        }
    }

    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) {
        struct SizeResponse: Decodable {
            let count: Int
            let bytes: Int64
        }
        let opts: [String: Any] = ["fs": "\(remote):", "remote": path]
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        let decoded = try await Rclone.getInstance().requestAsync(
            queryString: "operations/size",
            jsonData: jsonData,
            timeout: 300,
            decodeAs: SizeResponse.self
        )
        guard let decoded else {
            throw EnterSpaceIntentError.message("Couldn't measure \(remote):\(path).")
        }
        return (decoded.count, decoded.bytes)
    }

    func flatSizeTree(remote: String, path: String) async throws -> [(path: String, bytes: Int64)] {
        struct Item: Decodable { let Path: String; let Size: Int64; let IsDir: Bool }
        struct ListResponse: Decodable { let list: [Item] }
        let opts: [String: Any] = ["fs": "\(remote):", "remote": path, "opt": ["recurse": true]]
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        let decoded = try await Rclone.getInstance().requestAsync(
            queryString: "operations/list", jsonData: jsonData, timeout: 300,
            decodeAs: ListResponse.self)
        guard let decoded else {
            throw EnterSpaceIntentError.message("Couldn't list \(remote):\(path).")
        }
        // Files contribute their own size and roll up into every ancestor folder
        // so each folder key carries the total of everything beneath it.
        var sizes: [String: Int64] = [:]
        for item in decoded.list where !item.IsDir {
            sizes[item.Path, default: 0] += item.Size
            var comps = item.Path.split(separator: "/").map(String.init)
            comps.removeLast()
            var prefix = ""
            for c in comps {
                prefix = prefix.isEmpty ? c : "\(prefix)/\(c)"
                sizes[prefix, default: 0] += item.Size
            }
        }
        return sizes.map { (path: $0.key, bytes: $0.value) }.sorted { $0.path < $1.path }
    }

    func remoteSHA256(remote: String, path: String) async throws -> String? {
        struct Resp: Decodable { let hex: String? }
        let body: [String: Any] = [
            "fs": remote.hasSuffix(":") ? remote : "\(remote):",
            "remote": path,
            "hashType": "SHA-256",
            "download": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            Rclone.getInstance().request(
                queryString: "operations/hashsumfile", jsonData: data, timeout: 600,
                decodeAs: Resp.self
            ) { decoded, error in
                cont.resume(returning: error == nil ? decoded?.hex : nil)
            }
        }
    }

    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? {
        guard let info = try await DirectRcloneInterface.shared.getFileInfo(remote: remote, path: path) else {
            return nil
        }
        return Self.parseFileInfo(info)
    }

    /// rclone's GetFileInfo answers `{"exists":true,"name":…,"size":…,"modTime":…}`
    /// (lowercase keys). Reading only `Size` made every stat report 0 bytes, so
    /// Confirm File Stored always said "Size doesn't match". Accept both spellings.
    static func parseFileInfo(_ info: [String: Any]) -> (size: Int64, modTime: Date?, isDir: Bool) {
        func number(_ keys: [String]) -> Int64 {
            for key in keys {
                if let n = info[key] as? NSNumber { return n.int64Value }
                if let s = info[key] as? String, let v = Int64(s) { return v }
            }
            return 0
        }
        let size = number(["size", "Size"])
        let isDir = (info["isDir"] as? Bool) ?? (info["IsDir"] as? Bool) ?? false
        var modTime: Date?
        if let mod = (info["modTime"] as? String) ?? (info["ModTime"] as? String) {
            let plain = ISO8601DateFormatter()
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            modTime = plain.date(from: mod) ?? fractional.date(from: mod)
        }
        return (size, modTime, isDir)
    }

    func listFolders(remote: String, path: String) async throws -> [String] {
        struct Item: Decodable { let Name: String; let IsDir: Bool }
        struct ListResponse: Decodable { let list: [Item] }
        let opts: [String: Any] = [
            "fs": "\(remote):", "remote": path,
            "opt": ["dirsOnly": true, "noModTime": true, "noMimeType": true],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        let decoded = try await Rclone.getInstance().requestAsync(
            queryString: "operations/list", jsonData: jsonData, timeout: 30,
            decodeAs: ListResponse.self)
        // rclone's `Path` is relative to the fs ROOT, not the listed directory,
        // so prefixing it with `path` doubled every parent ("A/A/B"). `Name`
        // is the basename, which is what we want to append.
        return Self.childFolderPaths(
            parent: path, entries: (decoded?.list ?? []).map { ($0.Name, $0.IsDir) })
    }

    /// Full folder paths (from the remote's root) for the directory entries
    /// of one listing of `parent`, sorted naturally.
    static func childFolderPaths(parent: String, entries: [(name: String, isDir: Bool)]) -> [String] {
        entries.filter(\.isDir).map { entry in
            parent.isEmpty ? entry.name : "\(parent)/\(entry.name)"
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

// MARK: - RemoteEntity

/// A storage source (rclone remote). Built from the same config parse the
/// Spotlight engine uses — no network needed to enumerate.
struct RemoteEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Storage Source")
    static var defaultQuery = RemoteEntityQuery()

    /// rclone remote name (config section, stable identity).
    var id: String

    @Property(title: "Name")
    var displayName: String

    @Property(title: "Type")
    var type: String

    var isEncrypted: Bool
    var isPrivate: Bool

    init(source: SpotlightSource) {
        self.id = source.name
        self.isEncrypted = source.isEncrypted
        self.isPrivate = source.isPrivate
        self.displayName = RemoteEntity.cleanDisplayName(source.displayName)
        self.type = source.type
    }

    /// Strip the internal `__device_<uuid>__` prefix some local storage remotes
    /// carry, so the Shortcuts picker shows the human name (e.g. "B2") instead
    /// of a UUID-prefixed identifier.
    static func cleanDisplayName(_ name: String) -> String {
        guard name.hasPrefix("__device_") else { return name }
        let start = name.index(name.startIndex, offsetBy: 9)
        guard let close = name.range(of: "__", range: start..<name.endIndex) else { return name }
        return String(name[close.upperBound...])
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(displayName)",
            subtitle: "\(type)",
            image: .init(systemName: isEncrypted ? "lock.icloud" : "externaldrive.badge.icloud")
        )
    }
}

struct RemoteEntityQuery: EntityQuery, EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [RemoteEntity] {
        await IntentServices.warmSourcesForQuery()
        return SpotlightIndexManager.discoverSources()
            .filter { identifiers.contains($0.name) }
            .map(RemoteEntity.init(source:))
    }

    func entities(matching string: String) async throws -> [RemoteEntity] {
        await IntentServices.warmSourcesForQuery()
        return SpotlightIndexManager.discoverSources()
            .filter {
                $0.displayName.localizedCaseInsensitiveContains(string)
                    || $0.name.localizedCaseInsensitiveContains(string)
            }
            .map(RemoteEntity.init(source:))
    }

    /// Private (hidden) sources are usable when explicitly chosen but are
    /// not volunteered in suggestions — same spirit as the app hiding them
    /// behind authentication on Apple TV.
    func suggestedEntities() async throws -> [RemoteEntity] {
        await IntentServices.warmSourcesForQuery()
        return SpotlightIndexManager.discoverSources()
            .filter { !$0.isPrivate }
            .map(RemoteEntity.init(source:))
    }
}

// MARK: - FolderEntity

/// A folder on a storage source. id format: "esfolder|<remote>|<path>"
/// ("" path = the remote's root). String queries also accept the literal
/// "Remote:path" form so any folder is reachable, indexed or not.
struct FolderEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Folder")
    static var defaultQuery = FolderEntityQuery()

    var id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Storage")
    var remoteDisplayName: String

    @Property(title: "Path")
    var path: String

    /// rclone remote name.
    var remote: String

    init(remote: String, path: String, remoteDisplayName: String? = nil) {
        let normalized = OfflinePin.normalize(path)
        self.id = Self.identifier(remote: remote, path: normalized)
        self.remote = remote
        self.path = normalized
        self.name = normalized.split(separator: "/").last.map(String.init) ?? remote
        self.remoteDisplayName = remoteDisplayName
            ?? DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
    }

    static func identifier(remote: String, path: String) -> String {
        "esfolder|\(remote)|\(path)"
    }

    static func parseIdentifier(_ identifier: String) -> (remote: String, path: String)? {
        let parts = identifier.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "esfolder", !parts[1].isEmpty else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    /// Parse a literal "Remote:path/inside" string against known sources.
    static func fromLiteral(_ string: String, sources: [SpotlightSource]) -> FolderEntity? {
        guard let colon = string.firstIndex(of: ":") else { return nil }
        let remotePart = String(string[..<colon])
        let pathPart = String(string[string.index(after: colon)...])
        guard let source = sources.first(where: {
            $0.name == remotePart || $0.displayName == remotePart
        }) else { return nil }
        return FolderEntity(remote: source.name, path: pathPart, remoteDisplayName: source.displayName)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(remoteDisplayName)\(path.isEmpty ? "" : "/\(path)")",
            image: .init(systemName: "folder")
        )
    }
}

struct FolderEntityQuery: EntityQuery, EntityStringQuery {

    func entities(for identifiers: [String]) async throws -> [FolderEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        return identifiers.compactMap { id in
            guard let (remote, path) = FolderEntity.parseIdentifier(id) else { return nil }
            let display = sources.first(where: { $0.name == remote })?.displayName
            return FolderEntity(remote: remote, path: path, remoteDisplayName: display)
        }
    }

    func entities(matching string: String) async throws -> [FolderEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        // Literal "Remote:path" form resolves directly.
        if let literal = FolderEntity.fromLiteral(string, sources: sources) {
            try await Self.requireExists(literal, using: IntentServices.fileOps)
            return [literal]
        }
        let needle = string.lowercased()
        let known = await Self.knownFolders(sources: sources)
        let live = await Self.liveFolders(sources: sources, maxDepth: 4, perRemoteCap: 600)
        return Array(
            Self.merged(known, live)
                .filter { $0.name.lowercased().contains(needle) || $0.path.lowercased().contains(needle)
                    || $0.remoteDisplayName.lowercased().contains(needle) }
                .prefix(50)
        )
    }

    func suggestedEntities() async throws -> [FolderEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        let known = await Self.knownFolders(sources: sources)
        let live = await Self.liveFolders(sources: sources, maxDepth: 2, perRemoteCap: 150)
        return Array(Self.merged(known, live).prefix(300))
    }

    /// Roots first (so every source stays reachable), then the rest, deduped.
    static func merged(_ a: [FolderEntity], _ b: [FolderEntity]) -> [FolderEntity] {
        var seen = Set<String>()
        let all = (a + b).filter { seen.insert($0.id).inserted }
        return all.filter { $0.path.isEmpty } + all.filter { !$0.path.isEmpty }
    }

    /// A typed "Remote:path" must name a folder that exists, so a typo fails
    /// here with a clear message instead of uploading into a new folder.
    /// The root always exists. A source that can't be reached doesn't block
    /// the literal: only a definite "not there" (or "that's a file") throws.
    static func requireExists(_ folder: FolderEntity, using ops: any IntentFileOperating) async throws {
        guard !folder.path.isEmpty else { return }
        let info: (size: Int64, modTime: Date?, isDir: Bool)?
        do {
            try await ops.ensureReady()
            info = try await ops.fileInfo(remote: folder.remote, path: folder.path)
        } catch {
            if error is EnterSpaceIntentError { throw error }
            return
        }
        guard let info, info.isDir else {
            throw EnterSpaceIntentError.message(
                "No folder “\(folder.path)” was found on \(folder.remoteDisplayName).")
        }
    }

    /// Recently walked folders per source, so reopening the picker or typing
    /// in the search field doesn't re-list the whole tree each time.
    private final class WalkCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (date: Date, paths: [String])] = [:]
        func get(_ key: String, maxAge: TimeInterval) -> [String]? {
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[key], Date().timeIntervalSince(e.date) < maxAge else { return nil }
            return e.paths
        }
        func set(_ key: String, _ paths: [String]) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = (Date(), paths)
        }
    }
    private static let walkCache = WalkCache()
    static let walkCacheLifetime: TimeInterval = 300

    /// Folders actually on each source, found breadth-first so shallow folders
    /// come first; each level's directories are listed concurrently. A source
    /// that is slow or offline is skipped after a bounded wait.
    static func liveFolders(sources: [SpotlightSource], maxDepth: Int, perRemoteCap: Int) async -> [FolderEntity] {
        let candidates = await MainActor.run {
            sources.filter { !$0.isPrivate && !IntentLockdown.isLocked($0.name) }
        }
        let ops = IntentServices.fileOps
        try? await ops.ensureReady()
        return await withTaskGroup(of: [FolderEntity].self) { group in
            for source in candidates {
                group.addTask {
                    let key = "\(source.name)|\(maxDepth)|\(perRemoteCap)"
                    let paths: [String]
                    if let cached = walkCache.get(key, maxAge: walkCacheLifetime) {
                        paths = cached
                    } else {
                        paths = await walk(remote: source.name, maxDepth: maxDepth,
                                           cap: perRemoteCap, ops: ops)
                        if !paths.isEmpty { walkCache.set(key, paths) }
                    }
                    return paths.map {
                        FolderEntity(remote: source.name, path: $0, remoteDisplayName: source.displayName)
                    }
                }
            }
            var out: [FolderEntity] = []
            for await part in group { out.append(contentsOf: part) }
            return out
        }
    }

    /// Breadth-first walk of one source, up to `maxDepth` levels and `cap`
    /// folders, listing up to 8 directories of a level at a time.
    static func walk(remote: String, maxDepth: Int, cap: Int,
                     ops: any IntentFileOperating, timeout: TimeInterval = 25) async -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var found: [String] = []
        var level = [""]
        var depth = 0
        while depth < maxDepth, !level.isEmpty, found.count < cap, Date() < deadline {
            var children: [[String]] = Array(repeating: [], count: level.count)
            await withTaskGroup(of: (Int, [String]).self) { group in
                var nextIndex = 0
                func addNext() {
                    guard nextIndex < level.count, Date() < deadline else { return }
                    let i = nextIndex; nextIndex += 1
                    let parent = level[i]
                    group.addTask { (i, (try? await ops.listFolders(remote: remote, path: parent)) ?? []) }
                }
                for _ in 0..<min(8, level.count) { addNext() }
                for await (i, result) in group {
                    children[i] = result
                    addNext()
                }
            }
            let next = children.flatMap { $0 }
            found.append(contentsOf: next)
            level = next
            depth += 1
        }
        return Array(found.prefix(cap))
    }

    /// Folders Enter Space already knows about without touching the
    /// network: remote roots, pinned folders, and parents of indexed files.
    @MainActor static func knownFolders(sources: [SpotlightSource]) -> [FolderEntity] {
        var seen = Set<String>()
        var out: [FolderEntity] = []

        func add(remote: String, path: String, display: String?) {
            if !path.isEmpty, IntentLockdown.isLocked(remote) { return }
            let entity = FolderEntity(remote: remote, path: path, remoteDisplayName: display)
            guard seen.insert(entity.id).inserted else { return }
            out.append(entity)
        }

        for source in sources where !source.isPrivate {
            add(remote: source.name, path: "", display: source.displayName)
        }
        for pin in IntentServices.pinManager.pins {
            let display = sources.first(where: { $0.name == pin.remote })?.displayName
            add(remote: pin.remote, path: pin.path, display: display)
        }
        for entry in SpotlightIndexManager.shared.catalogEntries().prefix(2000) {
            let folder = (entry.path as NSString).deletingLastPathComponent
            guard !folder.isEmpty else { continue }
            let display = sources.first(where: { $0.name == entry.remote })?.displayName
            add(remote: entry.remote, path: folder, display: display)
        }
        return out
    }
}

// MARK: - Ad-hoc FileEntity construction

extension FileEntity {
    /// Build a FileEntity for an arbitrary (remote, path) — used by intents
    /// whose outputs aren't necessarily in the Spotlight catalog. The id
    /// matches the catalog convention so indexed files round-trip.
    static func adHoc(
        remote: String,
        path: String,
        size: Int64,
        modificationDate: Date?,
        sources: [SpotlightSource]
    ) -> FileEntity {
        let display = sources.first(where: { $0.name == remote })?.displayName
            ?? DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
        return FileEntity(
            id: SpotlightIndexManager.identifier(remote: remote, path: path),
            name: (path as NSString).lastPathComponent,
            remote: remote,
            remoteDisplayName: display,
            path: path,
            size: size,
            modificationDate: modificationDate,
            isLocallyIndexed: false
        )
    }
}
