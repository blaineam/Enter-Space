//
//  PhotosItemViewer.swift
//  Enter Space
//
//  Shared grid cells + the full-screen viewing seam for the Photos
//  Library.
//
//  FULL-SCREEN DELEGATION (TODO at merge):
//  The real full-screen experience is MediaStream's gallery — the host
//  injects `onOpenItem: (MediaIndexItem) -> Void` into
//  `PhotosLibraryRootView` and builds a `MediaGalleryTarget` from the
//  item, exactly like RemoteFilesView.openMediaGallery() does
//  (EnterSpace/FileManager/MediaGalleryIntegration.swift):
//
//      onOpenItem: { item in
//          let target = MediaGalleryTarget.remote(
//              name: item.remote,
//              path: (item.path as NSString).deletingLastPathComponent,
//              title: item.fileName,
//              initialFile: item.fileName
//          )
//          openWindow(id: "media-gallery-window", value: target)   // macOS
//          // iOS: present MediaGalleryWindowView(target:) as the
//          // ephemeral sheet, same as RemoteFilesView's
//          // ephemeralGalleryTarget path.
//      }
//
//  Until the host wires that, the placeholder inline viewer below renders
//  the mock's thumbnails full-screen with metadata + favorite/rating
//  affordances, so the whole library flow is exercisable today.
//

import SwiftUI
import Combine
import MediaStream
#if !os(tvOS)
import ImageIO
#endif

// MARK: - Thumb memory cache

/// Process-wide SYNCHRONOUS thumbnail memory cache. The async thumbnail
/// pipeline (disk decode at best, network at worst) populates it; views check
/// it synchronously in `body` so a previously-seen thumb renders on the FIRST
/// frame with no placeholder flash. Without this, every navigation back to
/// the timeline re-awaited the async pipeline and visibly re-popped every
/// cell (the "thumbnails regenerate every time" feedback).
///
/// Keyed by item id + requested size bucket; cost = decoded pixel bytes,
/// capped at ~200 MB so the cache trims itself under memory pressure.
enum PhotosThumbMemoryCache {
    private nonisolated(unsafe) static let cache: NSCache<NSString, PLPlatformImage> = {
        let cache = NSCache<NSString, PLPlatformImage>()
        cache.totalCostLimit = 200 * 1024 * 1024
        return cache
    }()

    private nonisolated static func key(id: String, size: CGFloat) -> NSString {
        "\(id)|\(Int(size))" as NSString
    }

    /// Drop everything. Called when the app backgrounds (iOS/tvOS): NSCache
    /// does NOT shed content while the process is suspended, and a ~200 MB
    /// resident thumb cache made suspended EnterSpace a prime jetsam-eviction
    /// target (device JetsamEvent logs showed ~220 MB suspended → killed).
    /// The encrypted disk mirror stays warm, so the grid repopulates quickly.
    nonisolated static func flush() {
        cache.removeAllObjects()
    }

    nonisolated static func image(id: String, size: CGFloat) -> PLPlatformImage? {
        cache.object(forKey: key(id: id, size: size))
    }

    nonisolated static func store(_ image: PLPlatformImage, id: String, size: CGFloat) {
        cache.setObject(image, forKey: key(id: id, size: size), cost: cost(of: image))
    }

    /// Approximate decoded footprint in bytes.
    private nonisolated static func cost(of image: PLPlatformImage) -> Int {
        #if canImport(UIKit)
        let cg = image.cgImage
        #else
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        guard let cg else { return 4 * 256 * 256 }
        return cg.bytesPerRow * cg.height
    }
}

// MARK: - Thumb image

/// Async thumbnail with a neutral placeholder. Requests are cancelled by
/// `.task(id:)` when the cell is reused for a different item. A process-wide
/// memory cache is checked SYNCHRONOUSLY in `body`, so revisiting a grid
/// renders instantly with no async hop or placeholder flash.
struct PhotosThumbImage: View {
    let item: MediaIndexItem?
    let library: any PhotosLibraryDataSource
    var cornerRadius: CGFloat = 0
    var targetSize: CGFloat = 256
    /// Viewer mode: show the WHOLE image at its own aspect ratio (letterboxed)
    /// instead of aspect-filling + clipping into the proposed frame. Grid
    /// cells keep the default fill (square crop is the grid's design); the
    /// full-screen viewer must never crop.
    var fit: Bool = false

    @State private var image: PLPlatformImage?

    /// The image to render THIS frame: async-loaded state if present, else a
    /// synchronous memory-cache hit (first frame after a view rebuild).
    private var displayImage: PLPlatformImage? {
        if let image { return image }
        guard let item else { return nil }
        return PhotosThumbMemoryCache.image(id: item.id, size: targetSize)
    }

    var body: some View {
        if fit { fitBody } else { fillBody }
    }

