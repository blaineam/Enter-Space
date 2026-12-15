//
//  PhotosAlbumsView.swift
//  Enter Space
//
//  Albums grid + album detail. Detail REUSES the timeline grid — an album
//  is just a `MediaFilter(albumID:)` over the same data source, so paging,
//  zoom, scrubbing and favorite/rating all behave identically inside an
//  album.
//

import SwiftUI
import Combine

// MARK: - Shared albums model

/// The ONE albums list for the whole Photos window: the sidebar's inline
/// album rows AND the full-window albums grid render this same model, so the
/// two can never diverge (previously each ran its own `albums()` task and
/// the grid could sit on a spinner while the sidebar showed albums — the
/// "albums collapsible loads the list but not the albums grid" bug).
///
/// `refresh()` is LEADING-EDGE coalesced, not trailing-debounced. The old
/// 600 ms trailing debounce was cancelled and restarted by every
/// `liveReloadToken` bump — and during a scan the coordinator bumps the
/// token every 500 ms, so the sleep NEVER elapsed and the albums UI never
/// loaded for the entire duration of a scan (the "albums tab doesn't ever
/// load" bug). Now the first call queries immediately, churn coalesces to
/// at most one query per `minGap`, and an in-flight query is never
/// abandoned on cancellation (newest-started query wins), so progress is
/// guaranteed no matter how fast the token bumps.
@MainActor
final class PhotosAlbumsModel: ObservableObject {
    @Published private(set) var albums: [PhotosAlbum] = []
    /// False until the first `albums()` query lands — the grid shows a
    /// spinner before that and the friendly empty state only after.
    @Published private(set) var hasLoaded = false

    private let library: any PhotosLibraryDataSource
    private var lastQueryStart = Date.distantPast
    private var generation = 0
    /// Minimum spacing between `albums()` queries under live-reload churn
    /// (the query is an N+1 against the same store actor a scan writes to).
    private let minGap: TimeInterval = 2.0

    init(library: any PhotosLibraryDataSource) {
        self.library = library
    }

    /// Coalesced refresh — safe to call from a `.task(id: liveReloadToken)`
    /// that gets cancelled/re-keyed at any rate. Only the WAIT respects
    /// cancellation; a query that has started always completes and lands
    /// (unless a newer query started meanwhile).
    func refresh() async {
        let since = Date().timeIntervalSince(lastQueryStart)
        if since < minGap {
            try? await Task.sleep(nanoseconds: UInt64(max(minGap - since, 0) * 1_000_000_000))
            // Re-keyed while waiting: the newer task owns the refresh.
            guard !Task.isCancelled else { return }
        }
        lastQueryStart = Date()
        generation += 1
        let requestGeneration = generation
        let loaded = await library.albums()
        // A newer query started while this one ran — let that one land.
        guard requestGeneration == generation else { return }
        albums = loaded
        hasLoaded = true
    }
}

struct PhotosAlbumsView: View {
    let library: any PhotosLibraryDataSource
    /// Root-owned shared albums list (also drives the sidebar rows).
    @ObservedObject var albumsModel: PhotosAlbumsModel
    @ObservedObject var userState: PhotosUserStateStore
    var onOpenItem: ((MediaIndexItem) -> Void)?
    /// Host hook to delete items from their remotes + reconcile the index.
    /// Forwarded into the album detail so multi-select Delete/Share works
    /// inside albums exactly like the main timeline. nil = delete disabled.
    var onDeleteItems: (([MediaIndexItem]) -> Void)?
    /// Host's live-scan token, forwarded so an open album refreshes as a
    /// post-delete rescan prunes the index.
    var liveReloadToken: Int = 0

