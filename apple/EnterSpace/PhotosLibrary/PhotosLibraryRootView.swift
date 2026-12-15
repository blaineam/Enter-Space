//
//  PhotosLibraryRootView.swift
//  Enter Space
//
//  Container for the Photos Library. iOS + macOS drive a rich, Photos-style
//  sidebar (PhotosSidebar): a Library section (Timeline / Places / Downloaded-
//  when-populated), a Media Types section (Favorites / Photos / Videos / Live /
//  RAW / Screenshots / 360 as directly selectable filter rows), and an
//  expandable Albums tree. Search is NOT a sidebar row: macOS gets a bare
//  toolbar search field (Theater-style, Cmd-F focusable), iOS a `.searchable`
//  field — an active query swaps the detail to the results grid and clearing
//  it returns to the previous view. tvOS keeps a focus-friendly TabView.
//
//  Selecting a media-type or album row filters the SAME timeline grid via a
//  MediaFilter — the filters are no longer buried behind search chips.
//
//  NOT wired into shipping navigation yet — hosts instantiate this directly
//  (see PhotosLibraryDemo.swift for the developer-mode entry).
//

import SwiftUI

struct PhotosLibraryRootView: View {
    let library: any PhotosLibraryDataSource

    /// Full-screen open hook injected by the host (MediaStream gallery at
    /// merge). nil = use the built-in inline viewer.
    var onOpenItem: ((MediaIndexItem) -> Void)?

    /// Bumped by the host while a scan lands new items — triggers a live
    /// timeline reload so newly indexed media appears without a full wait.
    var liveReloadToken: Int

    /// Host callback: files for these items were deleted from the remote;
    /// reconcile the index. nil = deletion disabled (previews/mock).
    var onDeleteItems: (([MediaIndexItem]) -> Void)?

    /// Host-provided floating status view (the scan-progress pill). Rendered
    /// bottom-leading INSIDE the detail column — anchoring it at the host
    /// window level put it at the window's corner, under the sidebar,
    /// unrelated to the content it describes.
    var statusAccessory: AnyView?

    /// iOS full-screen presentation: dismisses the cover. Rendered INSIDE
    /// the split view (sidebar toolbar) — a toolbar attached outside a
    /// NavigationSplitView never renders on iPhone, and wrapping the split
    /// view in a NavigationStack to host one renders it blank.
    var onDone: (() -> Void)?

    /// Host-provided Library Options menu (Add Folder / Rescan / Remove
    /// source). Rendered in the sidebar toolbar on iOS — the same place as
    /// Done — because a toolbar attached outside the split view never
    /// appears on iPhone. macOS keeps this menu on the window toolbar.
    var libraryOptions: AnyView?

    @StateObject private var userState: PhotosUserStateStore
    @StateObject private var timelineModel: PhotosTimelineModel
    @StateObject private var searchModel: PhotosTimelineModel
    /// The ONE albums list — sidebar rows and the albums grid both render it
    /// (see `PhotosAlbumsModel`; its leading-edge coalescing is what
    /// guarantees albums load even while a scan bumps `liveReloadToken`
    /// every 500 ms).
    @StateObject private var albumsModel: PhotosAlbumsModel
    #if !os(tvOS)
    @StateObject private var selection = PhotosSelectionModel()
    /// Single source-of-truth full-window viewer, presented once above the whole
    /// split view. Every grid (timeline / album detail / places) opens the
    /// viewer through this so presentation never mutates an enclosing
    /// NavigationStack path (the "tap-a-photo-in-an-album pops back to the grid"
    /// bug). See `PhotosViewerCoordinator`.
    @StateObject private var viewer = PhotosViewerCoordinator()
    @State private var sidebarSelection: PhotosSidebarItem? = .timeline
    @State private var albumsExpanded = false
    /// Live sidebar column visibility. Collapsed to `.detailOnly` while the
    /// viewer is up, then restored to whatever it was.
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    /// The visibility to restore when the viewer closes.
    @State private var visibilityBeforeViewer: NavigationSplitViewVisibility?
    /// True while the built-in full-window viewer is presented. On macOS the
    /// window toolbar is hidden for the duration: the viewer draws its OWN
    /// chrome, and leaving the toolbar up merged the host's "…" menu, a
    /// pushed album's back chevron, and a system overflow "…" right next to
    /// the viewer's controls (the "two ellipsis menus" + "back button near
    /// the ✕" feedback).
    @State private var viewerActive = false
    /// When true the detail shows the full-window album-tree grid (tapping the
    /// Albums row label, distinct from expanding the sidebar caret).
    @State private var showingAlbumsGrid = false
    /// Pending Places recenter target from a "navigate to place" deep-link (the
    /// viewer's tappable location row). Passed to `PhotosMapView`.
    @State private var placeTarget: PhotosPlaceTarget?
    /// Live offline-store mirror. Drives the sidebar's Downloaded row
    /// visibility and the fall-back-to-Timeline when the store empties while
    /// Downloaded is the current selection.
    @ObservedObject private var offlineManager = PhotosOfflineMedia.manager
    #endif
    #if os(macOS)
    /// Toolbar search-field focus, for Cmd-F.
    @FocusState private var searchFieldFocused: Bool
    #endif