    @ViewBuilder
    private var fitBody: some View {
        Group {
            if let displayImage {
                plImage(displayImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: item?.id) { await loadImage() }
    }

    private var fillBody: some View {
        GeometryReader { geo in
            ZStack {
                Rectangle().fill(.quaternary)
                if let displayImage {
                    plImage(displayImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: item?.id) { await loadImage() }
    }

    private func loadImage() async {
            guard let item else { image = nil; return }
            // Memory-cache hit: no async pipeline at all.
            if let hit = PhotosThumbMemoryCache.image(id: item.id, size: targetSize) {
                image = hit
                return
            }
            #if !os(tvOS)
            // OFFLINE-FIRST: an item stored in the OfflineMediaStore decodes
            // straight from the encrypted local original — zero network. For
            // video-backed items the local decode needs a full decrypt pass,
            // so those try the (cheap, cached) thumbnail path first and use
            // the offline frame as the no-network fallback below.
            let stored = PhotosOfflineMedia.manager.storedIDs.contains(item.id)
            if stored && item.kind != .video {
                if let offline = await PhotosOfflineImageLoader.image(
                    for: item, targetPixels: min(targetSize * 2, 2048)) {
                    image = offline
                    PhotosThumbMemoryCache.store(offline, id: item.id, size: targetSize)
                    return
                }
            }
            #endif
            image = await library.thumbnail(
                for: item,
                size: CGSize(width: targetSize, height: targetSize)
            )
            #if !os(tvOS)
            if image == nil, stored {
                image = await PhotosOfflineImageLoader.image(
                    for: item, targetPixels: min(targetSize * 2, 2048))
            }
            #endif
            if let loaded = image {
                PhotosThumbMemoryCache.store(loaded, id: item.id, size: targetSize)
            }
    }

    private func plImage(_ img: PLPlatformImage) -> Image {
        #if canImport(UIKit)
        return Image(uiImage: img)
        #else
        return Image(nsImage: img)
        #endif
    }
}

// MARK: - Grid cell

/// One square timeline/grid cell: thumbnail + kind/favorite badges +
/// context menu for favorite/rating (writes through PhotosUserStateStore).
struct PhotosThumbCell: View {
    let item: MediaIndexItem?
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    var isSelected: Bool = false
    /// iOS edit mode is on: unselected cells show an empty selection circle and
    /// the long-press context menu stands down so a hold can start a sweep.
    var isSelecting: Bool = false
    /// Drag-out payload: the items a drag starting on this cell exports (the
    /// cell itself, or the whole active selection). nil = dragging disabled.
    var dragItems: (() -> [MediaIndexItem])? = nil
    let onTap: () -> Void
    #if !os(tvOS)
    @Environment(\.photosRestorePresenter) private var restorePresenter
    #endif

    var body: some View {
        #if os(tvOS)
        Button(action: onTap) { cellContent }
            .buttonStyle(.card)
            .aspectRatio(1, contentMode: .fit)
        #else
        cellContent
            .aspectRatio(1, contentMode: .fit)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            // Drag-out stands down in Select mode: a hold there starts a sweep
            // selection, and the system's drag lift would steal the touch.
            .modifier(ThumbDragModifier(dragItems: isSelecting ? nil : dragItems))
        #endif
    }

    private var cellContent: some View {
        ZStack(alignment: .bottomLeading) {
            PhotosThumbImage(item: item, library: library)

            #if !os(tvOS)
            if isSelected {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.28))
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
            }
            #endif

            if let item {
                HStack(spacing: 3) {
                    if item.kind != .photo {
                        Image(systemName: item.kind.symbolName)
                            .font(.caption2)
                    }
                    if let duration = item.formattedDuration {
                        Text(duration).font(.caption2.monospacedDigit())
                    }
                    Spacer(minLength: 0)
                    #if !os(tvOS)
                    // Download state, bottom-right: progress ring while the
                    // item transfers, arrow-down badge once stored offline.
                    OfflineCellStatusIcon(
                        manager: PhotosOfflineMedia.manager,
                        itemID: item.id
                    )
                    #endif
                    if item.favorite {
                        Image(systemName: "heart.fill").font(.caption2)
                    }
                    if let rating = item.rating {
                        Text("★\(rating)").font(.caption2)
                    }
                }
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding(4)
            }
        }
        #if !os(tvOS)
        .overlay(alignment: .topTrailing) {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .shadow(radius: 2)
                    .padding(5)
                    .transition(.scale.combined(with: .opacity))
            } else if isSelecting {
                Image(systemName: "circle")
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 2)
                    .padding(5)
            }
        }
        // NO contextMenu on tvOS: each one registers a long-press gesture
        // node PER CELL, and the focus engine re-walks that graph on every
        // remote press — with thousands of grid cells the walk took SECONDS
        // per press (watchdog backtraces: main thread 5s+ deep in the
        // Gestures framework / focus updates; the "grid navigation is not
        // responsive" report). Favorite/rate live in the item viewer there.
        .contextMenu {
            // Empty while selecting: a hold must start the sweep, not a menu.
            if !isSelecting { contextMenuItems }
        }
        #endif
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if let item {
            Button {
                userState.setFavorite(!item.favorite, for: item)
            } label: {
                Label(
                    item.favorite ? "Unfavorite" : "Favorite",
                    systemImage: item.favorite ? "heart.slash" : "heart"
                )
            }
            Menu {
                ForEach(1...5, id: \.self) { stars in
                    Button {
                        userState.setRating(stars, for: item)
                    } label: {
                        Label(
                            String(repeating: "★", count: stars),
                            systemImage: item.rating == stars ? "checkmark" : "star"
                        )
                    }
                }
                if item.rating != nil {
                    Button("Clear Rating", role: .destructive) {
                        userState.setRating(nil, for: item)
                    }
                }
            } label: {
                Label("Rate", systemImage: "star")
            }
            #if !os(tvOS)
            Divider()
            if PhotosOfflineMedia.manager.storedIDs.contains(item.id) {
                Button(role: .destructive) {
                    PhotosOfflineMedia.removeDownload(item)
                } label: {
                    Label("Remove Download", systemImage: "arrow.down.circle.dotted")
                }
            } else if PhotosOfflineMedia.manager.isDownloadingOrQueued(item.id) {
                Button {
                    PhotosOfflineMedia.manager.cancel(id: item.id)
                } label: {
                    Label("Cancel Download", systemImage: "xmark.circle")
                }
            } else {
                Button {
                    PhotosOfflineMedia.download([item])
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
            Button {
                restorePresenter?.present([item])
            } label: {
                Label("Restore to Photos", systemImage: "photo.badge.arrow.down")
            }
            #endif
            Divider()
            Button(action: onTap) {
                Label("Open", systemImage: "arrow.up.left.and.arrow.down.right")
            }
        }
    }
}

#if !os(tvOS)
/// Attaches `.onDrag` only when a payload closure is provided, so cells in
/// contexts without drag-out (placeholders, tvOS) stay untouched.
private struct ThumbDragModifier: ViewModifier {
    let dragItems: (() -> [MediaIndexItem])?

    func body(content: Content) -> some View {
        if let dragItems {
            content.onDrag { PhotosDragExport.provider(for: dragItems()) }
        } else {
            content
        }
    }
}
#endif

// MARK: - Flat items grid (map cluster grids, ad-hoc lists)

struct PhotosItemsGridView: View {
    let items: [MediaIndexItem]
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    var columns: Int = PhotosTimelineView.defaultDayColumns
    var onOpenItem: ((MediaIndexItem) -> Void)?

    @State private var viewerContext: PhotosViewerContext?

    var body: some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: columns),
                spacing: 2
            ) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    PhotosThumbCell(
                        item: userState.resolve(item),
                        library: library,
                        userState: userState,
                        dragItems: { [item] }
                    ) {
                        if let onOpenItem {
                            onOpenItem(userState.resolve(item))
                        } else {
                            // This grid already holds the full ordered run, so
                            // the viewer can page across all of it directly.
                            // Resolve the position by id at open time — never
                            // trust a numeric index captured at render time.
                            let idx = items.firstIndex(where: { $0.id == item.id }) ?? index
                            viewerContext = PhotosViewerContext(items: items, index: idx)
                        }
                    }
                }
            }
            .padding(2)
        }
        .photosItemViewer(context: $viewerContext, library: library, userState: userState)
    }
}

// MARK: - Inline viewer (mock placeholder)

/// What the viewer presents: the FULL ordered run of the current filtered
/// timeline (flattened across all sections/days) + the start index. Prev/next
/// steps through this whole list, not just one section.
struct PhotosViewerContext: Identifiable {
    let id = UUID()
    let items: [MediaIndexItem]
    var index: Int
}

// MARK: - Root-level viewer coordinator
//
// NAVIGATION FIX (tapping a photo INSIDE an opened album popped back to the
// albums grid):
//
// The album detail is a view pushed onto the Albums `NavigationStack` (which
// itself lives inside the `NavigationSplitView` detail column). When that pushed
// view presented the full-window viewer from its OWN local `@State`
// (`fullScreenCover` on iOS / `overlay` on macOS), the presentation mutated the
// pushed view's identity/state on the same runloop the enclosing NavigationStack
// was still settling its push — SwiftUI collapsed the navigation path and the
// album grid came back. The earlier "album detail owns its own viewer" attempt
// failed for exactly this reason: the viewer was STILL owned by the pushed
// detail, so presenting it still disturbed the stack.
//
// The fix: a single source-of-truth viewer coordinator owned by the root view,
// injected through the environment. Any grid (timeline, album detail, places)
// opens the viewer by writing the FULL ordered run into this coordinator; the
// viewer is presented ONCE at the top of the split view, above every
// NavigationStack. Opening it therefore can't touch any navigation path, so the
// album stays pushed and closing returns to the album grid.
@MainActor
final class PhotosViewerCoordinator: ObservableObject {
    @Published var context: PhotosViewerContext?

    /// Present the viewer on the given ordered run at `index`.
    func present(items: [MediaIndexItem], index: Int) {
        guard !items.isEmpty else { return }
        context = PhotosViewerContext(items: items, index: min(max(index, 0), items.count - 1))
    }

    var isPresenting: Bool { context != nil }
}

private struct PhotosViewerCoordinatorKey: EnvironmentKey {
    static let defaultValue: PhotosViewerCoordinator? = nil
}

