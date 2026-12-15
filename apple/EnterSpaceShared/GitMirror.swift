//
//  GitMirror.swift
//  EnterSpaceShared
//
//  Local Mirror persistence + orchestration. A "mirror" is a local folder that
//  shadows a (remoteName, remoteFolder) pair so the user can run real git
//  operations (or just edit with low latency) on a directory tree that lives
//  on a cloud remote. The actual file movement happens through the rclone RC
//  server (sync/copy / sync/sync / sync/bisync) — same surface that
//  ScheduledSyncManager already drives, so this avoids reinventing transport.
//
//  Mirror metadata is encoded as JSON into the App Group UserDefaults so the
//  list survives launches and is visible to siblings (FPE, FPUI). The actual
//  rclone calls only run inside the main app where the RC server lives.
//

import Foundation
import os.log

private let mirrorLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "GitMirror")

// MARK: - Model

public struct GitMirror: Identifiable, Codable, Hashable {

    public enum Direction: String, Codable, CaseIterable {
        /// Pull-only. User edits locally but no automatic push back; `pushUp`
        /// is still callable on demand.
        case remoteToLocal
        /// One-way local → remote (`rclone sync`). Destructive at remote —
        /// extra files at remote get removed. Use with auto-sync only when
        /// nobody else edits the remote.
        case localToRemote
        /// Two-way `rclone bisync`. Safe both ways but requires `--resync`
        /// for the first run and after errors.
        case bisync

        public var displayName: String {
            switch self {
            case .remoteToLocal: return "Pull only"
            case .localToRemote: return "Sync up after edits"
            case .bisync:        return "Two-way (BiSync)"
            }
        }
    }

    public var id: UUID
    public var remoteName: String
    /// Folder relative to the remote root. Empty string means the remote's root.
    public var remoteFolder: String
    public var localFolderURL: URL
    public var direction: Direction
    public var autoSyncOnSave: Bool
    public var lastSyncDate: Date?
    public var lastSyncStatus: String?
    /// Whether `bisync --resync` has been run successfully at least once.
    /// Only meaningful for `direction == .bisync`.
    public var bisyncInitialized: Bool

    public init(
        id: UUID = UUID(),
        remoteName: String,
        remoteFolder: String,
        localFolderURL: URL,
        direction: Direction = .remoteToLocal,
        autoSyncOnSave: Bool = false,
        lastSyncDate: Date? = nil,
        lastSyncStatus: String? = nil,
        bisyncInitialized: Bool = false
    ) {
        self.id = id
        self.remoteName = remoteName
        self.remoteFolder = remoteFolder
        self.localFolderURL = localFolderURL
        self.direction = direction
        self.autoSyncOnSave = autoSyncOnSave
        self.lastSyncDate = lastSyncDate
        self.lastSyncStatus = lastSyncStatus
        self.bisyncInitialized = bisyncInitialized
    }

    /// Normalised remote folder string with no leading/trailing slash, used for
    /// matching/lookup so "/foo/bar" and "foo/bar/" hash the same.
    public var normalisedRemoteFolder: String {
        var s = remoteFolder
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// rclone-style remote spec: "remote:folder/path".
    public var remoteFs: String {
        let folder = normalisedRemoteFolder
        return folder.isEmpty ? "\(remoteName):" : "\(remoteName):\(folder)"
    }
}

// MARK: - Manager

#if !FILE_PROVIDER_EXTENSION
@MainActor
public final class GitMirrorManager: ObservableObject {

    public static let shared = GitMirrorManager()

    @Published public private(set) var mirrors: [GitMirror] = []

    private let storageKey = "gitMirrors.v1"
    private let defaults = UserDefaults(suiteName: ESAppGroup.id) ?? .standard

    private init() {
        load()
    }

    // MARK: Persistence