    @State private var searchText = ""

    init(
        library: any PhotosLibraryDataSource,
        mutator: any PhotosLibraryMutating,
        onOpenItem: ((MediaIndexItem) -> Void)? = nil,
        liveReloadToken: Int = 0,
        onDeleteItems: (([MediaIndexItem]) -> Void)? = nil,
        statusAccessory: AnyView? = nil,
        onDone: (() -> Void)? = nil,
        libraryOptions: AnyView? = nil
    ) {
        self.library = library
        self.onOpenItem = onOpenItem
        self.liveReloadToken = liveReloadToken
        self.onDeleteItems = onDeleteItems
        self.statusAccessory = statusAccessory
        self.onDone = onDone
        self.libraryOptions = libraryOptions
        _userState = StateObject(wrappedValue: PhotosUserStateStore(mutator: mutator))
        _timelineModel = StateObject(wrappedValue: PhotosTimelineModel(library: library))
        _searchModel = StateObject(wrappedValue: PhotosTimelineModel(
            library: library, zoom: .month, filter: .all
        ))
        _albumsModel = StateObject(wrappedValue: PhotosAlbumsModel(library: library))
    }

    #if os(tvOS)
    enum Pane: String, CaseIterable, Identifiable {
        case timeline, map, albums, search
        var id: String { rawValue }
        var title: String {
            switch self {
            case .timeline: return String(localized: "Timeline")
            case .map: return String(localized: "Places")
            case .albums: return String(localized: "Albums")
            case .search: return String(localized: "Search")
            }
        }
        var symbol: String {
            switch self {
            case .timeline: return "photo.on.rectangle.angled"
            case .map: return "map"
            case .albums: return "rectangle.stack"
            case .search: return "magnifyingglass"
            }
        }
    }
    @State private var pane: Pane = .timeline
    #endif

    #if !os(tvOS)
    private var selectionModel: PhotosSelectionModel? { selection }
    #endif

    var body: some View {
        #if os(tvOS)
        tvBody
        #else
        splitBody
        #endif
    }

