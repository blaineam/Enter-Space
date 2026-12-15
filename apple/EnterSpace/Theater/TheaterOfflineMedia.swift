//
//  TheaterOfflineMedia.swift
//  Enter Space
//
//  Theater glue over the shared offline-downloads core
//  (EnterSpaceShared/OfflineMediaStore.swift + OfflineDownloadManager.swift):
//
//    • `TheaterOfflineMedia` — the app-wide "theater"-namespace store+manager
//      singleton, the `TheaterEntry` / `TheaterEpisodeFile` → download-request
//      mapping, and the download / remove / stored-state entry points every
//      Theater surface routes through (movie files, single episodes, and bulk
//      season / whole-show batches — all behind the shared storage guard).
//    • Reusable UI: the circular progress ring, the per-item download control
//      (download → live ring / cancel → downloaded / remove menu), the bulk
//      season/show download button, and the aggregate-progress pill + refusal
//      alert modifier.
//
//  A member of iOS, macOS AND the EnterSpaceTV target (the tvOS detail view
//  drives the exact same states), so everything here is annotated explicitly
//  for the tvOS default-MainActor isolation.
//

import SwiftUI
import Combine

// MARK: - Shared store + manager (theater namespace)

/// The Theater's offline-media environment. One encrypted store under
/// Application Support/offline-media/theater/, one download manager over it —
/// the Theater sibling of `PhotosOfflineMedia` (photos namespace).
enum TheaterOfflineMedia {

    static let namespace = "theater"

    /// The app-wide manager. Keys resolve lazily via
    /// `MediaIndexStore.offlineMediaKey()` (HKDF over the stable media-index
    /// KEK, info "enter-space-offline-media-v1") — nil while the device is
    /// locked, in which case operations throw and are retried later.
    static let manager = OfflineDownloadManager(
        store: OfflineMediaStore(
            namespace: namespace,
            keyProvider: { await MediaIndexStore.offlineMediaKey() }
        )
    )

    // MARK: - Identity

    /// Store/queue id for one media file — the same
    /// `MediaIndexStore.stableID(remote:path:)` convention the whole offline
    /// core keys on (SHA-256 of "remote|path").
    nonisolated static func downloadID(remote: String, path: String) -> String {
        MediaIndexStore.stableID(remote: remote, path: path)
    }

    nonisolated static func downloadID(for file: TheaterEpisodeFile) -> String {
        downloadID(remote: file.remote, path: file.fullPath)
    }

    nonisolated static func downloadID(for item: TheaterPlayItem) -> String {
        downloadID(remote: item.remote, path: item.fullPath)
    }

    /// The movie file's id, or nil for entries without a concrete file
    /// (shows aggregate per-episode ids instead).
    nonisolated static func movieDownloadID(for entry: TheaterEntry) -> String? {
        guard entry.kind == .movie, let remote = entry.remote, let path = entry.path else {
            return nil
        }
        return downloadID(remote: remote, path: path)
    }

    // MARK: - Request mapping

    /// Download request for a movie entry's file (nil for shows / file-less
    /// entries). `fileSize` comes from the scanner when known; 0 keeps the
    /// item out of the storage-guard sum rather than blocking it.
    nonisolated static func movieRequest(for entry: TheaterEntry) -> OfflineDownloadRequest? {
        guard entry.kind == .movie, let remote = entry.remote, let path = entry.path else {
            return nil
        }
        return OfflineDownloadRequest(
            id: downloadID(remote: remote, path: path),
            remote: remote,
            path: path,
            kind: "movie",
            expectedBytes: max(entry.fileSize ?? 0, 0)
        )
    }

    nonisolated static func request(for file: TheaterEpisodeFile) -> OfflineDownloadRequest {
        OfflineDownloadRequest(
            id: downloadID(for: file),
            remote: file.remote,
            path: file.fullPath,
            kind: "episode",
            expectedBytes: max(file.fileSize ?? 0, 0)
        )
    }

    // MARK: - Download entry points (storage-guarded)

    /// Queue requests through the storage guard. On refusal the
    /// human-readable message (needed vs available) lands in
    /// `manager.noticeMessage`, which `theaterOfflineDownloadsStatus()`
    /// surfaces as an alert; it is also returned for callers that present
    /// locally. Already-stored/queued items are skipped by the manager.
    @MainActor @discardableResult
    static func enqueue(_ requests: [OfflineDownloadRequest]) -> String? {
        guard !requests.isEmpty else { return nil }
        do {
            try manager.enqueue(requests)
            return nil
        } catch {
            let message = error.localizedDescription
            manager.noticeMessage = message
            return message
        }
    }

