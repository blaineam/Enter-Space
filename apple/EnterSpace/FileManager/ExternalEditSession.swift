//
//  ExternalEditSession.swift
//  EnterSpace
//
//  "Open In…" for remote files: the remote file is downloaded to a per-open
//  working copy, handed to another app, and every save the other app makes to
//  that working copy is uploaded back to the remote.
//
//  This file holds the platform-neutral pieces (so they are unit-testable):
//    - ExternalEditBackend    remote stat/upload seam (rclone in production)
//    - ExternalEditFileWatcher change detection for the working copy
//    - ExternalEditSession    one watched working copy + upload/conflict state
//
//  The download, app hand-off and UI live in ExternalEditManager.swift and
//  ExternalAppOpener.swift.
//

import Foundation
import os.log

private let externalEditLog = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ExternalEdit")

// MARK: - Backend seam

struct ExternalEditRemoteInfo: Equatable {
    let modTime: String
    let size: Int64
}

protocol ExternalEditBackend: Sendable {
    /// Current remote state, or nil if the file does not exist (deleted remotely).
    func stat(remote: String, path: String) async throws -> ExternalEditRemoteInfo?
    func upload(localURL: URL, remote: String, path: String) async throws
}

/// Production backend: rclone `operations/stat` and the native streaming
/// upload, with the same versioning backup the in-app editor does.
struct RcloneExternalEditBackend: ExternalEditBackend {
    private struct StatResponse: Decodable {
        struct Item: Decodable {
            let modTime: String
            let size: Int64
            enum CodingKeys: String, CodingKey { case modTime = "ModTime", size = "Size" }
        }
        let item: Item
    }