    #if !os(tvOS)
    private var splitBody: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            PhotosSidebar(
                albums: albumsModel.albums,
                library: library,
                selection: $sidebarSelection,
                albumsExpanded: $albumsExpanded,
                onOpenAlbumsGrid: {
                    // Leaving for a destination always exits an active
                    // search — otherwise the non-empty query keeps owning
                    // the detail and the grid "never appears".
                    searchText = ""
                    showingAlbumsGrid = true
                    // A REAL selection, so the collapsed iPhone split view
                    // actually pushes the detail (see PhotosSidebarItem).
                    sidebarSelection = .albumsGrid
                }
            )
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
            .navigationTitle("Photos")
            .toolbar {
                // iOS full-screen cover dismissal — the sidebar is the root
                // of the collapsed stack on iPhone, so Done is always
                // reachable (pushed panes get a Back chevron to it).
                if let onDone {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done", action: onDone)
                    }
                }
                // Same reason as Done: a host-level toolbar never renders
                // on iPhone. The Library Options menu (add / rescan /
                // remove scanned folders) has to live inside the split
                // view or iOS users cannot change their photo folders.
                #if os(iOS)
                if let libraryOptions {
                    ToolbarItem(placement: .primaryAction) {
                        libraryOptions
                    }
                }
                #endif
            }
        } detail: {
            detail
                // Scan-progress pill: bottom-CENTER of the content column,
                // stacked directly above the (also centered) zoom controls —
                // centered chrome over centered chrome reads intentional;
                // cornered placements looked stray. Hidden while the viewer
                // owns the window.
                .overlay(alignment: .bottom) {
                    if let statusAccessory, !viewerActive {
                        statusAccessory
                            .padding(.bottom, 72)
                    }
                }
                #if os(iOS)
                // Search rides the detail's navigation bar (no sidebar tab) —
                // a non-empty query swaps the detail to results below.
                .searchable(text: $searchText, prompt: "Places, dates, kinds, albums")
                #endif
                #if os(macOS)
                // Bare toolbar search field, Theater-style — the toolbar's own
                // glass item chrome is the only background. Hidden with the
                // rest of the toolbar while the viewer owns the window.
                .toolbar { searchToolbar }
                // Cmd-F focuses the toolbar search field.
                .background {
                    Button("") { searchFieldFocused = true }
                        .keyboardShortcut("f", modifiers: .command)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
                #endif
        }
        // Single root-level viewer host + coordinator injection. Only the
        // built-in inline viewer (host `onOpenItem == nil`) uses it; when the
        // host provides its own full-screen gallery the coordinator stays empty.
        .modifier(RootViewerHost(
            enabled: onOpenItem == nil,
            viewer: viewer,
            library: library,
            userState: userState,
            onActiveChanged: handleViewerActiveChanged,
            onDeleteItems: onDeleteItems
        ))
        // Aggregate offline-download ring/count pill + storage-refusal alert,
        // hosted once above the whole split view so it shows on every pane.
        .offlineDownloadsStatus()
        // "Restore to Photos" from the grid (toolbar + context menus); the
        // viewer hosts its own, see PhotosRestorePresenter.
        .photosRestoreHost()
        #if os(macOS)
        // See `viewerActive`: the viewer overlay owns ALL chrome while it's up.
        .toolbar(viewerActive ? .hidden : .automatic, for: .windowToolbar)
        #endif
        // Keyed on the live-scan token so the album list (sidebar rows + the
        // grid, both rendering `albumsModel`) grows as a running scan
        // discovers albums. The model coalesces leading-edge (first load
        // immediate, then ≥2 s apart) — a trailing debounce here starved
        // forever under the coordinator's 500 ms scan bumps.
        .task(id: liveReloadToken) {
            await albumsModel.refresh()
        }
        .onChange(of: sidebarSelection) { _, newValue in
            // Selecting any real sidebar row leaves the albums-grid pane AND
            // exits an active search: since the search moved off the sidebar
            // into a persistent toolbar/nav field, a forgotten non-empty
            // query otherwise kept owning the whole detail — clicking
            // sidebar destinations visibly did nothing (the "tabs don't
            // redraw" report).
            if newValue != nil, newValue != .albumsGrid {
                showingAlbumsGrid = false
                searchText = ""
            }
            applySidebarFilter(newValue)
        }
        .onChange(of: searchText) { _, _ in applySearchFilter() }
        .onChange(of: offlineManager.storedIDs) { _, ids in
            // The sidebar's Downloaded row hides itself when the offline store
            // empties; if it was the current selection, fall back to Timeline
            // rather than stranding the detail on a row that no longer exists.
            if ids.isEmpty, !offlineManager.hasPendingWork, sidebarSelection == .downloads {
                sidebarSelection = .timeline
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .photosNavigateToPlace)) { note in
            guard let lat = note.userInfo?["latitude"] as? Double,
                  let lon = note.userInfo?["longitude"] as? Double else { return }
            // Switch to the Places pane and stash the coordinate for the map to
            // center on. Leave the albums grid if it was showing.
            showingAlbumsGrid = false
            placeTarget = PhotosPlaceTarget(latitude: lat, longitude: lon)
            sidebarSelection = .places
        }
    }
    #endif

    // MARK: - iOS/macOS detail

    #if !os(tvOS)
    /// A stable title for the current timeline-filtered destination.
    private var timelineTitle: String {
        switch sidebarSelection {
        case .favorites: return String(localized: "Favorites")
        case .kind(let k): return k.displayName
        case .album(let id):
            return albumsModel.albums.first(where: { $0.id == id })?.title ?? String(localized: "Album")
        default: return String(localized: "Library")
        }
    }

    @ViewBuilder
    private var detail: some View {
        if isSearchActive {
            // An active query swaps the WHOLE detail to the results grid —
            // sidebar selection and the albums-grid pane are left untouched,
            // so clearing the field returns to exactly the previous view.
            searchResults
                .navigationTitle("Search")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        } else if showingAlbumsGrid || sidebarSelection == .albumsGrid {
            // Full-window album-tree grid — the Albums row-label action.
            // Wrapped in its OWN NavigationStack: a NavigationSplitView's detail
            // column is not itself a navigation stack, so PhotosAlbumsView's
            // `NavigationLink(value:)` + `.navigationDestination` had nowhere to
            // push and tapping a tile did nothing (the "album tile does nothing"
            // bug). The stack gives the destination a home.
            NavigationStack {
                PhotosAlbumsView(
                    library: library,
                    albumsModel: albumsModel,
                    userState: userState,
                    onOpenItem: onOpenItem,
                    onDeleteItems: onDeleteItems,
                    liveReloadToken: liveReloadToken
                )
                .navigationTitle("Albums")
            }
        } else {
            switch sidebarSelection {
            case .places:
                PhotosMapView(
                    library: library,
                    userState: userState,
                    onOpenItem: onOpenItem,
                    centerTarget: placeTarget
                )
                .navigationTitle("Places")
            case .downloads:
                PhotosDownloadsView(library: library, userState: userState)
                    .navigationTitle("Downloaded")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
            default:
                // Timeline (optionally filtered by favorites / kind / album).
                PhotosTimelineView(
                    model: timelineModel,
                    userState: userState,
                    onOpenItem: onOpenItem,
                    onViewerActiveChanged: handleViewerActiveChanged,
                    selection: selectionModel,
                    onDeleteItems: onDeleteItems
                )
                .navigationTitle(timelineTitle)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                // Gentle live refresh: preserves paged sections + the scroll
                // position (the full `reload` dropped every paged section and
                // scroll-jumped on every 500 ms scan tick — the grid was
                // unusable while a scan ran).
                .onChange(of: liveReloadToken) { _, _ in
                    timelineModel.liveReload()
                }
                .toolbar {
                    // Bulk offline action for the Favorites destination: pull
                    // the full filtered run and queue it (storage-guarded).
                    if sidebarSelection == .favorites {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                downloadAllFavorites()
                            } label: {
                                Label("Download All Favorites", systemImage: "arrow.down.circle")
                            }
                            .help("Keep encrypted offline copies of every favorite on this device")
                        }
                    }
                }
            }
        }
    }

    /// Queue every item of the current favorites-filtered timeline for
    /// offline download (storage-guarded; refusals alert via the status
    /// modifier's shared notice).
    private func downloadAllFavorites() {
        Task {
            let items = await timelineModel.allItems()
            PhotosOfflineMedia.download(items)
        }
    }

    /// Collapse the sidebar when the viewer opens; restore its prior state on
    /// close. Only the built-in inline viewer fires this (host-provided
    /// `onOpenItem` opens its own window and doesn't need it).
    private func handleViewerActiveChanged(_ active: Bool) {
        viewerActive = active
        if active {
            if visibilityBeforeViewer == nil {
                visibilityBeforeViewer = columnVisibility
            }
            withAnimation { columnVisibility = .detailOnly }
        } else if let prior = visibilityBeforeViewer {
            withAnimation { columnVisibility = prior }
            visibilityBeforeViewer = nil
        }
    }

    /// Push the selected row's filter onto the timeline model (or leave the
    /// timeline as-is for the places/search panes, which have their own data).
    /// Applied IMMEDIATELY — the model's debounce is for search keystrokes,
    /// and a destination click should never sit on the previous
    /// destination's grid waiting out a debounce.
    private func applySidebarFilter(_ item: PhotosSidebarItem?) {
        guard let item, item.isTimelineFiltered else { return }
        timelineModel.applyFilter(item.filter())
    }
    #endif

    // MARK: - Root viewer host

    // MARK: - tvOS

    #if os(tvOS)
    private var tvBody: some View {
        TabView(selection: $pane) {
            ForEach(Pane.allCases) { p in
                NavigationStack {
                    tvPaneBody(p)
                        .navigationTitle(p.title)
                }
                .tabItem { Label(p.title, systemImage: p.symbol) }
                .tag(p)
            }
        }
    }

    @ViewBuilder
    private func tvPaneBody(_ pane: Pane) -> some View {
        switch pane {
        case .timeline:
            PhotosTimelineView(
                model: timelineModel,
                userState: userState,
                onOpenItem: onOpenItem
            )
        case .map:
            PhotosMapView(library: library, userState: userState, onOpenItem: onOpenItem)
        case .albums:
            PhotosAlbumsView(
                library: library,
                albumsModel: albumsModel,
                userState: userState,
                onOpenItem: onOpenItem
            )
        case .search:
            searchPane
        }
    }
    #endif

    // MARK: - Search

    /// Search drives `MediaFilter.searchText` over a month-zoom timeline —
    /// results stay sectioned and paged, so even a broad query never loads the
    /// whole library. There is no sidebar Search row: on iOS/macOS the query
    /// comes from the toolbar/nav search field and `detail` swaps to this grid
    /// while it's non-empty (its filter-aware empty state covers no-match
    /// queries).
    #if !os(tvOS)
    private var searchResults: some View {
        PhotosTimelineView(
            model: searchModel,
            userState: userState,
            onOpenItem: onOpenItem,
            onViewerActiveChanged: handleViewerActiveChanged,
            showsZoomPicker: false,
            selection: selectionModel,
            onDeleteItems: onDeleteItems
        )
    }
    #endif

    #if os(macOS)
    /// Bare toolbar search field (Theater pattern): NO custom background or
    /// stroke — the window toolbar already renders its own glass chrome
    /// around toolbar content, and layering a capsule inside it doubles the
    /// background.
    @ToolbarContentBuilder
    private var searchToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search photos", text: $searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFieldFocused)
                    .frame(width: 170)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 6)
        }
    }
    #endif

    /// tvOS keeps its dedicated Search tab (no sidebar there).
    #if os(tvOS)
    private var searchPane: some View {
        Group {
            if currentSearchFilter.isTrivial {
                ContentUnavailableView(
                    "Search Your Library",
                    systemImage: "magnifyingglass",
                    description: Text("Try a place (\"Kyoto\"), a month (\"June 2021\"), a kind (\"video\"), or an album name.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PhotosTimelineView(
                    model: searchModel,
                    userState: userState,
                    onOpenItem: onOpenItem,
                    showsZoomPicker: false
                )
            }
        }
        .searchable(text: $searchText, prompt: "Places, dates, kinds, albums")
        .onChange(of: searchText) { _, _ in applySearchFilter() }
    }
    #endif

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A non-empty (post-trim) query is "active" and owns the detail column.
    private var isSearchActive: Bool { !trimmedSearchText.isEmpty }

    private var currentSearchFilter: MediaFilter {
        MediaFilter(
            kinds: nil,
            favoritesOnly: false,
            albumID: nil,
            searchText: trimmedSearchText.isEmpty ? nil : trimmedSearchText
        )
    }

    private func applySearchFilter() {
        searchModel.filter = currentSearchFilter
    }
}

#if !os(tvOS)
/// Injects the shared viewer coordinator into the environment and hosts the
/// single full-window viewer above the whole split view. Kept as a modifier so
/// the coordinator is observed here (re-presenting on `context` changes) without
/// bloating `PhotosLibraryRootView.body`.
private struct RootViewerHost: ViewModifier {
    let enabled: Bool
    @ObservedObject var viewer: PhotosViewerCoordinator
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    let onActiveChanged: (Bool) -> Void
    /// Host's index-reconcile hook, forwarded so the viewer's Delete works from
    /// every grid context (timeline, album detail, places).
    let onDeleteItems: (([MediaIndexItem]) -> Void)?

    func body(content: Content) -> some View {
        if enabled {
            content
                .environment(\.photosViewerCoordinator, viewer)
                .photosItemViewer(
                    context: $viewer.context,
                    library: library,
                    userState: userState,
                    onActiveChanged: onActiveChanged,
                    onDeleteItems: onDeleteItems
                )
        } else {
            content
        }
    }
}
#endif