    /// Download everything an entry maps to: the movie file, or ALL of a
    /// show's episode files (bulk whole-series).
    @MainActor @discardableResult
    static func download(entry: TheaterEntry) -> String? {
        switch entry.kind {
        case .movie:
            guard let request = movieRequest(for: entry) else { return nil }
            return enqueue([request])
        case .show:
            return download(episodes: entry.episodeFiles)
        }
    }

    @MainActor @discardableResult
    static func download(episode file: TheaterEpisodeFile) -> String? {
        enqueue([request(for: file)])
    }

    /// Bulk enqueue (a season's files, or a whole show's).
    @MainActor @discardableResult
    static func download(episodes files: [TheaterEpisodeFile]) -> String? {
        enqueue(uniqueFiles(files).map(request(for:)))
    }

    /// One file per stored copy: episodes cut from one disc rip share it.
    nonisolated static func uniqueFiles(_ files: [TheaterEpisodeFile]) -> [TheaterEpisodeFile] {
        var seen: Set<String> = []
        return files.filter { seen.insert(downloadID(for: $0)).inserted }
    }

    // MARK: - Remove stored copies

    @MainActor
    static func removeDownload(entry: TheaterEntry) {
        switch entry.kind {
        case .movie:
            guard let id = movieDownloadID(for: entry) else { return }
            Task { await manager.remove(id: id) }
        case .show:
            removeDownloads(episodes: entry.episodeFiles)
        }
    }

    @MainActor
    static func removeDownload(episode file: TheaterEpisodeFile) {
        let id = downloadID(for: file)
        Task { await manager.remove(id: id) }
    }

    @MainActor
    static func removeDownloads(episodes files: [TheaterEpisodeFile]) {
        let ids = uniqueFiles(files).map(downloadID(for:)).filter { manager.storedIDs.contains($0) }
        guard !ids.isEmpty else { return }
        Task {
            for id in ids { await manager.remove(id: id) }
        }
    }

    // MARK: - Stored state (synchronous UI mirrors)

    @MainActor
    static func isStored(episode file: TheaterEpisodeFile) -> Bool {
        manager.storedIDs.contains(downloadID(for: file))
    }

    /// Every download id an entry maps to — one for a movie, all of a show's
    /// episode files.
    @MainActor
    static func downloadIDs(for entry: TheaterEntry) -> [String] {
        switch entry.kind {
        case .movie:
            return movieDownloadID(for: entry).map { [$0] } ?? []
        case .show:
            return uniqueFiles(entry.episodeFiles).map(downloadID(for:))
        }
    }

    /// Whether an entry has ANY offline media: the movie file stored, or at
    /// least one of a show's episodes stored.
    @MainActor
    static func hasStoredMedia(_ entry: TheaterEntry) -> Bool {
        switch entry.kind {
        case .movie:
            guard let id = movieDownloadID(for: entry) else { return false }
            return manager.storedIDs.contains(id)
        case .show:
            return entry.episodeFiles.contains {
                manager.storedIDs.contains(downloadID(for: $0))
            }
        }
    }

    /// Whether an entry has an unfinished download attached — queued,
    /// running, stopped or failed. This is what puts a title in the Downloads
    /// section the moment the user taps Download, before a single byte has
    /// landed, and what keeps it there after it is stopped.
    @MainActor
    static func hasPendingMedia(_ entry: TheaterEntry) -> Bool {
        downloadIDs(for: entry).contains { manager.pendingIDs.contains($0) }
    }

    /// The pending statuses belonging to one entry, in queue order.
    @MainActor
    static func pendingStatuses(for entry: TheaterEntry) -> [OfflineDownloadStatus] {
        downloadIDs(for: entry)
            .compactMap { manager.status($0) }
            .sorted { $0.sequence < $1.sequence }
    }

    /// One entry's place in the Downloads list, aggregated across however
    /// many files it owns (a whole season downloads as many rows of one card).
    @MainActor
    static func summary(for entry: TheaterEntry) -> OfflineDownloadSummary {
        let ids = downloadIDs(for: entry)
        return OfflineDownloadSummary(
            statuses: ids.compactMap { manager.status($0) }.sorted { $0.sequence < $1.sequence },
            storedCount: ids.reduce(0) { $0 + (manager.storedIDs.contains($1) ? 1 : 0) },
            fileCount: ids.count)
    }

    // MARK: - Queue control (per entry)

    @MainActor
    static func pause(entry: TheaterEntry) {
        for status in pendingStatuses(for: entry)
        where status.phase == .queued || status.phase == .downloading {
            manager.pause(id: status.id)
        }
    }

    @MainActor
    static func resume(entry: TheaterEntry) {
        for status in pendingStatuses(for: entry)
        where status.phase == .paused || status.phase == .failed {
            manager.resume(id: status.id)
        }
    }