    private var gridColumns: [GridItem] {
        #if os(tvOS)
        Array(repeating: GridItem(.flexible(), spacing: 32), count: 4)
        #elseif os(macOS)
        [GridItem(.adaptive(minimum: 200, maximum: 260), spacing: 16)]
        #else
        [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 12)]
        #endif
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 20) {
                ForEach(albumsModel.albums) { album in
                    NavigationLink(value: album) {
                        AlbumCard(album: album, library: library)
                    }
                    #if os(tvOS)
                    .buttonStyle(.card)
                    #else
                    .buttonStyle(.plain)
                    #endif
                }
            }
            .padding()
        }
        .overlay {
            if !albumsModel.hasLoaded { ProgressView() }
            else if albumsModel.albums.isEmpty {
                ContentUnavailableView(
                    "No Albums",
                    systemImage: "rectangle.stack",
                    description: Text("Albums from Apple Photos exports and in-app albums appear here.")
                )
            }
        }
        .navigationDestination(for: PhotosAlbum.self) { album in
            PhotosAlbumDetailView(
                album: album,
                library: library,
                userState: userState,
                onOpenItem: onOpenItem,
                onDeleteItems: onDeleteItems,
                liveReloadToken: liveReloadToken
            )
        }
        // The ROOT view owns the refresh loop (it re-queries on every
        // live-reload token bump, coalesced by the model). This pane only
        // kicks a refresh if it somehow appears before the root's first
        // load has landed — a cheap no-op otherwise thanks to the model's
        // leading-edge gate.
        .task {
            if !albumsModel.hasLoaded { await albumsModel.refresh() }
        }
    }
}

// MARK: - Card

