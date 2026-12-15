//
//  PhotosDownloadsView.swift
//  Enter Space
//
//  The sidebar's "Downloaded" section: everything the user has asked to keep
//  on this device — the queue first (queued / downloading / stopped / failed,
//  each with a progress bar and a long-press menu), then the grid of finished
//  copies. An item joins the list on the tap that queues it and only leaves
//  when it is cancelled or removed, so a stopped download never has to be
//  hunted for in the library again. Header carries the total on-device size
//  and the bulk queue controls; per-item Remove Download rides the shared
//  cell context menu, and Remove All is in the toolbar. The
//  whole pane works FULLY OFFLINE — thumbnails decode from the encrypted
//  local originals (PhotosOfflineImageLoader inside PhotosThumbImage) and
//  the viewer/players serve bytes from OfflineMediaStore first.
//
//  iOS/macOS only — excluded from EnterSpaceTV (new PhotosLibrary files are
//  not in the tvOS membership list; the guard follows folder convention).
//

#if !os(tvOS)

import SwiftUI

struct PhotosDownloadsView: View {
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore

    @ObservedObject private var manager: OfflineDownloadManager = PhotosOfflineMedia.manager
    @Environment(\.photosViewerCoordinator) private var viewerCoordinator
    @State private var items: [MediaIndexItem] = []
    @State private var loaded = false
    @State private var confirmingRemoveAll = false
    /// Standalone/preview fallback viewer when no root coordinator exists.
    @State private var localViewerContext: PhotosViewerContext?