    @MainActor
    static func cancel(entry: TheaterEntry) {
        for status in pendingStatuses(for: entry) { manager.cancel(id: status.id) }
    }

    // MARK: - Offline playback

    /// Decrypted plain-file URL when (and only when) this exact file is stored
    /// offline — the no-network source the players prefer over the RC stream.
    /// Checked PER QUEUE ITEM: an auto-advance can cross from a downloaded
    /// episode to a streamed one and back.
    /// The sealed store + id for this exact file when it is stored offline,
    /// for callers that serve byte ranges from the encrypted blob without
    /// ever writing a plaintext copy (CarPlay media server).
    @MainActor
    static func storedHandle(remote: String, path: String) async -> (store: OfflineMediaStore, id: String)? {
        let id = downloadID(remote: remote, path: path)
        guard await manager.store.isStored(id) else { return nil }
        return (manager.store, id)
    }

    @MainActor
    static func offlineFileURL(remote: String, path: String) async -> URL? {
        let id = downloadID(remote: remote, path: path)
        guard await manager.store.isStored(id) else { return nil }
        return try? await manager.store.fileURL(for: id)
    }
}

// MARK: - Circular progress ring

/// The small download-progress ring (Apple Photos style): a faint full track
/// with a solid fraction arc. Colors come from the current foreground style.
/// (Theater sibling of the Photos-owned `OfflineProgressRing`.)
struct TheaterOfflineProgressRing: View {
    let fraction: Double
    var size: CGFloat = 15
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle()
                .stroke(.primary.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(CGFloat(fraction), 0.02))
                .stroke(.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .animation(.linear(duration: 0.25), value: fraction)
        .accessibilityLabel("Downloading, \(Int(fraction * 100)) percent")
    }
}

// MARK: - Per-item download control

/// One file's download control. Tapping is always the NON-destructive move —
/// start, pause/stop, or resume/retry — and the long-press (right-click on
/// macOS, press-and-hold on the Siri Remote) opens the full menu, which is
/// the only place cancel and remove live.
struct TheaterOfflineItemButton: View {
    @ObservedObject var manager: OfflineDownloadManager
    let id: String
    var ringSize: CGFloat = 17
    var onDownload: () -> Void
    var onRemove: () -> Void

    private var status: OfflineDownloadStatus? { manager.status(id) }

    var body: some View {
        content
            .contextMenu {
                OfflineDownloadMenuItems(
                    manager: manager, ids: [id],
                    isStored: manager.storedIDs.contains(id),
                    onDownload: onDownload, onRemove: onRemove)
            }
    }

    @ViewBuilder
    private var content: some View {
        if let status {
            switch status.phase {
            case .queued, .downloading:
                Button {
                    manager.pause(id: id)
                } label: {
                    TheaterOfflineProgressRing(fraction: status.fraction ?? 0,
                                               size: ringSize, lineWidth: 2)
                }
                .accessibilityLabel(status.resumable
                                    ? Text("Pause download") : Text("Stop download"))
                #if !os(tvOS)
                .help(status.resumable
                      ? Text("Downloading… Tap to pause.") : Text("Downloading… Tap to stop."))
                #endif
            case .paused:
                Button { manager.resume(id: id) } label: {
                    Image(systemName: "pause.circle")
                }
                .accessibilityLabel(status.resumable ? Text("Resume download") : Text("Restart download"))
                #if !os(tvOS)
                .help(OfflineDownloadCopy.pausedHelp(status))
                #endif
            case .failed:
                Button { manager.resume(id: id) } label: {
                    Image(systemName: "exclamationmark.arrow.circlepath")
                }
                .accessibilityLabel(Text("Retry download"))
                #if !os(tvOS)
                .help(Text(status.failureReason ?? String(localized: "Download failed. Tap to retry.")))
                #endif
            }
        } else if manager.storedIDs.contains(id) {
            Button(action: onRemove) {
                Image(systemName: "arrow.down.circle.fill")
            }
            .accessibilityLabel(Text("Downloaded — remove"))
            #if !os(tvOS)
            .help(Text("Downloaded for offline playback"))
            #endif
        } else {
            Button(action: onDownload) {
                Image(systemName: "arrow.down.circle")
            }
            .accessibilityLabel(Text("Download"))
            #if !os(tvOS)
            .help(Text("Keep an encrypted offline copy on this device"))
            #endif
        }
    }
}

// MARK: - Bulk (season / whole-show) download button

