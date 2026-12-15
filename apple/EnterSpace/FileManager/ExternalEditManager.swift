//
//  ExternalEditManager.swift
//  EnterSpace
//
//  Drives "Open In…" for remote files: stat + download to a per-open working
//  copy, hand it to the chosen app, and keep an ExternalEditSession watching
//  it so every save is uploaded back to the remote.
//

import Foundation
import SwiftUI
import os.log
#if canImport(UIKit)
import UIKit
#endif

private let managerLog = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ExternalEdit")

@MainActor
final class ExternalEditManager: ObservableObject {
    static let shared = ExternalEditManager()

    @Published private(set) var sessions: [ExternalEditSession] = []
    /// Name + progress of an in-flight download, for the status strip.
    @Published private(set) var preparingName: String?
    @Published private(set) var preparingProgress: Double = 0
    @Published var errorMessage: String?

    private let backend: ExternalEditBackend
    private let rootDirectory: URL
    #if canImport(UIKit)
    private var backgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    #endif

    init(backend: ExternalEditBackend = RcloneExternalEditBackend(),
         rootDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("ExternalEdit", isDirectory: true)) {
        self.backend = backend
        self.rootDirectory = rootDirectory
        sweepStaleWorkingCopies()
    }

    func sessions(forRemote remote: String) -> [ExternalEditSession] {
        sessions.filter { $0.remote == remote }
    }

    /// Downloads `file` (unless it is already open) and calls `handOff` with the
    /// working copy once it is ready. The session keeps watching after `handOff`.
    func open(remote: String, file: RemoteFile, handOff: (URL) -> Void) async {
        if let existing = sessions.first(where: { $0.remote == remote && $0.remotePath == file.path }) {
            handOff(existing.workingURL)
            return
        }
        guard preparingName == nil else { return }

        let dir = rootDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let working = dir.appendingPathComponent(file.name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            errorMessage = String(localized: "Could not create a working copy: \(error.localizedDescription)")
            return
        }

        preparingName = file.name
        preparingProgress = 0
        // Baseline for conflict detection: the remote state we are about to download.
        let baseline = (try? await backend.stat(remote: remote, path: file.path))?.modTime
        let downloadError = await download(remote: remote, file: file, to: working)
        preparingName = nil
        if let downloadError {
            try? FileManager.default.removeItem(at: dir)
            errorMessage = String(localized: "Could not download \(file.name): \(downloadError.localizedDescription)")
            return
        }

        let session = ExternalEditSession(remote: remote, remotePath: file.path, workingURL: working,
                                          workingDirectory: dir, baselineModTime: baseline, backend: backend)
        session.onBusyChange = { [weak self, weak session] busy in
            guard let self, let session else { return }
            Task { @MainActor in self.setBusy(busy, for: session.id) }
        }
        session.start()
        sessions.append(session)
        managerLog.notice("opened \(LogRedaction.name(file.path), privacy: .public) externally")
        handOff(working)
    }

    func stop(_ session: ExternalEditSession) async {
        await session.stop()
        sessions.removeAll { $0.id == session.id }
    }

    func stopAll() async {
        for session in sessions { await stop(session) }
    }

    /// Working copies of sessions that never got stopped (crash, kill) are
    /// removed at launch once they are a day old.
    func sweepStaleWorkingCopies(olderThan age: TimeInterval = 24 * 3600, now: Date = Date()) {
        let active = Set(sessions.map { $0.workingDirectory.standardizedFileURL.path })
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries where !active.contains(entry.standardizedFileURL.path) {
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(modified) > age {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    // MARK: - Download

    private func download(remote: String, file: RemoteFile, to destination: URL) async -> Error? {
        let progress = Progress(totalUnitCount: 100)
        let observation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] _, change in
            guard let fraction = change.newValue else { return }
            Task { @MainActor in self?.preparingProgress = fraction }
        }
        defer { observation.invalidate() }

        let encoded = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
        guard let pathURL = URL(string: encoded) else {
            return NSError(domain: "ExternalEdit", code: -1,
                           userInfo: [NSLocalizedDescriptionKey: "Invalid file path"])
        }
        return await withCheckedContinuation { continuation in
            RemoteFiles.download(remote: remote, path: pathURL, destination: destination, progress: progress) { error in
                continuation.resume(returning: error)
            }
        }
    }

    // MARK: - Background time (iOS)

    private func setBusy(_ busy: Bool, for id: UUID) {
        #if canImport(UIKit)
        if busy, backgroundTasks[id] == nil {
            backgroundTasks[id] = UIApplication.shared.beginBackgroundTask(withName: "ExternalEditUpload") { [weak self] in
                guard let self, let task = self.backgroundTasks.removeValue(forKey: id) else { return }
                UIApplication.shared.endBackgroundTask(task)
            }
        } else if !busy, let task = backgroundTasks.removeValue(forKey: id) {
            UIApplication.shared.endBackgroundTask(task)
        }
        #endif
    }
}

// MARK: - Status strip

/// Shows the in-flight download and each open external edit with its sync state.
struct ExternalEditStatusView: View {
    let remote: String
    @ObservedObject private var manager = ExternalEditManager.shared

    var body: some View {
        let mine = manager.sessions(forRemote: remote)
        if manager.preparingName != nil || !mine.isEmpty {
            VStack(spacing: 0) {
                if let name = manager.preparingName {
                    HStack(spacing: 8) {
                        ProgressView(value: manager.preparingProgress).frame(width: 60)
                        Text("Preparing \(name)…").font(.caption).lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal).padding(.vertical, 6)
                }
                ForEach(mine) { session in
                    ExternalEditRow(session: session)
                }
            }
            .background(.bar)
        }
    }
}

private struct ExternalEditRow: View {
    @ObservedObject var session: ExternalEditSession

    var body: some View {
        HStack(spacing: 8) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(session.displayName).font(.caption.weight(.semibold)).lineLimit(1)
                Text(statusText).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            actions
        }
        .padding(.horizontal).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var icon: some View {
        switch session.state {
        case .uploading: ProgressView().controlSize(.small)
        case .synced: Image(systemName: "checkmark.icloud").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.icloud").foregroundStyle(.red)
        case .conflict, .remoteDeleted: Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        case .watching: Image(systemName: "arrow.up.forward.app").foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch session.state {
        case .watching: return String(localized: "Open in another app — saves sync automatically")
        case .uploading: return String(localized: "Uploading changes…")
        case .synced(let date): return String(localized: "Synced \(date.formatted(date: .omitted, time: .shortened))")
        case .failed(let message): return String(localized: "Upload failed: \(message)")
        case .conflict: return String(localized: "The remote file changed since you opened it")
        case .remoteDeleted: return String(localized: "The remote file was deleted since you opened it")
        }
    }

    @ViewBuilder private var actions: some View {
        switch session.state {
        case .failed:
            Button("Retry") { Task { await session.retry() } }.buttonStyle(.borderless)
        case .conflict, .remoteDeleted:
            Menu("Resolve") {
                Button("Overwrite Remote") { Task { await session.resolveConflict(.overwrite) } }
                Button("Save as Conflict Copy") { Task { await session.resolveConflict(.saveAsCopy) } }
                Button("Keep Local Only") { Task { await session.resolveConflict(.keepLocalOnly) } }
            }
            .menuStyle(.borderlessButton).fixedSize()
        default:
            EmptyView()
        }
        Button("Done") { Task { await ExternalEditManager.shared.stop(session) } }
            .buttonStyle(.borderless)
    }
}