private struct AlbumCard: View {
    let album: PhotosAlbum
    let library: any PhotosLibraryDataSource

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PhotosThumbImage(item: album.keyItem, library: library, cornerRadius: 12)
                .aspectRatio(1, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if album.keyItem == nil {
                        Image(systemName: "rectangle.stack")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            Text(album.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text("\(album.itemCount) items")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Detail

/// Album detail = timeline grid scoped by `MediaFilter.albumID`.
///
/// NAVIGATION FIX (tapping a photo popped back to the album grid): the album
/// detail is a view PUSHED onto the Albums `NavigationStack` (inside the
/// `NavigationSplitView` detail column). A prior attempt made the album detail
/// own its own `.photosItemViewer`, but that viewer was STILL presented from the
/// pushed detail's local `@State` — presenting it (a `fullScreenCover` on iOS /
/// window-filling `overlay` on macOS, each wrapping its own NavigationStack)
/// mutated the pushed view on the same runloop the enclosing NavigationStack was
/// settling, collapsing the path so the album grid came back. That's why "album
/// detail owns its viewer" didn't fix it.
///
/// Now the album detail owns NO viewer. It routes taps into the ROOT-level
/// `PhotosViewerCoordinator` (via the environment), scoped to the album's full
/// ordered run for prev/next. The viewer is presented once above the whole split
/// view, so opening it can't disturb the Albums stack and closing it returns to
/// the album grid. When a host injects `onOpenItem` (MediaStream) that wins, as
/// on the main timeline.
struct PhotosAlbumDetailView: View {
    let album: PhotosAlbum
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    /// Host-provided full-screen hook (MediaStream gallery). When present the
    /// album defers to it exactly like the main timeline; otherwise it routes to
    /// the root viewer coordinator.
    var onOpenItem: ((MediaIndexItem) -> Void)?
    /// Host delete hook — enables multi-select Delete (and the viewer's Delete
    /// via the root coordinator) inside the album. nil = delete disabled.
    var onDeleteItems: (([MediaIndexItem]) -> Void)?
    /// Host's live-scan token — reloads the album grid as a post-delete rescan
    /// prunes the index (mirrors the root timeline's live reload).
    var liveReloadToken: Int = 0

    @StateObject private var model: PhotosTimelineModel
    #if !os(tvOS)
    /// Album-scoped multi-select (Cmd/Shift-click on macOS, Select mode on
    /// iOS) with the same Share/Delete toolbar as the main timeline.
    @StateObject private var selection = PhotosSelectionModel()
    #endif
    /// Root-level viewer. `nil` in standalone/preview → fall back to a local one.
    @Environment(\.photosViewerCoordinator) private var viewerCoordinator
    @State private var viewerContext: PhotosViewerContext?

    init(album: PhotosAlbum,
         library: any PhotosLibraryDataSource,
         userState: PhotosUserStateStore,
         onOpenItem: ((MediaIndexItem) -> Void)? = nil,
         onDeleteItems: (([MediaIndexItem]) -> Void)? = nil,
         liveReloadToken: Int = 0) {
        self.album = album
        self.library = library
        self.userState = userState
        self.onOpenItem = onOpenItem
        self.onDeleteItems = onDeleteItems
        self.liveReloadToken = liveReloadToken
        _model = StateObject(wrappedValue: PhotosTimelineModel(
            library: library,
            zoom: .month,
            filter: MediaFilter(albumID: album.id)
        ))
    }

    var body: some View {
        timeline
        .navigationTitle(album.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if !os(tvOS)
        .toolbar {
            // A DIRECT download button, deliberately not an "…" menu — the
            // host window already contributes the single Library Options
            // ellipsis; a second ellipsis here was explicit user feedback.
            ToolbarItem(placement: .primaryAction) {
                Button {
                    downloadAlbum()
                } label: {
                    Label("Download Album", systemImage: "arrow.down.circle")
                }
                .help("Keep an encrypted offline copy of this album on this device")
            }
        }
        #endif
        // Gentle live refresh — see PhotosTimelineModel.liveReload (keeps
        // paged sections + scroll position while a rescan prunes/grows).
        .onChange(of: liveReloadToken) { _, _ in
            model.liveReload()
        }
        // Local fallback ONLY when there's no root coordinator (standalone/
        // preview). Inside the app the root viewer presents; hosting it here too
        // would double-present and re-introduce the pop.
        .modifier(AlbumLocalViewerHost(
            enabled: viewerCoordinator == nil && onOpenItem == nil,
            context: $viewerContext,
            library: library,
            userState: userState
        ))
    }

    private var timeline: some View {
        #if os(tvOS)
        PhotosTimelineView(
            model: model,
            userState: userState,
            onOpenItem: onOpenItem ?? openInAlbum
        )
        #else
        PhotosTimelineView(
            model: model,
            userState: userState,
            onOpenItem: onOpenItem ?? openInAlbum,
            selection: selection,
            onDeleteItems: onDeleteItems
        )
        #endif
    }

    #if !os(tvOS)
    /// Queue every album member for offline download (storage-guarded; a
    /// refusal alerts through the root's offline-status modifier).
    private func downloadAlbum() {
        Task {
            let members = await library.items(inAlbum: album.id)
            PhotosOfflineMedia.download(members)
        }
    }
    #endif

    /// Open the tapped item scoped to the album's full ordered item run so
    /// prev/next steps across the whole album. Responsive open on a single-item
    /// context, then swap in the full album run once it's paged.
    private func openInAlbum(_ item: MediaIndexItem) {
        present(items: [item], index: 0)
        Task {
            let all = await model.allItems()
            guard isViewerOpen else { return }
            // Reposition strictly by the tapped item's id. If the full run
            // doesn't contain it (filter changed mid-walk → partial list),
            // keep the single-item run — the old `?? 0` fallback jumped the
            // viewer to the album's FIRST photo instead of the tapped one.
            guard let idx = all.firstIndex(where: { $0.id == item.id }) else { return }
            present(items: all, index: idx)
        }
    }

    private func present(items: [MediaIndexItem], index: Int) {
        if let viewerCoordinator {
            viewerCoordinator.present(items: items, index: index)
        } else {
            viewerContext = PhotosViewerContext(
                items: items,
                index: min(max(index, 0), max(items.count - 1, 0))
            )
        }
    }

    private var isViewerOpen: Bool {
        if let viewerCoordinator { return viewerCoordinator.isPresenting }
        return viewerContext != nil
    }
}

/// Local viewer host for the album detail's standalone/preview fallback.
private struct AlbumLocalViewerHost: ViewModifier {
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