    func stat(remote: String, path: String) async throws -> ExternalEditRemoteInfo? {
        let json: [String: Any] = [
            "fs": remote.hasSuffix(":") ? remote : "\(remote):",
            "remote": path
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "operations/stat", jsonData: data, timeout: 30, decodeAs: StatResponse.self) { response, error in
                if let response {
                    continuation.resume(returning: ExternalEditRemoteInfo(modTime: response.item.modTime, size: response.item.size))
                } else if let error, Self.isNotFound(error) {
                    continuation.resume(returning: nil)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    // rclone answers `item: null` for a missing file.
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func isNotFound(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("not found") || text.contains("doesn't exist") || text.contains("does not exist")
    }

    func upload(localURL: URL, remote: String, path: String) async throws {
        if SharedData.isVersioningEnabled(for: remote) {
            // Best effort, matching CodeEditorView.performRemoteSave.
            _ = try? await DirectRcloneInterface.shared.backupBeforeModify(remote: remote, path: path)
        }
        let progressPath = FileManager.default.temporaryDirectory
            .appendingPathComponent(".upload_progress_\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: progressPath) }
        let source = localURL.path
        let dest = "\(remote):\(path)"
        let error: Error? = await Task.detached {
            Rclone.getInstance().writeFileNative(sourcePath: source, remotePath: dest, progressPath: progressPath)
        }.value
        if let error { throw error }
    }
}

// MARK: - Fingerprint

/// Cheap identity of the working copy's bytes. Two saves with the same mtime
/// and size are treated as the same save.
struct ExternalEditFingerprint: Equatable {
    let modified: Date
    let size: Int64

    static func of(_ url: URL) -> ExternalEditFingerprint? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date,
              let size = (attrs[.size] as? NSNumber)?.int64Value
        else { return nil }
        return ExternalEditFingerprint(modified: modified, size: size)
    }
}

// MARK: - File watcher

/// Notifies when the working copy (or its folder) changes. Uses vnode sources
/// on the file and its directory — editors that save by atomic rename swap the
/// inode, which only the directory source sees — plus a slow poll as a safety
/// net for writers that bypass vnode events.
final class ExternalEditFileWatcher {
    private let fileURL: URL
    private let queue = DispatchQueue(label: "ExternalEditFileWatcher")
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private let pollInterval: TimeInterval
    private let onEvent: @Sendable () -> Void

    init(fileURL: URL, pollInterval: TimeInterval = 2, onEvent: @escaping @Sendable () -> Void) {
        self.fileURL = fileURL
        self.pollInterval = pollInterval
        self.onEvent = onEvent
    }

    func start() {
        queue.async { [self] in
            guard dirSource == nil else { return }
            dirSource = makeSource(path: fileURL.deletingLastPathComponent().path,
                                   mask: [.write, .rename, .delete, .link, .extend])
            attachFileSource()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
            timer.setEventHandler { [weak self] in self?.onEvent() }
            timer.resume()
            pollTimer = timer
        }
    }

    func stop() {
        queue.sync {
            dirSource?.cancel(); dirSource = nil
            fileSource?.cancel(); fileSource = nil
            pollTimer?.cancel(); pollTimer = nil
        }
    }

    deinit { stop() }

    private func attachFileSource() {
        fileSource?.cancel()
        fileSource = makeSource(path: fileURL.path, mask: [.write, .extend, .attrib, .rename, .delete])
    }

    private func makeSource(path: String, mask: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // An atomic save replaces the inode; re-arm on the new file.
            if self.fileSource === source {
                let event = source.data
                if event.contains(.rename) || event.contains(.delete) { self.attachFileSource() }
            } else {
                self.attachFileSource()
            }
            self.onEvent()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }
}

// MARK: - Session

@MainActor
final class ExternalEditSession: ObservableObject, Identifiable {
    enum State: Equatable {
        /// Watching; nothing saved yet.
        case watching
        case uploading
        case synced(Date)
        case failed(String)
        /// The remote changed after the working copy was downloaded.
        case conflict
        case remoteDeleted
    }

    enum ConflictResolution {
        /// Replace the remote file with the working copy.
        case overwrite
        /// Upload to a "(Conflict …)" sibling and leave the remote file alone.
        case saveAsCopy
        /// Take the current working copy as the baseline without uploading.
        case keepLocalOnly
    }

    let id = UUID()
    let remote: String
    let remotePath: String
    let workingURL: URL
    /// The folder owned by this session (deleted on `stop`). May equal
    /// `workingURL.deletingLastPathComponent()`.
    let workingDirectory: URL
    private(set) var uploadCount = 0

    @Published private(set) var state: State = .watching

    var displayName: String { workingURL.lastPathComponent }

    private let backend: ExternalEditBackend
    private let debounce: TimeInterval
    private var watcher: ExternalEditFileWatcher?
    private var baselineModTime: String?
    private var syncedFingerprint: ExternalEditFingerprint?
    private var observedFingerprint: ExternalEditFingerprint?
    private var checkTask: Task<Void, Never>?
    private var isUploading = false
    private var stopped = false
    /// Called whenever an upload starts/ends so the host can hold a background task.
    var onBusyChange: ((Bool) -> Void)?
    /// Name for the conflict copy, injectable for tests.
    var conflictCopyPath: (String) -> String = { FileLockManager.shared.generateConflictFilename(originalPath: $0) }

    init(remote: String,
         remotePath: String,
         workingURL: URL,
         workingDirectory: URL? = nil,
         baselineModTime: String?,
         backend: ExternalEditBackend,
         debounce: TimeInterval = 0.8) {
        self.remote = remote
        self.remotePath = remotePath
        self.workingURL = workingURL
        self.workingDirectory = workingDirectory ?? workingURL.deletingLastPathComponent()
        self.baselineModTime = baselineModTime
        self.backend = backend
        self.debounce = debounce
    }

    /// Begin watching. The current state of the working copy is the baseline:
    /// only saves made after this point are uploaded.
    func start(pollInterval: TimeInterval = 2) {
        syncedFingerprint = ExternalEditFingerprint.of(workingURL)
        observedFingerprint = syncedFingerprint
        let watcher = ExternalEditFileWatcher(fileURL: workingURL, pollInterval: pollInterval) { [weak self] in
            Task { @MainActor [weak self] in self?.fileMayHaveChanged() }
        }
        self.watcher = watcher
        watcher.start()
    }

    /// Stops watching, uploads a last pending save if there is one (unless the
    /// session is in conflict), and removes the working copy.
    func stop(removeWorkingCopy: Bool = true) async {
        guard !stopped else { return }
        watcher?.stop()
        watcher = nil
        checkTask?.cancel()
        checkTask = nil
        if state != .conflict, state != .remoteDeleted,
           let current = ExternalEditFingerprint.of(workingURL), current != syncedFingerprint {
            await performSync(fingerprint: current, force: false)
        }
        stopped = true
        // Keep the working copy when the last edit never reached the remote,
        // so the user does not lose it.
        let unsynced = ExternalEditFingerprint.of(workingURL).map { $0 != syncedFingerprint } ?? false
        if removeWorkingCopy && !unsynced {
            try? FileManager.default.removeItem(at: workingDirectory)
        }
    }

    // MARK: Change handling

    /// Debounced + stability-checked: a change is uploaded only once the
    /// fingerprint has stopped moving for `debounce` seconds, so a writer
    /// that is mid-save is not uploaded half-written.
    func fileMayHaveChanged() {
        guard !stopped, watcher != nil else { return }
        guard let current = ExternalEditFingerprint.of(workingURL) else { return } // mid atomic-replace
        guard current != syncedFingerprint else { observedFingerprint = current; return }
        if current == observedFingerprint, checkTask != nil { return } // already waiting on this one
        observedFingerprint = current
        checkTask?.cancel()
        let delay = debounce
        checkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.settle(expected: current)
        }
    }

    private func settle(expected: ExternalEditFingerprint) async {
        checkTask = nil
        guard !stopped else { return }
        guard let now = ExternalEditFingerprint.of(workingURL) else { return }
        if now != expected { fileMayHaveChanged(); return } // still being written
        guard now != syncedFingerprint else { return }
        await performSync(fingerprint: now, force: false)
    }

    // MARK: Sync

    private func performSync(fingerprint: ExternalEditFingerprint, force: Bool, destinationPath: String? = nil) async {
        if isUploading {
            // A save landed during an upload; run again once it finishes.
            observedFingerprint = nil
            return
        }
        isUploading = true
        onBusyChange?(true)
        defer {
            isUploading = false
            onBusyChange?(false)
        }
        let targetPath = destinationPath ?? remotePath
        state = .uploading
        do {
            if !force, destinationPath == nil, let baselineModTime {
                switch try await backend.stat(remote: remote, path: remotePath) {
                case .none:
                    state = .remoteDeleted
                    externalEditLog.notice("remote deleted since open: \(LogRedaction.name(self.remotePath), privacy: .public)")
                    return
                case .some(let info) where info.modTime != baselineModTime:
                    state = .conflict
                    externalEditLog.notice("conflict: \(LogRedaction.name(self.remotePath), privacy: .public)")
                    return
                default: break
                }
            }
            try await backend.upload(localURL: workingURL, remote: remote, path: targetPath)
            uploadCount += 1
            syncedFingerprint = fingerprint
            observedFingerprint = fingerprint
            if destinationPath == nil {
                // New baseline so our own upload is not mistaken for a foreign change.
                baselineModTime = (try? await backend.stat(remote: remote, path: remotePath))?.modTime ?? baselineModTime
            }
            state = .synced(Date())
            externalEditLog.notice("uploaded \(LogRedaction.name(targetPath), privacy: .public)")
        } catch {
            state = .failed(error.localizedDescription)
            externalEditLog.error("upload failed \(LogRedaction.name(targetPath), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
        // A newer save may have arrived mid-upload.
        if case .synced = state, let latest = ExternalEditFingerprint.of(workingURL), latest != syncedFingerprint {
            fileMayHaveChanged()
        }
    }

    /// Retry after a failure, or push the current working copy right now.
    func retry() async {
        guard let current = ExternalEditFingerprint.of(workingURL) else { return }
        await performSync(fingerprint: current, force: false)
    }

    func resolveConflict(_ resolution: ConflictResolution) async {
        guard state == .conflict || state == .remoteDeleted,
              let current = ExternalEditFingerprint.of(workingURL) else { return }
        switch resolution {
        case .overwrite:
            await performSync(fingerprint: current, force: true)
        case .saveAsCopy:
            await performSync(fingerprint: current, force: true, destinationPath: conflictCopyPath(remotePath))
        case .keepLocalOnly:
            syncedFingerprint = current
            observedFingerprint = current
            // Re-baseline so the next save compares against what is there now.
            if let info = try? await backend.stat(remote: remote, path: remotePath) {
                baselineModTime = info.modTime
            }
            state = .watching
        }
    }
}