    private var gridColumns: [GridItem] {
        #if os(macOS)
        [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 2)]
        #else
        [GridItem(.adaptive(minimum: 100, maximum: 160), spacing: 2)]
        #endif
    }

    var body: some View {
        Group {
            if items.isEmpty && loaded && !manager.hasPendingWork {
                ContentUnavailableView(
                    "No Downloads",
                    systemImage: "arrow.down.circle",
                    description: Text("Use the Download action on any photo, album, or your favorites to keep an encrypted offline copy on this device.")
                )
            } else {
                grid
            }
        }
        .toolbar {
            // A DIRECT button, deliberately not an "…" menu — the host window
            // already contributes the single Library Options ellipsis, and two
            // ellipsis menus side by side was explicit user feedback. The
            // destructive action still confirms via the dialog below.
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    confirmingRemoveAll = true
                } label: {
                    Label("Remove All Downloads", systemImage: "trash")
                }
                .disabled(items.isEmpty)
                .help("Delete every offline copy from this device")
            }
        }
        .confirmationDialog(
            "Remove all downloads?",
            isPresented: $confirmingRemoveAll,
            titleVisibility: .visible
        ) {
            Button("Remove All", role: .destructive) {
                Task { await manager.removeAll() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes every offline copy from this device. The originals stay on your remotes.")
        }
        // storedIDs is the manager's synchronous mirror of the store — any
        // download/removal retriggers the reload so the grid stays live.
        .task(id: manager.storedIDs) {
            await manager.ensureLoaded()
            await reload()
        }
        .modifier(DownloadsLocalViewerHost(
            enabled: viewerCoordinator == nil,
            context: $localViewerContext,
            library: library,
            userState: userState
        ))
    }

    // MARK: - Grid

    private var grid: some View {
        ScrollView {
            header
            pendingQueue
            LazyVGrid(columns: gridColumns, spacing: 2) {
                ForEach(items) { item in
                    PhotosThumbCell(
                        item: userState.resolve(item),
                        library: library,
                        userState: userState,
                        // Drag-out: downloaded items export their decrypted
                        // local bytes (offline-first in PhotosDragExport).
                        dragItems: { [item] }
                    ) {
                        open(item)
                    }
                }
            }
            .padding(2)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.tint)
            Text("\(items.count) item\(items.count == 1 ? "" : "s")")
                .font(.headline)
            Text(ByteCountFormatter.string(fromByteCount: manager.storedTotalBytes, countStyle: .file))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text("on this device")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            // Pause/resume the whole queue right here, with no long press —
            // the same control Theater puts on its Downloaded shelf.
            OfflineDownloadsBulkControls(manager: manager)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    /// Unfinished downloads, above the finished grid, in the order they were
    /// asked for — so nothing reshuffles as neighbours complete.
    @ViewBuilder
    private var pendingQueue: some View {
        if manager.hasPendingWork {
            VStack(spacing: 0) {
                ForEach(manager.pendingStatuses) { status in
                    PhotosDownloadQueueRow(manager: manager, status: status)
                    Divider().padding(.leading, 14)
                }
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: - Data / open

    private func reload() async {
        let stored = await manager.store.storedItems()
        items = stored
            .map { entry in
                MediaIndexItem(
                    id: entry.id,
                    remote: entry.remote,
                    path: entry.path,
                    kind: MediaIndexItem.Kind(rawValue: entry.kind) ?? .photo,
                    size: entry.size,
                    captureDate: entry.captureTS.map(Date.init(timeIntervalSince1970:)),
                    duration: entry.duration
                )
            }
            .sorted { lhs, rhs in
                switch (lhs.captureDate, rhs.captureDate) {
                case let (l?, r?): return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return lhs.id < rhs.id
                }
            }
        loaded = true
    }

    /// Open by ITEM, resolving the index by id at present time — `items` can
    /// be reloaded (storedIDs changes) between the cell's render and the tap,
    /// so a numeric index captured at render time may point at the wrong
    /// photo. The viewer must always open on the tapped item.
    private func open(_ item: MediaIndexItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            // Removed from the store since render: show the tapped item alone.
            if let viewerCoordinator {
                viewerCoordinator.present(items: [item], index: 0)
            } else {
                localViewerContext = PhotosViewerContext(items: [item], index: 0)
            }
            return
        }
        if let viewerCoordinator {
            viewerCoordinator.present(items: items, index: index)
        } else {
            localViewerContext = PhotosViewerContext(items: items, index: index)
        }
    }
}

// MARK: - One queued row

/// A single unfinished download: name, progress bar, state line, and the
/// same menu every other surface uses. Tapping the trailing button is the
/// non-destructive action; cancel lives behind the long press.
private struct PhotosDownloadQueueRow: View {
    @ObservedObject var manager: OfflineDownloadManager
    let status: OfflineDownloadStatus

    private var summary: OfflineDownloadSummary {
        OfflineDownloadSummary(status: status, isStored: false)
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(status.request.name)
                    .font(.subheadline)
                    .lineLimit(1)
                OfflineDownloadProgress(summary: summary)
            }
            Spacer(minLength: 0)
            trailingButton
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu {
            OfflineDownloadMenuItems(manager: manager, ids: [status.id])
        }
    }

    @ViewBuilder
    private var trailingButton: some View {
        switch status.phase {
        case .queued, .downloading:
            Button {
                manager.pause(id: status.id)
            } label: {
                Image(systemName: status.resumable ? "pause.circle" : "stop.circle")
            }
            .buttonStyle(.borderless)
            .help(status.resumable ? Text("Pause") : Text("Stop"))
        case .paused, .failed:
            Button {
                manager.resume(id: status.id)
            } label: {
                Image(systemName: status.phase == .failed ? "arrow.clockwise" : "play.circle")
            }
            .buttonStyle(.borderless)
            .help(OfflineDownloadCopy.pausedHelp(status))
        }
    }
}

/// Local fallback viewer host (standalone/preview) — the root coordinator
/// presents in the shipping app, so this stays disabled there.
private struct DownloadsLocalViewerHost: ViewModifier {
    let enabled: Bool
    @Binding var context: PhotosViewerContext?
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore

    func body(content: Content) -> some View {
        if enabled {
            content.photosItemViewer(
                context: $context,
                library: library,
                userState: userState
            )
        } else {
            content
        }
    }
}

#endif