    private func load() {
        guard let data = defaults.data(forKey: storageKey) else { return }
        do {
            mirrors = try JSONDecoder().decode([GitMirror].self, from: data)
        } catch {
            mirrorLogger.error("failed to decode mirror list: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            mirrors = []
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(mirrors)
            defaults.set(data, forKey: storageKey)
            defaults.synchronize()
        } catch {
            mirrorLogger.error("failed to encode mirror list: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    // MARK: Lookup

    /// Find a mirror whose `localFolderURL` is an ancestor of (or equal to) the
    /// given file URL. Resolves symlinks on both sides because macOS hands back
    /// `/private/var/...` paths interchangeably with `/var/...`.
    public func mirror(for fileURL: URL) -> GitMirror? {
        let target = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        for m in mirrors {
            let root = m.localFolderURL.resolvingSymlinksInPath().standardizedFileURL.path
            if target == root { return m }
            if target.hasPrefix(root.hasSuffix("/") ? root : root + "/") { return m }
        }
        return nil
    }

    public func mirror(forRemote remoteName: String, remoteFolder: String) -> GitMirror? {
        let needle = normalise(remoteFolder)
        return mirrors.first {
            $0.remoteName == remoteName && $0.normalisedRemoteFolder == needle
        }
    }

    private func normalise(_ folder: String) -> String {
        var s = folder
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: Mutation

    public func register(_ mirror: GitMirror) {
        if let idx = mirrors.firstIndex(where: { $0.id == mirror.id }) {
            mirrors[idx] = mirror
        } else {
            mirrors.append(mirror)
        }
        save()
    }

    public func remove(_ mirror: GitMirror) {
        mirrors.removeAll { $0.id == mirror.id }
        save()
    }

    public func update(_ mirror: GitMirror, transform: (inout GitMirror) -> Void) {
        guard let idx = mirrors.firstIndex(where: { $0.id == mirror.id }) else { return }
        transform(&mirrors[idx])
        save()
    }

    // MARK: Default local destination

    /// `~/Documents/Enter Space Mirrors/<remote>/<sanitized-folder-path>/`.
    /// On iOS this is the sandboxed Documents directory; on macOS it's the
    /// user's real ~/Documents. Either way the folder is created on demand.
    public static func defaultLocalDestination(remoteName: String, remoteFolder: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let base = docs.appendingPathComponent("Enter Space Mirrors", isDirectory: true)
        let safeRemote = sanitiseComponent(remoteName)
        let folderTrim: String = {
            var s = remoteFolder
            while s.hasPrefix("/") { s.removeFirst() }
            while s.hasSuffix("/") { s.removeLast() }
            return s
        }()
        let safeFolder = folderTrim.split(separator: "/").map { sanitiseComponent(String($0)) }.joined(separator: "/")
        if safeFolder.isEmpty {
            return base.appendingPathComponent(safeRemote, isDirectory: true)
        }
        return base.appendingPathComponent(safeRemote, isDirectory: true).appendingPathComponent(safeFolder, isDirectory: true)
    }

    private static func sanitiseComponent(_ raw: String) -> String {
        let banned = CharacterSet(charactersIn: "/\\:?*\"<>|")
        return String(raw.unicodeScalars.map { banned.contains($0) ? "_" : Character($0) })
    }

    // MARK: Setup / sync ops

    /// Initial mirror creation: ensure local folder exists, run an rclone copy
    /// down, register the mapping, and return the registered mirror.
    public func setupNew(
        remoteName: String,
        remoteFolder: String,
        localDest: URL,
        direction: GitMirror.Direction = .remoteToLocal,
        autoSyncOnSave: Bool = false
    ) async throws -> GitMirror {
        // Ensure dest exists.
        try FileManager.default.createDirectory(at: localDest, withIntermediateDirectories: true)

        let mirror = GitMirror(
            remoteName: remoteName,
            remoteFolder: remoteFolder,
            localFolderURL: localDest,
            direction: direction,
            autoSyncOnSave: autoSyncOnSave
        )

        // Pull down all content from the remote folder.
        try await runRcloneJob(
            command: "sync/copy",
            srcFs: mirror.remoteFs,
            dstFs: localDest.path,
            extraParams: [:],
            groupName: "git-mirror-setup-\(mirror.id.uuidString)"
        )

        var registered = mirror
        registered.lastSyncDate = Date()
        registered.lastSyncStatus = "Initial copy completed."
        register(registered)
        return registered
    }

    /// `rclone copy remote:folder local` — non-destructive pull.
    public func pullDown(_ mirror: GitMirror) async throws {
        try await runAndRecord(mirror, op: "pull") {
            try await self.runRcloneJob(
                command: "sync/copy",
                srcFs: mirror.remoteFs,
                dstFs: mirror.localFolderURL.path,
                extraParams: [:],
                groupName: "git-mirror-pull-\(mirror.id.uuidString)"
            )
        }
    }

    /// `rclone sync local remote:folder` — destructive at remote.
    public func pushUp(_ mirror: GitMirror) async throws {
        try await runAndRecord(mirror, op: "push") {
            try await self.runRcloneJob(
                command: "sync/sync",
                srcFs: mirror.localFolderURL.path,
                dstFs: mirror.remoteFs,
                extraParams: [:],
                groupName: "git-mirror-push-\(mirror.id.uuidString)"
            )
        }
    }

    /// `rclone bisync local remote:folder`. Pass `resync=true` for first run or
    /// recovery after a hard error.
    public func bisync(_ mirror: GitMirror, resync: Bool) async throws {
        var extra: [String: Any] = [:]
        if resync || !mirror.bisyncInitialized {
            extra["resync"] = true
        }
        try await runAndRecord(mirror, op: resync ? "bisync (resync)" : "bisync") {
            try await self.runRcloneJob(
                command: "sync/bisync",
                srcFs: mirror.localFolderURL.path,   // path1
                dstFs: mirror.remoteFs,              // path2
                extraParams: extra,
                groupName: "git-mirror-bisync-\(mirror.id.uuidString)",
                bisync: true
            )
        }
        // Mark initialized once we successfully complete a bisync.
        update(mirror) { $0.bisyncInitialized = true }
    }

    // MARK: Internals

    private func runAndRecord(
        _ mirror: GitMirror,
        op: String,
        _ block: () async throws -> Void
    ) async throws {
        do {
            try await block()
            update(mirror) {
                $0.lastSyncDate = Date()
                $0.lastSyncStatus = "\(op) completed"
            }
        } catch {
            update(mirror) {
                $0.lastSyncDate = Date()
                $0.lastSyncStatus = "\(op) failed: \(error.localizedDescription)"
            }
            throw error
        }
    }

    /// Build and POST an rclone RC request synchronously (waits for completion
    /// — we don't run `_async` so callers get a real success/failure).
    /// Mirrors the field naming ScheduledSyncManager uses, so behaviour stays
    /// consistent with the existing sync engine.
    private func runRcloneJob(
        command: String,
        srcFs: String,
        dstFs: String,
        extraParams: [String: Any],
        groupName: String,
        bisync: Bool = false
    ) async throws {
        let rc = Rclone.getInstance()
        let url = await rc.getRcUrl().appendingPathComponent(command)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60 * 60 * 4  // mirror copies of large folders may take a while

        let password = rc.sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        var params: [String: Any] = [
            "_group": groupName
        ]
        if bisync {
            params["path1"] = srcFs
            params["path2"] = dstFs
        } else {
            params["srcFs"] = srcFs
            params["dstFs"] = dstFs
        }
        for (k, v) in extraParams { params[k] = v }

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        mirrorLogger.info("mirror op \(LogRedaction.text(command), privacy: .public) src=\(LogRedaction.text(srcFs), privacy: .public) dst=\(LogRedaction.text(dstFs), privacy: .public)")

        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "GitMirror", code: -1, userInfo: [NSLocalizedDescriptionKey: "No HTTP response"])
        }
        if http.statusCode >= 200 && http.statusCode < 300 {
            return
        }
        let body = String(data: data, encoding: .utf8) ?? "(no body)"
        throw NSError(
            domain: "GitMirror",
            code: http.statusCode,
            userInfo: [NSLocalizedDescriptionKey: "rclone \(command) failed (\(http.statusCode)): \(body)"]
        )
    }
}
#endif