extension EnvironmentValues {
    /// Root-provided viewer coordinator. `nil` in standalone/preview/tvOS hosts,
    /// where grids fall back to a local viewer. See `PhotosViewerCoordinator`.
    var photosViewerCoordinator: PhotosViewerCoordinator? {
        get { self[PhotosViewerCoordinatorKey.self] }
        set { self[PhotosViewerCoordinatorKey.self] = newValue }
    }
}

extension View {
    /// Presents the full-window inline viewer as an edge-to-edge overlay
    /// within the Photos window — full screen on iOS/tvOS, and a
    /// window-filling `.overlay` on macOS (rather than a sheet that leaves
    /// the window chrome around it). Replaced by MediaStream delegation when
    /// the host injects `onOpenItem` — see file header.
    ///
    /// `onActiveChanged` fires true when the viewer opens and false when it
    /// closes, so the host can collapse/restore the sidebar (issue: sidebar
    /// should get out of the way while viewing).
    ///
    /// `onDeleteItems` is the host's index-reconcile hook (same one the grid's
    /// multi-select delete uses). nil = the viewer's Delete button is disabled
    /// (previews/mock).
    func photosItemViewer(
        context: Binding<PhotosViewerContext?>,
        library: any PhotosLibraryDataSource,
        userState: PhotosUserStateStore,
        onActiveChanged: ((Bool) -> Void)? = nil,
        onDeleteItems: (([MediaIndexItem]) -> Void)? = nil
    ) -> some View {
        #if os(macOS)
        overlay {
            if let ctx = context.wrappedValue {
                PhotosInlineViewer(
                    context: ctx,
                    library: library,
                    userState: userState,
                    onDeleteItems: onDeleteItems
                ) {
                    context.wrappedValue = nil
                }
                .photosRestoreHost()
                .transition(.opacity)
                .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: context.wrappedValue?.id)
        .onChange(of: context.wrappedValue?.id) { _, id in
            onActiveChanged?(id != nil)
        }
        #else
        fullScreenCover(item: context) { ctx in
            PhotosInlineViewer(
                context: ctx,
                library: library,
                userState: userState,
                onDeleteItems: onDeleteItems
            ) {
                context.wrappedValue = nil
            }
            #if !os(tvOS)
            .photosRestoreHost()
            #endif
        }
        .onChange(of: context.wrappedValue?.id) { _, id in
            onActiveChanged?(id != nil)
        }
        #endif
    }
}

/// Full-window viewer: centered, prominent media (photos + inline video / Live
/// press-and-hold playback) with Apple-Photos-style chrome: ONE unified glass
/// top bar (✕ · title + position · actions) plus side prev/next chevrons on
/// macOS and a Share ‹ › Delete bottom bar on iOS — all in a single chrome
/// layer whose visibility toggles on a tap/click of the media (fade + slight
/// slide). Chrome starts visible; hidden = fully immersive. Metadata is
/// revealed on demand in a popover instead of a permanent bottom info-dump.
struct PhotosInlineViewer: View {
    let context: PhotosViewerContext
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    /// Host hook to reconcile the index after a remote delete (same hook the
    /// grid's multi-select delete uses). nil = Delete disabled (previews/mock).
    let onDeleteItems: (([MediaIndexItem]) -> Void)?
    let onClose: () -> Void

    @State private var index: Int
    @State private var showingInfo = false
    /// Photos-style chrome visibility: starts VISIBLE, and a single tap/click
    /// on the media toggles the whole chrome layer (top bar, prev/next
    /// chevrons, iOS bottom bar) with a short fade + slide. Videos keep the
    /// AVPlayer's own transport, so no toggle tap is attached to them —
    /// navigating onto one force-reveals the chrome instead (see
    /// `revealChromeIfPlayerOwned`).
    @State private var chromeVisible = true
    /// Items deleted from THIS viewer session. The context's item run is
    /// immutable, so deletions filter it — the viewer advances to the next
    /// surviving item (and closes when none are left).
    @State private var deletedIDs: Set<MediaIndexItem.ID> = []
    #if !os(tvOS)
    @StateObject private var actions = PhotosSelectionActions()
    @State private var confirmingDelete = false
    #if !os(tvOS)
    @Environment(\.photosRestorePresenter) private var restorePresenter
    #endif
    #endif

    init(context: PhotosViewerContext,
         library: any PhotosLibraryDataSource,
         userState: PhotosUserStateStore,
         onDeleteItems: (([MediaIndexItem]) -> Void)? = nil,
         onClose: @escaping () -> Void) {
        self.context = context
        self.library = library
        self.userState = userState
        self.onDeleteItems = onDeleteItems
        self.onClose = onClose
        _index = State(initialValue: context.index)
    }

    /// The live item run: the context's ordered items minus in-session deletes.
    private var items: [MediaIndexItem] {
        deletedIDs.isEmpty
            ? context.items
            : context.items.filter { !deletedIDs.contains($0.id) }
    }

    /// Pages kept alive on each side of the current one (see the pager note).
    private static let pagerRadius = 3

    private var currentItem: MediaIndexItem? {
        guard items.indices.contains(index) else { return nil }
        return userState.resolve(items[index])
    }

    private var canGoBack: Bool { index > 0 }
    private var canGoForward: Bool { index < items.count - 1 }

    /// Only genuine videos use the video player by default. Live Photos show
    /// their still and play their motion on press-and-hold (see LivePhotoView).
    private static func isVideo(_ item: MediaIndexItem) -> Bool {
        item.kind == .video
    }

    /// Video vs still discrimination for a `.pano360` item — the kind covers
    /// both (Insta360 `.insv` = video, `.insp`/equirectangular still = photo).
    /// Decided by extension so the viewer routes 360 video → sphere VIDEO player
    /// and 360 photo → sphere IMAGE viewer.
    private static let panoVideoExtensions: Set<String> =
        ["insv", "mp4", "mov", "m4v", "mkv", "webm", "ts", "m2ts", "mts"]

    private static func isPanoVideo(_ item: MediaIndexItem) -> Bool {
        let ext = (item.path as NSString).pathExtension.lowercased()
        return panoVideoExtensions.contains(ext)
    }