/// Bulk download control over a group of episode files ("Download Season 2",
/// "Download All Episodes"). States:
///   * some files downloading → aggregate ring + count (tap = cancel the
///     group's pending items),
///   * everything stored      → checkmark label whose menu removes the
///     group's downloads,
///   * otherwise              → the download action (enqueues only what's
///     missing — the manager skips stored/queued items).
struct TheaterOfflineGroupButton: View {
    @ObservedObject var manager: OfflineDownloadManager
    let files: [TheaterEpisodeFile]
    /// e.g. "Download Season 2" / "Download All Episodes"
    let downloadTitle: String
    /// e.g. "Remove Season 2 Downloads" / "Remove All Downloads"
    let removeTitle: String
    /// Icon-only compact rendering for tight rows (season headers).
    var compact = false

    private var ids: [String] { files.map(TheaterOfflineMedia.downloadID(for:)) }

    private var storedCount: Int {
        ids.reduce(0) { $0 + (manager.storedIDs.contains($1) ? 1 : 0) }
    }

    private var activeIDs: [String] {
        ids.filter { manager.pendingIDs.contains($0) }
    }

    /// Stored files count as 1.0; in-flight/queued use their live fraction.
    private var aggregateFraction: Double {
        guard !ids.isEmpty else { return 0 }
        var done = 0.0
        for id in ids {
            if manager.storedIDs.contains(id) {
                done += 1
            } else if let fraction = manager.status(id)?.fraction {
                done += fraction
            }
        }
        return min(max(done / Double(ids.count), 0), 1)
    }

    var body: some View {
        if files.isEmpty {
            EmptyView()
        } else if !activeIDs.isEmpty {
            Button {
                for id in activeIDs { manager.pause(id: id) }
            } label: {
                HStack(spacing: 6) {
                    TheaterOfflineProgressRing(fraction: aggregateFraction, size: 15, lineWidth: 2)
                    if !compact {
                        Text("\(storedCount) of \(ids.count)")
                            .monospacedDigit()
                    }
                }
            }
            .accessibilityLabel(Text("Downloading \(ids.count) episodes — pause"))
            #if !os(tvOS)
            .help(Text("Downloading… Tap to pause these items."))
            #endif
        } else if storedCount == ids.count {
            Menu {
                Button(role: .destructive) {
                    TheaterOfflineMedia.removeDownloads(episodes: files)
                } label: {
                    Label(removeTitle, systemImage: "trash")
                }
            } label: {
                if compact {
                    Image(systemName: "arrow.down.circle.fill")
                } else {
                    Label("Downloaded", systemImage: "arrow.down.circle.fill")
                }
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("Downloaded — open for options")
            #if !os(tvOS)
            .help("All episodes downloaded — open for options")
            #endif
        } else {
            Button {
                TheaterOfflineMedia.download(episodes: files)
            } label: {
                if compact {
                    Image(systemName: "arrow.down.circle")
                } else {
                    Label(downloadTitle, systemImage: "arrow.down.circle")
                }
            }
            .accessibilityLabel(downloadTitle)
            #if !os(tvOS)
            .help("Download these episodes for offline playback")
            #endif
        }
    }
}

// MARK: - Aggregate pill + refusal alert

/// Attaches (1) the unobtrusive aggregate progress pill — ring + "n of m" +
/// cancel — shown bottom-trailing while the Theater queue is active, and
/// (2) the alert that surfaces storage-guard refusals and mid-queue halts.
struct TheaterOfflineStatusModifier: ViewModifier {
    @ObservedObject var manager: OfflineDownloadManager
    var bottomPadding: CGFloat = 24

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) { pill }
            .alert(
                "Offline Downloads",
                isPresented: Binding(
                    get: { manager.noticeMessage != nil },
                    set: { if !$0 { manager.noticeMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { manager.noticeMessage = nil }
            } message: {
                Text(manager.noticeMessage ?? "")
            }
            .task { await manager.ensureLoaded() }
    }

    @ViewBuilder
    private var pill: some View {
        if manager.isActive {
            HStack(spacing: 8) {
                TheaterOfflineProgressRing(fraction: manager.overallFraction, size: 16, lineWidth: 2.5)
                Text("\(manager.batchCompleted) of \(manager.batchTotal)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Button {
                    manager.cancelAll()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                #if !os(tvOS)
                .help("Cancel all downloads")
                #endif
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .padding(.trailing, 14)
            .padding(.bottom, bottomPadding)
            .transition(.move(edge: .trailing).combined(with: .opacity))
            .animation(.spring(duration: 0.3), value: manager.isActive)
        }
    }
}

extension View {
    /// Theater-surface hook for the offline-downloads pill + refusal alert.
    func theaterOfflineDownloadsStatus(bottomPadding: CGFloat = 24) -> some View {
        modifier(TheaterOfflineStatusModifier(
            manager: TheaterOfflineMedia.manager,
            bottomPadding: bottomPadding
        ))
    }
}