    var body: some View {
        #if os(macOS)
        // A bare full-window overlay with its OWN chrome — deliberately NOT a
        // NavigationStack whose toolbar merges into the window toolbar. That
        // merge put the viewer's controls NEXT TO the underlying grid's
        // window-toolbar items (the host "…" menu, a pushed album's back
        // chevron, and a system overflow "…" when it all didn't fit) — the
        // "two ellipsis menus" + "back button near the ✕" feedback. The root
        // hides the window toolbar entirely while the viewer is up; every
        // control the viewer needs lives in `chromeLayer`, ONE toggleable
        // layer (single glass top bar + side chevrons) that a click on the
        // media fades in/out, Photos-style. Esc / arrow keys keep working
        // while it's hidden (ArrowKeyCatcher in `content`).
        content
            // ignoresSafeArea: the chrome must hug the WINDOW's true top
            // edge — inheriting the (hidden-toolbar) top safe-area inset
            // left the bar floating partway down the letterbox, over the
            // video's frame.
            .overlay { chromeLayer.ignoresSafeArea() }
            .modifier(ViewerDeleteShareSupport(
                actions: actions,
                confirmingDelete: $confirmingDelete,
                onConfirmDelete: { await deleteCurrent() }
            ))
        #elseif os(iOS)
        // Custom chrome (not a NavigationStack toolbar) so a single tap on
        // the media can fade ALL bars in/out together, Photos-style. The bars
        // are safe-area insets rather than overlays, so an AVPlayer's
        // transport controls never sit UNDER them; when the chrome hides, the
        // media expands edge-to-edge.
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if chromeVisible {
                    topBar
                        .transition(.opacity.combined(with: .offset(y: -16)))
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if chromeVisible {
                    bottomBar
                        .transition(.opacity.combined(with: .offset(y: 16)))
                }
            }
            .modifier(ViewerDeleteShareSupport(
                actions: actions,
                confirmingDelete: $confirmingDelete,
                onConfirmDelete: { await deleteCurrent() }
            ))
            // iOS presents the viewer as a fullScreenCover, which blocks
            // the root's alert/pill host — give the viewer its own so
            // download progress + storage refusals stay visible here.
            .offlineDownloadsStatus(bottomPadding: 84)
            .statusBarHidden(!chromeVisible)
        #else
        NavigationStack {
            content
        }
        .onExitCommand(perform: onClose)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            #if os(macOS)
            pagedContent
            #else
            // CONSTANT-SHAPE, LIVE-WINDOW PAGER. This used to build a full
            // media view (zoom container, thumb loader, LivePhoto/RAW/video
            // hosts) for EVERY item of the viewer's run — the whole filtered
            // library, tens of thousands of items — and re-evaluated all of
            // them on each state change. Field logs show 1–7 s main-thread
            // stalls (Hasher / CoreViewSubviewsCount / geometry-proxy
            // recursion) and a 10 s scene-update watchdog kill. Now only pages
            // within `pagerRadius` of the current index are real; the rest are
            // empty `Color.clear` placeholders. The page COUNT and tags never
            // change as you swipe (a sliding window that added/removed pages
            // mid-swipe corrupted the pager offset and made the index run
            // away), so the pager keeps its geometry and swipes stay native.
            let run = items
            TabView(selection: $index) {
                ForEach(0..<run.count, id: \.self) { i in
                    Group {
                        if abs(i - index) <= Self.pagerRadius {
                            mediaContent(for: userState.resolve(run[i]), isCurrent: i == index)
                        } else {
                            Color.clear
                        }
                    }
                    .tag(i)
                }
            }
            #if os(iOS)
            .tabViewStyle(.page(indexDisplayMode: .never))
            #endif
            #endif
        }
        #if os(macOS)
        // Arrow-key navigation across the whole list + Esc to close — both
        // must keep working while the chrome is hidden.
        .background(ArrowKeyCatcher(
            onPrev: { step(-1) },
            onNext: { step(1) },
            onClose: onClose
        ))
        #endif
        // Player-owned items (video, 360 video) carry no chrome-toggle tap,
        // so landing on one with hidden chrome would leave it unreachable —
        // force-reveal instead.
        .onChange(of: index) { _, _ in revealChromeIfPlayerOwned() }
        // RUN-SPLICE REPOSITION: grids open the viewer on a seed run (the
        // tapped item / its section) and then present AGAIN with the full
        // ordered run. `@State index`'s `initialValue` only applies when the
        // state storage is first created, so it survived that context swap —
        // the OLD numeric index was applied to the NEW run and the viewer
        // jumped to an unrelated photo (openInAlbum's single-item seed left
        // index 0 → "opens the first photo instead of the one I tapped").
        // Adopt the new context's start index, which every caller computes by
        // matching the CURRENT item's id, so the photo on screen never changes.
        .onChange(of: context.id) { _, _ in
            index = min(max(context.index, 0), max(items.count - 1, 0))
        }
    }

    // MARK: - Media

    /// The centered media for one item: video player for `.video`, Live
    /// press-and-hold for `.live`, full-resolution image otherwise.
    @ViewBuilder
    private func mediaContent(for item: MediaIndexItem, isCurrent: Bool) -> some View {
        #if os(tvOS)
        PhotosThumbImage(item: item, library: library, targetSize: 1024, fit: true)
        #else
        if item.kind == .pano360 {
            // 360 media renders on an interactive sphere (drag to look around),
            // not a flat frame — that's the whole point of the category.
            if Self.isPanoVideo(item) {
                // Player-owned transport — no chrome-toggle tap (it would eat
                // the player's control taps); chrome force-reveals instead.
                Pano360VideoView(item: item)
            } else {
                // Look-around uses a PAN recognizer (needs movement), so a
                // stationary tap toggling chrome coexists cleanly.
                Pano360PhotoView(item: item)
                    .simultaneousGesture(TapGesture().onEnded { toggleChrome() })
            }
        } else if Self.isVideo(item) {
            // The AVPlayer/VideoPlayer owns taps + the transport area for a
            // video; our chrome toggle never attaches here (see
            // `revealChromeIfPlayerOwned`).
            PhotosVideoPlayerView(item: item, autoplay: isCurrent)
        } else if item.kind == .live {
            // Press-and-hold plays motion; a quick stationary press is a TAP
            // and toggles the chrome (discriminated inside LivePhotoView so
            // the two gestures never race).
            LivePhotoView(item: item, library: library, isCurrent: isCurrent,
                          onTap: { toggleChrome() })
        } else if item.kind == .raw {
            // RAW: the embedded JPEG preview renders instantly (same pipeline
            // as any still), then the REAL raw data is fetched and developed
            // via CIRAWFilter at viewer size and cross-faded in — the
            // embedded preview is often half-res and not the actual develop.
            // Same zoom container + chrome-toggle tap as plain stills.
            PhotosRAWStillView(item: item, library: library, isCurrent: isCurrent,
                               onSingleTap: { toggleChrome() })
        } else {
            // Still photos get pinch-to-zoom (anchored at the pinch, pan when
            // zoomed, double-tap toggles 1x/2.5x). Zoom resets when the item
            // changes; on iOS the page TabView keeps handling swipes at 1x.
            // The single-tap chrome toggle is plumbed through the zoom
            // container so it always WAITS for double-tap-to-zoom to fail.
            PhotosZoomableView(isCurrent: isCurrent, onSingleTap: { toggleChrome() }) {
                PhotosThumbImage(item: item, library: library, targetSize: 1024, fit: true)
            }
        }
        #endif
    }

    #if os(macOS)
    private var pagedContent: some View {
        Group {
            if let item = currentItem {
                mediaContent(for: item, isCurrent: true)
                    .id(item.id)
            }
        }
    }
    #endif

    private func step(_ delta: Int) {
        let next = index + delta
        if items.indices.contains(next) { index = next }
    }

    // MARK: - Chrome visibility (tap-to-toggle, Photos-style)

    /// Fade + slight slide of ALL viewer chrome at once (~0.2 s).
    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
    }

    /// Video / 360-video items carry no chrome-toggle tap (the player owns
    /// taps), so arriving on one with the chrome hidden would strand the user
    /// — reveal it instead.
    private func revealChromeIfPlayerOwned() {
        guard !chromeVisible, let item = currentItem else { return }
        let playerOwned = Self.isVideo(item)
            || (item.kind == .pano360 && Self.isPanoVideo(item))
        if playerOwned {
            withAnimation(.easeInOut(duration: 0.2)) { chromeVisible = true }
        }
    }

    // MARK: - Delete / Share (viewer-level single-item actions)

    #if !os(tvOS)
    /// Delete the current item from the remote (after the confirmation dialog),
    /// reconcile the index via the host hook, then advance to the next item —
    /// closing the viewer if nothing is left.
    private func deleteCurrent() async {
        guard let item = currentItem, let onDeleteItems else { return }
        let removed = await actions.delete([item]) { deleted in
            onDeleteItems(deleted)
        }
        guard !removed.isEmpty else { return }
        deletedIDs.formUnion(removed)
        let remaining = items
        if remaining.isEmpty {
            onClose()
        } else if index >= remaining.count {
            index = remaining.count - 1
        }
    }

    private func shareCurrent() {
        guard let item = currentItem else { return }
        Task { await actions.share([item]) }
    }
    #endif

    // MARK: - Viewer chrome (one toggleable layer per platform)

    #if !os(tvOS)
    #if os(macOS)
    /// The viewer's ONLY chrome on macOS, all in ONE toggleable layer: a
    /// single continuous glass top bar (✕ · title + position · action row)
    /// plus vertically-centered side chevrons for prev/next. Everything is a
    /// direct control except Rate — never more than one menu, never an
    /// ellipsis (the window toolbar is hidden while the viewer is up). A
    /// click on the media toggles the whole layer.
    @ViewBuilder
    private var chromeLayer: some View {
        ZStack {
            if chromeVisible {
                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                }
                .transition(.opacity.combined(with: .offset(y: -16)))

                HStack {
                    sideChevron(delta: -1, symbol: "chevron.left",
                                helpText: "Previous", enabled: canGoBack)
                    Spacer(minLength: 0)
                    sideChevron(delta: 1, symbol: "chevron.right",
                                helpText: "Next", enabled: canGoForward)
                }
                .padding(.horizontal, 14)
                .transition(.opacity)
            }
        }
    }

    /// One continuous glass strip: ✕ (leading) · title + "n / count"
    /// (center) · Share · Download · Favorite · Rate · Info · Delete
    /// (trailing).
    private var topBar: some View {
        HStack(spacing: 12) {
            chromeButton(action: onClose) {
                Label("Close", systemImage: "xmark")
            }
            .help("Close")

            Spacer(minLength: 8)

            titleView

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                actionButtons
            }
            .buttonStyle(.plain)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    /// Subtle prev/next chevron, vertically centered at the window edge —
    /// part of the chrome layer, so it hides with the rest.
    private func sideChevron(
        delta: Int, symbol: String, helpText: String, enabled: Bool
    ) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .frame(width: 38, height: 38)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
        .help(helpText)
    }

    /// Plain-style chrome button with a comfortable hit target. 36pt square
    /// with a title3 glyph — 26pt icons read fine but were fiddly to actually
    /// click (user feedback); the whole square is tappable, not just the glyph.
    private func chromeButton<L: View>(
        action: @escaping () -> Void, @ViewBuilder label: () -> L
    ) -> some View {
        Button(action: action) {
            label()
                .font(.title3.weight(.medium))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    #endif

    #if os(iOS)
    /// Top glass strip: ✕ (leading) · title + "n / count" (center) · quick
    /// favorite + ONE overflow menu (trailing). Keeping the trailing side to
    /// two items guarantees there's never a second "…" next to the
    /// deliberate one (the "two ellipsis menus" feedback). Prev/next stays
    /// in the bottom bar — swipe already navigates on iOS.
    private var topBar: some View {
        HStack(spacing: 14) {
            Button(action: onClose) { Label("Close", systemImage: "xmark") }

            Spacer(minLength: 8)

            titleView

            Spacer(minLength: 8)

            favoriteButton
            moreMenu
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// Bottom glass strip: Share ← prev/next → Delete (Photos-style edges).
    private var bottomBar: some View {
        HStack {
            shareButton
            Spacer()
            HStack(spacing: 44) {
                Button { step(-1) } label: { Label("Previous", systemImage: "chevron.left") }
                    .disabled(!canGoBack)
                Button { step(1) } label: { Label("Next", systemImage: "chevron.right") }
                    .disabled(!canGoForward)
            }
            Spacer()
            deleteButton
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// The single overflow menu on iOS: offline download state, rating, and
    /// the Info panel. The info popover anchors HERE (sheet on iPhone,
    /// popover on iPad) so it points at the bar button that opened it.
    @ViewBuilder
    private var moreMenu: some View {
        if let item = currentItem {
            Menu {
                offlineMenuItems(for: item)
                Button {
                    restorePresenter?.present([item])
                } label: {
                    Label("Restore to Photos", systemImage: "photo.badge.arrow.down")
                }
                ratingMenu(for: item)
                Divider()
                Button { showingInfo = true } label: {
                    Label("Info", systemImage: "info.circle")
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .popover(isPresented: $showingInfo, arrowEdge: .bottom) { infoPanel }
        }
    }

    /// Offline actions as plain menu rows (the toolbar ring lives on macOS;
    /// on iOS live progress shows in the aggregate downloads pill instead).
    @ViewBuilder
    private func offlineMenuItems(for item: MediaIndexItem) -> some View {
        if PhotosOfflineMedia.manager.storedIDs.contains(item.id) {
            Button(role: .destructive) {
                PhotosOfflineMedia.removeDownload(item)
            } label: {
                Label("Remove Download", systemImage: "arrow.down.circle.dotted")
            }
        } else if PhotosOfflineMedia.manager.isDownloadingOrQueued(item.id) {
            Button {
                PhotosOfflineMedia.manager.cancel(id: item.id)
            } label: {
                Label("Cancel Download", systemImage: "xmark.circle")
            }
        } else {
            Button {
                PhotosOfflineMedia.download([item])
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
    }
    #endif

    /// Title pill content: proper horizontal breathing room so the text never
    /// touches the pill's edges, plus a max width with middle truncation for
    /// long filenames.
    @ViewBuilder
    private var titleView: some View {
        if let item = currentItem {
            VStack(spacing: 0) {
                Text(item.fileName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(index + 1) / \(items.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: 360)
        }
    }

    private var shareButton: some View {
        Button(action: shareCurrent) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .disabled(currentItem == nil || actions.isPreparingShare)
        .help("Share this item")
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            confirmingDelete = true
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(currentItem == nil || onDeleteItems == nil)
        .help("Delete this item from the remote")
    }

    /// Quick favorite toggle (heart), shared by both platforms' chrome.
    @ViewBuilder
    private var favoriteButton: some View {
        if let item = currentItem {
            Button {
                userState.setFavorite(!item.favorite, for: item)
            } label: {
                Label(item.favorite ? "Unfavorite" : "Favorite",
                      systemImage: item.favorite ? "heart.fill" : "heart")
            }
            .tint(item.favorite ? .red : nil)
            .help(item.favorite ? "Unfavorite" : "Favorite")
        }
    }

    /// 1–5 star rating picker (the one deliberate menu in the viewer chrome).
    private func ratingMenu(for item: MediaIndexItem) -> some View {
        Menu {
            ForEach(1...5, id: \.self) { star in
                Button {
                    userState.setRating(item.rating == star ? nil : star, for: item)
                } label: {
                    Label(String(repeating: "★", count: star),
                          systemImage: (item.rating ?? 0) >= star ? "star.fill" : "star")
                }
            }
            if item.rating != nil {
                Button("Clear Rating", role: .destructive) {
                    userState.setRating(nil, for: item)
                }
            }
        } label: {
            Label("Rate", systemImage: item.rating != nil ? "star.fill" : "star")
        }
        .menuIndicator(.hidden)
        .help("Rate")
    }

    /// The Info popover/sheet content, shared by both presentations.
    @ViewBuilder
    private var infoPanel: some View {
        if let item = currentItem {
            InfoPanel(item: item) { lat, lon in
                // Tapping the location row jumps the window to the Places
                // map centered here: close the viewer, then post the
                // navigation so the root switches panes + recenters.
                showingInfo = false
                onClose()
                NotificationCenter.default.post(
                    name: .photosNavigateToPlace,
                    object: nil,
                    userInfo: ["latitude": lat, "longitude": lon]
                )
            }
        }
    }

    #if os(macOS)
    /// macOS action row: every action is a direct glass-pill control (plus
    /// the single Rate menu) — Share · Download · Favorite · Rate · Info ·
    /// Delete.
    @ViewBuilder
    private var actionButtons: some View {
        if let item = currentItem {
            shareButton

            // Offline download: arrow.down.circle → ring while downloading →
            // filled state with Remove Download once stored.
            OfflineViewerButton(manager: PhotosOfflineMedia.manager, item: item)

            favoriteButton

            ratingMenu(for: item)

            Button {
                restorePresenter?.present([item])
            } label: {
                Label("Restore to Photos", systemImage: "photo.badge.arrow.down")
            }
            .help("Restore to Photos")

            Button { showingInfo.toggle() } label: {
                Label("Info", systemImage: "info.circle")
            }
            .help("Info")
            .popover(isPresented: $showingInfo, arrowEdge: .bottom) {
                infoPanel
            }

            deleteButton
        }
    }
    #endif
    #endif
}

// MARK: - Viewer delete/share support (confirmation + error + iOS share sheet)

#if !os(tvOS)
/// Bundles the delete confirmation dialog, the action-error alert, and the
/// iOS share sheet for the full-screen viewer, mirroring the grid's
/// `SelectionSupportModifier` UX so single-item and multi-select flows match.
private struct ViewerDeleteShareSupport: ViewModifier {
    @ObservedObject var actions: PhotosSelectionActions
    @Binding var confirmingDelete: Bool
    let onConfirmDelete: () async -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Delete this item from the remote?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    Task { await onConfirmDelete() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently removes the file from your remote. This can't be undone.")
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { actions.errorMessage != nil },
                    set: { if !$0 { actions.errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { actions.errorMessage = nil }
            } message: {
                Text(actions.errorMessage ?? "")
            }
            #if os(iOS)
            .sheet(isPresented: $actions.showingShareSheet) {
                PhotosShareSheet(items: actions.shareURLs)
            }
            #endif
    }
}
#endif

#if os(macOS)
// MARK: - Arrow-key navigation (macOS)

/// Zero-size NSView that captures ←/→/Esc key presses for the viewer so
/// prev/next and close work from the keyboard even while the tap-toggled
/// chrome (and its ✕ button) is hidden.
private struct ArrowKeyCatcher: NSViewRepresentable {
    let onPrev: () -> Void
    let onNext: () -> Void
    let onClose: () -> Void

    func makeNSView(context: Context) -> KeyView {
        let v = KeyView()
        v.onPrev = onPrev
        v.onNext = onNext
        v.onClose = onClose
        return v
    }

    func updateNSView(_ nsView: KeyView, context: Context) {
        nsView.onPrev = onPrev
        nsView.onNext = onNext
        nsView.onClose = onClose
    }

    final class KeyView: NSView {
        var onPrev: (() -> Void)?
        var onNext: (() -> Void)?
        var onClose: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 123: onPrev?()   // left arrow
            case 124: onNext?()   // right arrow
            case 53:  onClose?()  // escape
            default: super.keyDown(with: event)
            }
        }
    }
}
#endif

// MARK: - Live Photo (still + press-and-hold motion)

#if !os(tvOS)
/// A Live Photo: shows the STILL by default and plays the paired motion `.mov`
/// while pressed (press-and-hold), returning to the still on release — matching
/// the Photos gesture. If the sibling movie can't be found/played, it just
/// keeps showing the still.
private struct LivePhotoView: View {
    let item: MediaIndexItem
    let library: any PhotosLibraryDataSource
    let isCurrent: Bool
    /// Fired on a quick, stationary press (a TAP, not the press-and-hold Live
    /// gesture) — the viewer toggles its chrome with it. Discriminated by
    /// press duration inside the existing DragGesture rather than a competing
    /// TapGesture, so hold-and-release never also toggles the chrome.
    var onTap: (() -> Void)? = nil

    @State private var playingMotion = false
    /// When the current press began (tap vs hold discrimination).
    @State private var pressStart: Date?
    /// The still stays fully opaque until the motion player reports its first
    /// frame is ready; only then do we cross-fade to the motion. If the motion
    /// fails (missing/renamed sibling, 404), this never flips and the still
    /// stays up — never a black screen.
    @State private var motionReady = false
    /// Index into `motionCandidates` we're currently trying. On failure we
    /// advance to the next case-variant before giving up.
    @State private var candidateIndex = 0
    /// The LIVE badge's play: one play-through WITH sound, then back to the
    /// still. Press-and-hold is easy to miss (and awkward with a mouse), so
    /// the badge is the discoverable way to see the motion.
    @State private var playingOnce = false
    /// The motion as a regular video, with transport controls.
    @State private var showingMotionVideo = false
    /// Whether the sibling movie is really this photo's Live motion (see
    /// `verifyMotion`). nil while checking; the badge and the press-and-hold
    /// only appear once it's true.
    @State private var motionVerified: Bool?

    /// Sibling movie paths to try, in order: exact-case `.mov`, then `.MOV`
    /// (backends/rclone can be case-sensitive, and Apple exports frequently use
    /// uppercase `.MOV`). The scanner pairs the still with a sibling `.mov` at
    /// classify time, but the motion path isn't persisted on the item, so we
    /// reconstruct it from the still's stem and probe the case variants.
    private var motionCandidates: [String] {
        let ns = item.path as NSString
        let base = ns.deletingPathExtension
        guard base != item.path else { return [] }
        return [base + ".mov", base + ".MOV"]
    }

    private func motionItem(at index: Int) -> MediaIndexItem? {
        guard motionCandidates.indices.contains(index) else { return nil }
        return MediaIndexItem(
            id: item.id + "#motion\(index)",
            remote: item.remote,
            path: motionCandidates[index],
            kind: .video,
            size: item.size,
            captureDate: item.captureDate
        )
    }

    var body: some View {
        PhotosThumbImage(item: item, library: library, targetSize: 1024, fit: true)
            .opacity(playingMotion && motionReady ? 0 : 1)
            // The motion is laid over the STILL, so it occupies exactly the
            // still's frame: the view never grows to the player's own layout
            // (which shoved the corner badge to the far left while playing),
            // and the chrome-less player FILLS that frame (aspect-fill,
            // clipped) the way Photos does — a Live Photo's movie is often a
            // slightly different shape than the still, and fitting it
            // letterboxed the motion so it looked zoomed out.
            .overlay {
                if playingMotion, motionVerified == true, let motion = motionItem(at: candidateIndex) {
                    // Reuse the streaming player; loop while held, no chrome.
                    // The placeholder is suppressed so a failed candidate
                    // reveals the still, not a black error card; `onReady`
                    // cross-fades off the still.
                    PhotosVideoPlayerView(
                        item: motion,
                        autoplay: true,
                        showsControls: false,
                        showsUnavailablePlaceholder: false,
                        onReady: { motionReady = true },
                        onFailed: { stopMotion() },
                        // Badge play: once, with sound, then back to the still.
                        onPlayedToEnd: playingOnce ? { stopMotion() } : nil
                    )
                    .id("\(candidateIndex)-\(playingOnce)")
                }
            }
            .clipped()
            .contentShape(Rectangle())
            // Press-and-hold: motion plays while the finger/mouse is down. A
            // quick stationary press is a TAP → `onTap` (chrome toggle).
            // Motion only shows after the player reports readiness, so the
            // sub-250 ms tap never visibly blips the motion.
            .sheet(isPresented: $showingMotionVideo) {
                LivePhotoMotionSheet(candidates: motionItem(at: candidateIndex).map { [$0] } ?? [])
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if pressStart == nil { pressStart = Date() }
                        if isCurrent && !playingMotion && motionVerified == true {
                            motionReady = false
                            playingMotion = true
                        }
                    }
                    .onEnded { value in
                        if let start = pressStart,
                           Date().timeIntervalSince(start) < 0.25,
                           abs(value.translation.width) < 8,
                           abs(value.translation.height) < 8 {
                            onTap?()
                        }
                        pressStart = nil
                        stopMotion()
                    }
            )
            // "LIVE" badge in the still's corner, like Photos — shown only once
            // the movie is confirmed to be THIS photo's motion. Overlaid AFTER
            // the press gesture so a tap on the badge never also reaches it
            // (which would toggle the chrome and cancel the play it started).
            .overlay(alignment: .topLeading) {
                if motionVerified == true {
                    liveBadge
                        .padding(12)
                }
            }
            .onChange(of: isCurrent) { _, current in
                if !current { stopMotion() }
            }
            .task(id: item.id) { await verifyMotion() }
    }

    /// Confirm the sibling movie really is this photo's Live motion before
    /// offering it. The library pairs a still with any same-named `.mov` in
    /// its folder, and two unrelated files can share a name (a photo and a
    /// separate video, e.g. from another device on the same day) — that
    /// played an unrelated video as the "Live" motion. A Live Photo movie
    /// carries Apple's content identifier in its QuickTime metadata; an
    /// ordinary video doesn't.
    private func verifyMotion() async {
        motionVerified = nil
        for index in motionCandidates.indices {
            guard let candidate = motionItem(at: index) else { continue }
            switch await PhotosVideoPlayerView.liveMotionCheck(for: candidate) {
            case .some(true):
                candidateIndex = index
                motionVerified = true
                return
            case .some(false):
                motionVerified = false
                return
            case .none:
                continue  // this case variant isn't there; try the next
            }
        }
        motionVerified = false
    }

    private var liveBadge: some View {
        Menu {
            Button {
                playOnce()
            } label: {
                Label("Play Live Photo", systemImage: "play.fill")
            }
            Button {
                stopMotion()
                showingMotionVideo = true
            } label: {
                Label("Open Live Photo Video", systemImage: "play.rectangle")
            }
        } label: {
            Label("LIVE", systemImage: playingOnce ? "livephoto.play" : "livephoto")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(0.4), in: Capsule())
                .foregroundStyle(.white)
        } primaryAction: {
            if playingOnce { stopMotion() } else { playOnce() }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Play the Live Photo · more options in the menu")
        .accessibilityLabel("Live Photo")
        .accessibilityHint("Plays the Live Photo's motion with sound")
    }

    private func playOnce() {
        guard isCurrent, motionVerified == true else { return }
        motionReady = false
        playingOnce = true
        playingMotion = true
    }

    private func stopMotion() {
        playingOnce = false
        playingMotion = false
        motionReady = false
    }
}

/// A Live Photo's motion as an ordinary video with transport controls.
private struct LivePhotoMotionSheet: View {
    /// Case variants of the motion file (`.mov` / `.MOV`), tried in order.
    let candidates: [MediaIndexItem]
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Live Photo Video", systemImage: "livephoto")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding()
            if candidates.indices.contains(index) {
                PhotosVideoPlayerView(
                    item: candidates[index],
                    autoplay: true,
                    showsControls: true,
                    onFailed: {
                        if index + 1 < candidates.count { index += 1 }
                    }
                )
                .id(index)
            } else {
                ContentUnavailableView("No Live Photo Video", systemImage: "livephoto.slash")
            }
        }
        .background(Color.black.opacity(0.001))
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 720, minHeight: 420, idealHeight: 560)
        #endif
    }
}
#endif

// MARK: - Info panel (on-demand metadata, full EXIF like Get Info)

/// Rich metadata popover from the ⓘ button — mirrors the remote-files
/// "Get Info" view (FileInfoView): the index basics plus full EXIF pulled
/// on-demand from the image bytes (camera make/model, lens, exposure, ISO,
/// aperture, focal length, dimensions, GPS). Image bytes come over the same
/// RC HTTPS listener the thumbnails use; we range-fetch a prefix (EXIF lives
/// in the header) rather than the whole file.
private struct InfoPanel: View {
    let item: MediaIndexItem
    /// Tapping the location row calls this with the coordinate so the host can
    /// jump to the Places map. nil = location row is shown but not tappable.
    var onNavigateToPlace: ((Double, Double) -> Void)?

    @State private var exif: [PhotosExifRow] = []
    @State private var loadingExif = false
    #if !os(tvOS)
    /// Deep VIDEO metadata (codec/fps/bitrate/camera/created), streamed in by
    /// `PhotosVideoInfoLoader` for video-backed items.
    @State private var videoRows: [PhotosExifRow] = []
    @State private var loadingVideoInfo = false
    #endif
    /// Coordinate discovered from deep metadata (image EXIF, or the QuickTime
    /// ISO6709 location for videos) when the index row didn't carry GPS.
    @State private var exifCoordinate: (lat: Double, lon: Double)?

    private var isImage: Bool {
        switch item.kind {
        case .photo, .live, .raw, .screenshot, .panorama: return true
        case .pano360:
            // 360 STILLS read image EXIF; 360 VIDEO (.insv/.mp4) can't — it
            // goes through the video metadata path instead.
            return !wantsVideoInfo
        case .video: return false
        }
    }

    /// Video-backed items (videos, Live Photo motion, 360 video) get the
    /// AVURLAsset metadata pass.
    private var wantsVideoInfo: Bool {
        #if os(tvOS)
        return false
        #else
        return PhotosVideoInfoLoader.providesVideoInfo(for: item)
        #endif
    }

    /// Best coordinate we have: the indexed GPS, else what EXIF parsing found.
    private var coordinate: (lat: Double, lon: Double)? {
        if let lat = item.latitude, let lon = item.longitude { return (lat, lon) }
        return exifCoordinate
    }

    /// Pixel dimensions to display. For RAW the true sensor size discovered
    /// by the viewer's full develop wins over the indexed dimensions (the
    /// index often carries the embedded preview's size instead).
    private var displayDimensions: (width: Int, height: Int)? {
        #if !os(tvOS)
        if item.kind == .raw,
           let native = PhotosRAWLoader.nativeSize(forItemID: item.id) {
            return (Int(native.width), Int(native.height))
        }
        #endif
        if let w = item.width, let h = item.height { return (w, h) }
        return nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Label(item.kind.displayName, systemImage: item.kind.symbolName)
                    .font(.headline)

                if let date = item.captureDate {
                    infoRow("Captured", date.formatted(date: .abbreviated, time: .shortened))
                }
                if let dims = displayDimensions {
                    infoRow("Dimensions", "\(dims.width) × \(dims.height)")
                }
                infoRow("Size", ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                if let duration = item.formattedDuration {
                    infoRow("Duration", duration)
                }
                if let rating = item.rating {
                    infoRow("Rating", String(repeating: "★", count: rating))
                }
                if item.favorite {
                    infoRow("Favorite", "Yes")
                }

                if let coordinate {
                    Divider()
                    locationRow(lat: coordinate.lat, lon: coordinate.lon)
                }

                #if !os(tvOS)
                videoSection
                #endif

                if !exif.isEmpty {
                    Divider()
                    Text("Camera & EXIF")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(exif) { row in
                        infoRow(row.key, row.value)
                    }
                } else if loadingExif && isImage {
                    Divider()
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading EXIF…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 2) {
                    Text("Remote Path")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("\(item.remote):\(item.path)")
                        .font(.caption.monospaced())
                        #if !os(tvOS)
                        .textSelection(.enabled)
                        #endif
                        .lineLimit(3)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 0)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 340)
        // Taller panel so metadata is readable with far less scrolling — grow to
        // most of the window height instead of the previous cramped 460 cap.
        .frame(minHeight: 520)
        .frame(maxHeight: 760)
        #if !os(tvOS)
        .task(id: item.id) {
            // Reset — the panel can stay open while the viewer steps items,
            // so a re-keyed task must not show the previous item's metadata.
            exif = []
            videoRows = []
            exifCoordinate = nil

            if isImage {
                loadingExif = true
                let loaded = await PhotosExifLoader.loadDetailed(remote: item.remote, path: item.path)
                loadingExif = false
                guard !Task.isCancelled else { return }
                exif = loaded.rows
                if item.latitude == nil || item.longitude == nil {
                    exifCoordinate = loaded.coordinate
                }
            }
            if wantsVideoInfo {
                await loadVideoInfo()
            }
        }
        #endif
    }

    #if !os(tvOS)
    /// Deep video metadata section. Rows stream in as the async asset loads
    /// resolve (transport basics first, then container metadata); until the
    /// first batch lands a lightweight redacted placeholder holds the space —
    /// the panel never blocks on the network.
    @ViewBuilder
    private var videoSection: some View {
        if !videoRows.isEmpty || (loadingVideoInfo && wantsVideoInfo) {
            Divider()
            Text(item.kind == .live ? "Live Motion" : "Video")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if videoRows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    infoRow("Codec", "HEVC / AAC")
                    infoRow("Frame Rate", "30 fps")
                    infoRow("Bitrate", "12.0 Mbps")
                }
                .redacted(reason: .placeholder)
            } else {
                ForEach(videoRows) { row in
                    infoRow(row.key, row.value)
                }
            }
        }
    }

    private func loadVideoInfo() async {
        loadingVideoInfo = true
        defer { loadingVideoInfo = false }
        for await details in PhotosVideoInfoLoader.details(for: item) {
            guard !Task.isCancelled else { return }
            videoRows = details.rows
            // QuickTime ISO6709 GPS feeds the SAME tappable Location row as
            // photo EXIF — index wins, then image EXIF, then this.
            if item.latitude == nil || item.longitude == nil,
               exifCoordinate == nil,
               let coordinate = details.coordinate {
                exifCoordinate = coordinate
            }
        }
    }
    #endif

    /// Latitude/longitude row. Tappable when `onNavigateToPlace` is wired —
    /// styled as an actionable "show on map" affordance.
    @ViewBuilder
    private func locationRow(lat: Double, lon: Double) -> some View {
        let text = String(format: "%.5f, %.5f", lat, lon)
        if let onNavigateToPlace {
            Button {
                onNavigateToPlace(lat, lon)
            } label: {
                HStack(alignment: .top) {
                    Label("Location", systemImage: "mappin.and.ellipse")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(text)
                            .font(.subheadline.weight(.medium))
                        Text("Show on Map")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            infoRow("Location", text)
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.trailing)
                #if !os(tvOS)
                .textSelection(.enabled)
                #endif
        }
    }
}

// MARK: - EXIF loader (mirrors FileInfoView's ImageIO extraction)

struct PhotosExifRow: Identifiable {
    let id = UUID()
    let key: String
    let value: String
}

#if !os(tvOS)
/// Fetches an image prefix over the RC HTTPS listener and extracts EXIF via
/// CGImageSource — the same properties FileInfoView reads for its Get-Info
/// panel (dimensions, camera, lens, exposure, ISO, aperture, focal length,
/// GPS). RAW carries this in its embedded metadata too; a 2 MB prefix covers
/// the header for both RAW and JPEG/HEIC.
enum PhotosExifLoader {
    /// EXIF rows plus the parsed GPS coordinate (if any) — the coordinate feeds
    /// the info panel's tappable location row when the index row lacked GPS.
    struct Detailed {
        var rows: [PhotosExifRow]
        var coordinate: (lat: Double, lon: Double)?
    }

    static func load(remote: String, path: String) async -> [PhotosExifRow] {
        await loadDetailed(remote: remote, path: path).rows
    }

    static func loadDetailed(remote: String, path: String) async -> Detailed {
        guard let data = await fetchPrefix(remote: remote, path: path, maxBytes: 2 * 1024 * 1024) else {
            return Detailed(rows: [], coordinate: nil)
        }
        return await Task.detached(priority: .utility) {
            extractDetailed(from: data)
        }.value
    }

    private static func fetchPrefix(remote: String, path: String, maxBytes: Int) async -> Data? {
        // URL + auth via the shared PhotosRCStream helper (PhotosVideoInfo.swift).
        guard let url = PhotosRCStream.url(remote: remote, path: path),
              let auth = PhotosRCStream.authHeader() else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-\(maxBytes - 1)", forHTTPHeaderField: "Range")
        do {
            let (data, response) = try await RCStreamRouting.data(for: request, session: CertificateTrustHelper.sharedTrustingSession)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 206 || http.statusCode == 200 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    nonisolated static func extract(from data: Data) -> [PhotosExifRow] {
        extractDetailed(from: data).rows
    }

    nonisolated static func extractDetailed(from data: Data) -> Detailed {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return Detailed(rows: [], coordinate: nil)
        }
        var rows: [PhotosExifRow] = []
        var coordinate: (lat: Double, lon: Double)?
        func add(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append(PhotosExifRow(key: key, value: value)) }
        }

        if let w = props[kCGImagePropertyPixelWidth as String] as? Int,
           let h = props[kCGImagePropertyPixelHeight as String] as? Int {
            add("Dimensions", "\(w) × \(h)")
        }
        if let colorModel = props[kCGImagePropertyColorModel as String] as? String {
            add("Color Model", colorModel)
        }

        if let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            add("Camera Make", tiff[kCGImagePropertyTIFFMake as String] as? String)
            add("Camera Model", tiff[kCGImagePropertyTIFFModel as String] as? String)
            add("Software", tiff[kCGImagePropertyTIFFSoftware as String] as? String)
        }

        if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            add("Lens", exif[kCGImagePropertyExifLensModel as String] as? String)
            if let exposure = exif[kCGImagePropertyExifExposureTime as String] as? Double {
                add("Exposure", exposure >= 1 ? String(format: "%.1f s", exposure) : "1/\(Int((1/exposure).rounded())) s")
            }
            if let f = exif[kCGImagePropertyExifFNumber as String] as? Double {
                add("Aperture", String(format: "ƒ/%.1f", f))
            }
            if let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first {
                add("ISO", "\(iso)")
            }
            if let focal = exif[kCGImagePropertyExifFocalLength as String] as? Double {
                add("Focal Length", String(format: "%.0f mm", focal))
            }
            if let focal35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int {
                add("35mm Equivalent", "\(focal35) mm")
            }
        }

        if let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           let lat = gps[kCGImagePropertyGPSLatitude as String] as? Double,
           let lon = gps[kCGImagePropertyGPSLongitude as String] as? Double {
            let latRef = gps[kCGImagePropertyGPSLatitudeRef as String] as? String
            let lonRef = gps[kCGImagePropertyGPSLongitudeRef as String] as? String
            let latValue = latRef == "S" ? -lat : lat
            let lonValue = lonRef == "W" ? -lon : lon
            coordinate = (latValue, lonValue)
        }
        return Detailed(rows: rows, coordinate: coordinate)
    }
}
#endif
