//
//  PhotosTimelineView.swift
//  Enter Space
//
//  Phase B flagship: Apple Photos-style timeline over a
//  `PhotosLibraryDataSource`. Year / Month / Day zoom with pinch
//  transitions, sectioned lazy grid, sticky headers, fast scrubber.
//
//  PERFORMANCE MODEL (the whole point):
//  • `sections()` is the only whole-library query — it returns tiny
//    metadata structs (id/title/range/count), even for 100k items.
//  • Item models are paged PER SECTION as sections scroll into view and
//    RELEASED (small LRU) as they scroll away — the view never holds the
//    full library. Section grids render count-driven placeholders before
//    items arrive, so scroll geometry is stable and the scrubber can jump
//    anywhere instantly.
//  • Every items() query is counted and logged (category "PhotosTimeline")
//    so paging honesty is verifiable from the console.
//

import SwiftUI
import Combine
import os.log
#if os(macOS)
import AppKit
#endif

// MARK: - Ordering

/// Timeline ordering. Capture-time is the default (sections bucket by capture
/// date). "Recently Added" is a best-effort re-sort — see the model note.
enum TimelineOrder: String, CaseIterable, Hashable {
    case captureTime
    case recentlyAdded

    var displayName: String {
        switch self {
        case .captureTime: return "Capture Time"
        case .recentlyAdded: return "Recently Added"
        }
    }

    var symbolName: String {
        switch self {
        case .captureTime: return "calendar"
        case .recentlyAdded: return "clock.arrow.circlepath"
        }
    }
}

// MARK: - Paging model

@MainActor
final class PhotosTimelineModel: ObservableObject {
    let library: any PhotosLibraryDataSource

    /// Timeline ordering. Changing it re-sorts already-paged sections' items
    /// where possible.
    ///
    /// LIMITATION: the `PhotosLibraryDataSource` contract only exposes
    /// capture-date section bucketing + `items(inSection:)` ordered by capture
    /// date. It has no added-date section query, so "Recently Added" cannot
    /// re-bucket the whole timeline — the sections stay capture-date buckets.
    /// Within each loaded section we DO have per-item size but not an added/
    /// mtime timestamp on `MediaIndexItem`, so the toggle currently only flags
    /// intent and keeps the existing (capture) order rather than faking a sort.
    /// TODO: the Media Index Core needs to surface an added/mtime value on
    /// `MediaIndexItem` (it exists in the SQLite schema as `items.mtime`) and a
    /// `sections(zoom:filter:order:)` / `items(inSection:filter:order:)`
    /// variant before this can order by add-date for real.
    @Published var order: TimelineOrder = .captureTime

    @Published private(set) var sections: [TimelineSection] = []
    /// Month-granularity sections, used by the Year zoom to lay out its
    /// per-month key-photo grid without loading item arrays.
    @Published private(set) var monthSections: [TimelineSection] = []
    @Published private(set) var zoom: TimelineZoom
    @Published private(set) var loadedItems: [TimelineSection.ID: [MediaIndexItem]] = [:]
    /// Key photo per month section id (Year zoom).
    @Published private(set) var posters: [TimelineSection.ID: MediaIndexItem] = [:]
    @Published private(set) var isLoadingSections = false
    /// The filter whose `sections()` query last COMPLETED. The view compares
    /// it against the live `filter` to distinguish "this filter genuinely has
    /// no items" (show the friendly empty state) from "the query hasn't
    /// settled yet" (show the spinner). Without it, an empty filtered
    /// destination (e.g. 360° with nothing indexed) rendered a bare spinner
    /// forever while scan-driven reloads kept `isLoadingSections` flapping —
    /// the "selecting 360° collapses the UI into a dead-end" bug.
    @Published private(set) var settledFilter: MediaFilter?
    /// Date the user was looking at before a zoom switch / reload; the view
    /// consumes this to restore scroll position.
    @Published var pendingScrollTarget: TimelineSection.ID?

    var filter: MediaFilter {
        didSet { if filter != oldValue { scheduleReload() } }
    }

    /// Apply a DESTINATION switch's filter immediately (sidebar clicks:
    /// Favorites, a media type, an album). The `didSet` debounce exists for
    /// search keystrokes; routing sidebar clicks through it left the grid
    /// showing the PREVIOUS destination's content for the debounce + query
    /// window with zero feedback — part of the "switching tabs doesn't
    /// redraw the content" report.
    func applyFilter(_ newFilter: MediaFilter) {
        guard newFilter != filter else { return }
        filter = newFilter          // didSet schedules a debounced reload…
        reloadTask?.cancel()        // …replace it with an immediate one.
        reloadTask = Task { [weak self] in
            await self?.reload(anchor: nil)
        }
    }

    // Instrumentation — see file header. (`os.Logger` spelled explicitly:
    // EnterSpaceShared/Logger.swift shadows the name in this module.)
    private static let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "PhotosTimeline")
    private(set) var itemQueryCount = 0
    private var residentPeak = 0

    private var visibleSectionIDs: Set<TimelineSection.ID> = []
    private var lru: [TimelineSection.ID] = []
    private var loadTasks: [TimelineSection.ID: Task<Void, Never>] = [:]
    private var posterTasks: [TimelineSection.ID: Task<Void, Never>] = [:]
    private var reloadTask: Task<Void, Never>?
    /// Sections kept resident beyond the visible set (scroll-back buffer).
    private let maxResidentSections = 24

    init(library: any PhotosLibraryDataSource,
         zoom: TimelineZoom = .day,
         filter: MediaFilter = .all) {
        self.library = library
        self.zoom = zoom
        self.filter = filter
    }

    // MARK: Loading

    func initialLoad() async {
        guard sections.isEmpty else { return }
        await reload(anchor: nil)
    }

    private func scheduleReload(anchor: Date? = nil) {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            // Debounce rapid filter changes (search typing).
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.reload(anchor: anchor)
        }
    }

    func reload(anchor: Date?) async {
        isLoadingSections = true
        defer { isLoadingSections = false }
        // Drop paged state — section ids change with zoom/filter.
        loadTasks.values.forEach { $0.cancel() }
        loadTasks.removeAll()
        posterTasks.values.forEach { $0.cancel() }
        posterTasks.removeAll()
        loadedItems.removeAll()
        posters.removeAll()
        lru.removeAll()
        visibleSectionIDs.removeAll()

        // Capture the filter this reload answers for. If it changes mid-query
        // the debounced `scheduleReload` runs again — `settledFilter` stays on
        // THIS value so the view keeps showing the spinner (not a premature
        // empty state) until the newer filter's query lands.
        let requestFilter = filter
        let newSections = await library.sections(zoom: zoom, filter: requestFilter)
        if zoom == .year {
            monthSections = await library.sections(zoom: .month, filter: requestFilter)
        } else {
            monthSections = []
        }
        sections = newSections
        settledFilter = requestFilter
        Self.log.info("sections reloaded: zoom=\(LogRedaction.text(self.zoom.rawValue), privacy: .public) count=\(newSections.count) filter=\(LogRedaction.text(String(describing: self.filter)), privacy: .public)")

        if let anchor {
            pendingScrollTarget = section(containing: anchor)?.id
        } else {
            // The store returns sections newest-first (capture_ts DESC), so the
            // newest section is `.first`. Land there — the grid opens at the
            // top on the most recent media, like Photos (was `.last`, which is
            // the OLDEST section — the "opens on oldest" bug).
            pendingScrollTarget = newSections.first?.id
        }
    }

    /// LIVE refresh while a scan/remote pull is landing items — the gentle
    /// sibling of `reload(anchor:)` for the host's `liveReloadToken` bumps.
    ///
    /// The coordinator polls the index twice a second during a scan and bumps
    /// the token on every growth tick. Routing those bumps through the full
    /// `reload` made scrolling during (or right after starting) a scan feel
    /// broken, three ways at once:
    ///  • it dropped EVERY paged section (`loadedItems.removeAll()`), so all
    ///    visible cells re-popped placeholders and re-queried at up to 2 Hz;
    ///  • it set `pendingScrollTarget`, yanking the scroll position back to
    ///    the anchor on every tick while the user was mid-fling;
    ///  • each bump issued the whole-library sections query immediately, with
    ///    no coalescing, contending with paging queries on the store actor.
    /// This variant debounces, diffs, preserves paged items for sections whose
    /// id + count are unchanged, re-pages only CHANGED sections still on
    /// screen, and never touches the scroll position (except the first items
    /// of a previously empty timeline).
    func liveReload() {
        reloadTask?.cancel()
        // At most one live reload per `liveReloadMinInterval`. The coordinator
        // bumps the token twice a second for the whole scan, and a trailing
        // 350 ms debounce therefore fired a whole-library sections query, a
        // fresh `sections` array (thousands of elements to diff) and a re-page
        // of every changed on-screen section roughly every 0.5 s — all while
        // the user is scrolling. Throttle instead of debounce.
        let wait = max(0.35, Self.liveReloadMinInterval - Date().timeIntervalSince(lastLiveReload))
        reloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.lastLiveReload = Date()
            await self?.applyLiveReload()
        }
    }

    private static let liveReloadMinInterval: TimeInterval = 2.5
    private var lastLiveReload = Date.distantPast

    private func applyLiveReload() async {
        let requestFilter = filter
        let requestZoom = zoom
        let newSections = await library.sections(zoom: requestZoom, filter: requestFilter)
        guard filter == requestFilter, zoom == requestZoom, !Task.isCancelled else { return }
        var newMonths: [TimelineSection] = []
        if requestZoom == .year {
            newMonths = await library.sections(zoom: .month, filter: requestFilter)
            guard filter == requestFilter, zoom == requestZoom, !Task.isCancelled else { return }
        }

        let wasEmpty = sections.isEmpty
        let oldCounts = Dictionary(
            sections.map { ($0.id, $0.itemCount) },
            uniquingKeysWith: { first, _ in first }
        )
        var preserved: [TimelineSection.ID: [MediaIndexItem]] = [:]
        for section in newSections where oldCounts[section.id] == section.itemCount {
            preserved[section.id] = loadedItems[section.id]
        }
        // In-flight page loads for changed/removed sections may deliver a
        // pre-growth item set — cancel them; visible ones re-kick below.
        for (id, task) in loadTasks where preserved[id] == nil {
            task.cancel()
            loadTasks[id] = nil
        }
        loadedItems = preserved
        lru = lru.filter { preserved[$0] != nil }
        sections = newSections
        if requestZoom == .year { monthSections = newMonths }
        settledFilter = requestFilter

        // LazyVStack does NOT refire onAppear for rows that are already
        // materialized, so sections that changed while on screen must be
        // re-paged explicitly or they'd show placeholders until scrolled
        // away and back.
        for section in newSections
        where visibleSectionIDs.contains(section.id) && preserved[section.id] == nil {
            touchLRU(section.id)
            startItemLoad(section)
        }

        // Never move the user's scroll position mid-scan; only a previously
        // EMPTY timeline lands on its newest section as items first appear.
        if wasEmpty { pendingScrollTarget = newSections.first?.id }
    }

    func setZoom(_ newZoom: TimelineZoom, anchor: Date?) {
        guard newZoom != zoom else { return }
        zoom = newZoom
        Task { await reload(anchor: anchor) }
    }

    func section(containing date: Date) -> TimelineSection? {
        // Sections are newest-first. Prefer the section whose range actually
        // contains the date; else the newest section at/after it; else the
        // newest section overall.
        sections.first(where: { $0.dateRange.contains(date) })
            ?? sections.last(where: { $0.dateRange.lowerBound <= date })
            ?? sections.first
    }

    /// Date anchor representing the user's current position: the earliest
    /// visible section's start.
    var visibleAnchorDate: Date? {
        sections
            .filter { visibleSectionIDs.contains($0.id) }
            .map(\.dateRange.lowerBound)
            .min()
    }

    // MARK: Section paging

    func sectionAppeared(_ section: TimelineSection) {
        visibleSectionIDs.insert(section.id)
        touchLRU(section.id)
        startItemLoad(section)
    }

    /// Kick the paged items query for one section (no-op when already loaded
    /// or in flight). Shared by `sectionAppeared` and the live-reload repage.
    private func startItemLoad(_ section: TimelineSection) {
        guard loadedItems[section.id] == nil, loadTasks[section.id] == nil else { return }
        let filter = self.filter
        loadTasks[section.id] = Task { [weak self] in
            guard let self else { return }
            let items = await self.library.items(inSection: section, filter: filter)
            guard !Task.isCancelled else { return }
            self.loadTasks[section.id] = nil
            // Zoom/filter changed while in flight → stale, drop.
            guard self.filter == filter, self.sections.contains(where: { $0.id == section.id }) else { return }
            self.loadedItems[section.id] = items
            self.recordItemQuery(section: section, loaded: items.count)
            self.evictIfNeeded()
        }
    }

    func sectionDisappeared(_ section: TimelineSection) {
        visibleSectionIDs.remove(section.id)
        evictIfNeeded()
    }

    private func touchLRU(_ id: TimelineSection.ID) {
        if let i = lru.firstIndex(of: id) { lru.remove(at: i) }
        lru.append(id)
    }

    private func evictIfNeeded() {
        guard loadedItems.count > maxResidentSections else { return }
        for id in lru where !visibleSectionIDs.contains(id) {
            loadedItems.removeValue(forKey: id)
            loadTasks[id]?.cancel()
            loadTasks[id] = nil
            lru.removeAll { $0 == id }
            if loadedItems.count <= maxResidentSections { break }
        }
    }

    private func recordItemQuery(section: TimelineSection, loaded: Int) {
        itemQueryCount += 1
        let resident = loadedItems.values.reduce(0) { $0 + $1.count }
        residentPeak = max(residentPeak, resident)
        Self.log.debug("items query #\(self.itemQueryCount): section=\(LogRedaction.text(section.id), privacy: .public) items=\(loaded) residentSections=\(self.loadedItems.count) residentItems=\(resident) peak=\(self.residentPeak)")
        #if DEBUG
        print("📸 PhotosTimeline items query #\(itemQueryCount): section=\(section.id) items=\(loaded) residentSections=\(loadedItems.count) residentItems=\(resident) peakResidentItems=\(residentPeak)")
        #endif
    }

    // MARK: Full ordered list (viewer paging)

    /// The FULL ordered item list of the current filtered timeline, flattened
    /// across every section/day in section order. The viewer holds this so
    /// prev/next steps across section and day boundaries, not just within one
    /// loaded section. Uses already-paged sections where possible and queries
    /// the rest; the query cost is a one-time open, not per-scroll.
    func allItems() async -> [MediaIndexItem] {
        let filter = self.filter
        var out: [MediaIndexItem] = []
        for section in sections {
            if let loaded = loadedItems[section.id] {
                out.append(contentsOf: loaded)
            } else {
                let items = await library.items(inSection: section, filter: filter)
                // Filter/zoom may have changed mid-walk — bail to avoid mixing.
                guard self.filter == filter else { return out }
                out.append(contentsOf: items)
            }
        }
        return out
    }

    // MARK: Year-zoom posters

    func posterNeeded(for monthSection: TimelineSection) {
        guard posters[monthSection.id] == nil, posterTasks[monthSection.id] == nil else { return }
        let filter = self.filter
        posterTasks[monthSection.id] = Task { [weak self] in
            guard let self else { return }
            // MERGE NOTE: the mock has no LIMIT-1 API, so this loads the
            // month and keeps only the first item. The real
            // MediaIndexQuerying should add `keyItem(inSection:)` (SQL
            // LIMIT 1) and this becomes a single-row query.
            let items = await self.library.items(inSection: monthSection, filter: filter)
            guard !Task.isCancelled, self.filter == filter else { return }
            self.posterTasks[monthSection.id] = nil
            self.posters[monthSection.id] = items.first
        }
    }
}

// MARK: - Timeline view

/// Observable holder for the live scroll fraction (see `PhotosTimelineView.scrollBox`).
final class ScrollFractionBox: ObservableObject {
    @Published var value: CGFloat = 0
}

struct PhotosTimelineView: View {
    @ObservedObject var model: PhotosTimelineModel
    @ObservedObject var userState: PhotosUserStateStore
    /// Full-screen open hook — see PhotosItemViewer.swift.
    var onOpenItem: ((MediaIndexItem) -> Void)?
    /// Fires true when the built-in inline viewer opens, false when it closes.
    /// The host uses this to collapse/restore the sidebar.
    var onViewerActiveChanged: ((Bool) -> Void)?
    /// Hide the built-in zoom picker (e.g. when a host provides its own).
    var showsZoomPicker: Bool = true
    #if !os(tvOS)
    /// Shared multi-select model. nil = selection disabled (no toolbar,
    /// plain-tap opens as before).
    var selection: PhotosSelectionModel?
    /// Host callback to delete the given items from their remotes + index.
    var onDeleteItems: (([MediaIndexItem]) -> Void)?
    #endif

    /// Base column count at Day zoom; pinch adjusts it. Month zoom derives
    /// a denser count, Year zoom uses a fixed month grid.
    @State private var dayColumns: Int = PhotosTimelineView.defaultDayColumns
    @GestureState private var pinchScale: CGFloat = 1
    @State private var viewerContext: PhotosViewerContext?
    /// Root-level viewer (single source of truth), when hosted inside
    /// `PhotosLibraryRootView`. When present, opens route here so the
    /// presentation never disturbs an enclosing NavigationStack path (the
    /// tap-in-album-pops-back bug). `nil` in standalone/preview → local viewer.
    @Environment(\.photosViewerCoordinator) private var viewerCoordinator
    #if !os(tvOS)
    /// Root-provided album editing (store + offered titles). nil = unavailable.
    @Environment(\.photosAlbumEditContext) private var albumEditContext
    #endif
    @State private var promptingNewAlbum = false
    @State private var newAlbumTitle = ""
    /// Sidecar albums the current selection belongs to, so the menu can offer
    /// "Remove from …" for exactly those. Refreshed when the selection changes.
    @State private var albumTitlesInSelection: [String] = []
    /// Every sidecar album in the library, for "Add to Album".
    @State private var offeredAlbumTitles: [String] = []
    @State private var scrubbing = false
    /// The grid's scroll position (0 = top/newest), driving the fast
    /// scrubber's thumb. 0 matches how the grid opens — `reload` targets the
    /// newest section — so the thumb starts where the content actually is.
    /// Live scroll position for the fast scrubber. A reference-type box the
    /// parent never READS in `body`: a plain `@State CGFloat` here changed on
    /// every scroll frame and re-evaluated this whole view (ForEach over every
    /// section, the selection support, the zoom toolbar) 60–120×/s. Only the
    /// scrubber observes it now.
    @State private var scrollBox = ScrollFractionBox()
    /// Guards the pending-scroll retry loop so overlapping target changes don't
    /// spawn competing scrollers.
    @State private var scrollRetryTask: Task<Void, Never>?
    #if !os(tvOS)
    @StateObject private var actions = PhotosSelectionActions()
    @State private var confirmingDelete = false
    #if !os(tvOS)
    @Environment(\.photosRestorePresenter) private var restorePresenter
    #endif
    #endif

    static var defaultDayColumns: Int {
        #if os(macOS)
        return 6
        #elseif os(tvOS)
        return 6
        #else
        return 4
        #endif
    }

    private var columns: Int {
        switch model.zoom {
        case .day: return dayColumns
        case .month: return min(dayColumns * 2, 12)
        case .year: return 1 // year rows lay out their own month grid
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .trailing) {
                ScrollViewReader { proxy in
                    ScrollView {
                        sweepSelectable(LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            ForEach(model.sections) { section in
                                Section {
                                    sectionBody(section, width: geo.size.width)
                                        .onAppear { model.sectionAppeared(section) }
                                        .onDisappear { model.sectionDisappeared(section) }
                                } header: {
                                    sectionHeader(section)
                                }
                                .id(section.id)
                            }
                        })
                        .scaleEffect(liveScale, anchor: .center)
                        .animation(.interactiveSpring, value: liveScale)
                    }
                    #if !os(tvOS)
                    // The custom fast scrubber IS this grid's scroll indicator;
                    // leaving the system bar up next to it rendered two thumbs
                    // side by side (the "why are there 2 scroll bar thumbs?!"
                    // feedback). tvOS has no scrubber and keeps the default.
                    // `.never` + AppKit introspection: the SwiftUI modifier is
                    // advisory on macOS (the overlay scroller still appeared)
                    // — the NSScrollView's scroller is removed outright.
                    .scrollIndicators(.never)
                    #endif
                    #if os(macOS)
                    .background(ScrollerSuppressor())
                    #endif
                    #if !os(tvOS)
                    // Feed the grid's real scroll position to the fast
                    // scrubber so its thumb reflects where the grid actually
                    // is. Suppressed mid-drag: the drag owns the thumb then,
                    // and the scroll it causes would fight the finger.
                    .onScrollGeometryChange(for: CGFloat.self) { geo in
                        let span = geo.contentSize.height - geo.containerSize.height
                        guard span > 0 else { return 0 }
                        let offset = geo.contentOffset.y + geo.contentInsets.top
                        return min(max(offset / span, 0), 1)
                    } action: { _, newValue in
                        guard !scrubbing else { return }
                        scrollBox.value = newValue
                    }
                    #endif
                    // Scroll to a pending target reliably. The target is set by
                    // `reload` (newest section on open, or a zoom/scrub anchor)
                    // BEFORE the LazyVStack has materialized the sections, so a
                    // single `scrollTo` races the layout and silently no-ops —
                    // that was the "opens on the oldest media" bug. We drive the
                    // scroll from a retry loop keyed on the target id: it waits
                    // until the section actually exists in `model.sections`,
                    // scrolls, and only then clears the target.
                    .onChange(of: model.pendingScrollTarget) { _, target in
                        guard target != nil else { return }
                        scrollToPendingTarget(proxy)
                    }
                    .onChange(of: sectionsFingerprint) { _, _ in
                        // Sections often land after the target was set — retry.
                        if model.pendingScrollTarget != nil {
                            scrollToPendingTarget(proxy)
                        }
                    }
                }
                #if !os(tvOS)
                PhotosFastScrubber(
                    sections: model.sections,
                    scrollBox: scrollBox,
                    isScrubbing: $scrubbing
                ) { section in
                    model.pendingScrollTarget = section.id
                }
                .padding(.trailing, 2)
                #endif
            }
        }
        #if !os(tvOS)
        .simultaneousGesture(magnification)
        .alert("New Album", isPresented: $promptingNewAlbum) {
            TextField("Album Name", text: $newAlbumTitle)
            Button("Create") {
                let title = newAlbumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                newAlbumTitle = ""
                guard !title.isEmpty else { return }
                runAlbumEdit(.add(title: title))
            }
            Button("Cancel", role: .cancel) { newAlbumTitle = "" }
        } message: {
            Text("Add the selection to a new album. This is written to each item's sidecar on the remote, so it survives a rescan.")
        }
        .task(id: selection?.selected ?? []) {
            await refreshAlbumMenuState()
        }
        #endif
        .overlay(alignment: .bottom) {
            if showsZoomPicker { glassZoomToolbar }
        }
        .overlay {
            // Empty-sections handling. Spinner ONLY until the current filter's
            // first sections query settles; after that an empty result shows a
            // friendly filter-aware empty state (which live-updates away when a
            // scan lands matching items — reloads repopulate `sections`).
            // Previously this was `isLoadingSections && sections.isEmpty`,
            // which meant an empty filtered destination (360°, RAW, …) showed
            // either a spinner (re-lit by every live-reload while a scan ran)
            // or NOTHING at all — the perceived dead-end.
            if model.sections.isEmpty {
                if model.settledFilter == model.filter {
                    emptyStateView
                } else {
                    ProgressView().controlSize(.large)
                }
            }
        }
        .overlay(alignment: .top) {
            // A destination/filter switch whose query hasn't settled yet
            // renders the PREVIOUS destination's sections — float a small
            // loading pill over them so the click visibly took (previously
            // there was zero feedback until the new sections landed, which
            // under scan-time store contention read as "the tab didn't
            // redraw").
            if !model.sections.isEmpty, model.settledFilter != model.filter {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading…")
                        .font(.callout.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                #if os(tvOS)
                .background(.thinMaterial, in: Capsule())
                #else
                .glassEffect(.regular, in: .capsule)
                #endif
                .padding(.top, 10)
                .transition(.opacity)
            }
        }
        #if os(iOS)
        .overlay(alignment: .topTrailing) { iosSelectToggle }
        #endif
        .task { await model.initialLoad() }
        // Only host a LOCAL viewer when there's no root coordinator (standalone
        // / preview / tvOS). Inside PhotosLibraryRootView the single root-level
        // viewer owns presentation, so a second host here would double-present.
        .modifier(LocalViewerHost(
            enabled: viewerCoordinator == nil,
            context: $viewerContext,
            library: model.library,
            userState: userState,
            onActiveChanged: onViewerActiveChanged,
            onDeleteItems: deleteHandler
        ))
        .modifier(selectionSupport)
        #if !os(tvOS)
        .onAppear { installSelectionOrderProvider() }
        #endif
    }

    /// Platform-neutral view of the delete hook (the stored property only
    /// exists on iOS/macOS).
    private var deleteHandler: (([MediaIndexItem]) -> Void)? {
        #if os(tvOS)
        nil
        #else
        onDeleteItems
        #endif
    }

    // MARK: - Empty state

    /// Friendly, filter-aware empty state for a settled-but-empty timeline.
    /// Every filtered destination (Favorites, Photos, Videos, Live, RAW,
    /// Screenshots, Panoramas, 360°, albums, search) resolves here instead of
    /// a blank pane, keeping the surrounding sidebar/toolbar chrome intact.
    /// It disappears on its own when a scan later indexes matching items —
    /// the host's live-reload token re-runs `reload`, which repopulates
    /// `sections`.
    private var emptyStateView: some View {
        let content = emptyStateContent
        return ContentUnavailableView(
            content.title,
            systemImage: content.symbol,
            description: Text(content.message)
        )
    }

    private var emptyStateContent: (title: String, symbol: String, message: String) {
        let filter = model.filter
        if let text = filter.searchText, !text.isEmpty {
            return (String(localized: "No Results"),
                    "magnifyingglass",
                    String(localized: "Nothing in your library matches “\(text)”. Try a different search."))
        }
        if filter.favoritesOnly {
            return (String(localized: "No Favorites Yet"),
                    "heart",
                    String(localized: "Tap the heart on any photo or video and it will show up here."))
        }
        if filter.albumID != nil {
            return (String(localized: "Empty Album"),
                    "rectangle.stack",
                    String(localized: "Items added to this album will appear here."))
        }
        if let kinds = filter.kinds, kinds.count == 1, let kind = kinds.first {
            return (String(localized: "No \(kind.emptyStateNoun) Yet"),
                    kind.symbolName,
                    String(localized: "\(kind.emptyStateNoun) will appear here as scans find them."))
        }
        return (String(localized: "No Photos Yet"),
                "photo.on.rectangle.angled",
                String(localized: "Photos and videos will appear here as your folders are scanned."))
    }

    // MARK: - Pending-scroll delivery

    /// Drive the pending scroll target home. Retries for a short window because
    /// the target is frequently set before the LazyVStack has laid the section
    /// out (a bare `scrollTo` then no-ops), then clears the target once landed.
    /// Cheap stand-in for `model.sections` in `.onChange`: comparing the whole
    /// sections array (thousands of elements, a fresh buffer on every live
    /// reload) cost seconds in field stalls, and the retry only needs to know
    /// that sections LANDED or were replaced.
    private var sectionsFingerprint: [String] {
        [String(model.sections.count), model.sections.first?.id ?? "", model.sections.last?.id ?? ""]
    }

    private func scrollToPendingTarget(_ proxy: ScrollViewProxy) {
        scrollRetryTask?.cancel()
        scrollRetryTask = Task { @MainActor in
            // ~1.5 s of attempts at 60 ms — comfortably covers first layout of
            // even a large section list without spinning if the user scrolls
            // away (each attempt re-reads the live target and bails if cleared).
            for _ in 0..<25 {
                guard let target = model.pendingScrollTarget else { return }
                if model.sections.contains(where: { $0.id == target }) {
                    proxy.scrollTo(target, anchor: .top)
                    // Fire once more next runloop tick — the first scroll can
                    // land mid-materialization and settle a few rows short.
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if model.pendingScrollTarget == target {
                        proxy.scrollTo(target, anchor: .top)
                        model.pendingScrollTarget = nil
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }

    // MARK: - Selection support (iOS/macOS)

    #if !os(tvOS)
    /// Hand the selection model a PULL provider for the ordered snapshot of
    /// every currently-laid-out item (section → grid order). Built only when a
    /// selection operation needs it — never from `body` (see
    /// `PhotosSelectionModel.orderProvider` for the 20 s stall this replaced).
    private func installSelectionOrderProvider() {
        guard let selection else { return }
        let model = self.model
        let userState = self.userState
        selection.orderProvider = { [weak model, weak userState] in
            guard let model, let userState else { return [] }
            var out: [MediaIndexItem] = []
            for section in model.sections {
                if let items = model.loadedItems[section.id] {
                    out.append(contentsOf: items.map(userState.resolve))
                }
            }
            return out
        }
    }

    #if os(iOS)
    @ViewBuilder
    private var iosSelectToggle: some View {
        if let selection {
            Button {
                withAnimation {
                    selection.isEditing.toggle()
                    if !selection.isEditing { selection.clear() }
                }
            } label: {
                Text(selection.isEditing ? "Done" : "Select")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .padding(.trailing, 12)
        }
    }
    #endif

    @ViewBuilder
    private var selectionToolbar: some View {
        if let selection, selection.hasSelection {
            HStack(spacing: 14) {
                Button {
                    selection.clear()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear Selection")

                Text("\(selection.count) selected")
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()

                Spacer(minLength: 12)

                // Icon-only on iOS: the capsule is width-constrained on a
                // phone and text labels wrapped mid-word ("Downl/oad" — the
                // selection-menu text-wrapping feedback). The symbols are
                // the standard ones; accessibility keeps the words.
                Button {
                    PhotosOfflineMedia.download(selection.selectedItems)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                        .labelStyle(Self.selectionBarLabelStyle)
                }
                .help("Keep encrypted offline copies of the selection on this device")

                Button {
                    Task { await actions.share(selection.selectedItems) }
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                        .labelStyle(Self.selectionBarLabelStyle)
                }
                .disabled(actions.isPreparingShare)

                albumMenu

                Button {
                    restorePresenter?.present(selection.selectedItems)
                } label: {
                    Label("Restore to Photos", systemImage: "photo.badge.arrow.down")
                        .labelStyle(Self.selectionBarLabelStyle)
                }
                .help("Put the selection back into your Photos library — Live Photos, RAW pairs, edits and albums included")

                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete", systemImage: "trash")
                        .labelStyle(Self.selectionBarLabelStyle)
                }
                .disabled(onDeleteItems == nil)

                if actions.isPreparingShare {
                    ProgressView().controlSize(.small)
                }
                if let progress = actions.albumEditProgress {
                    ProgressView(value: Double(progress.done), total: Double(progress.total))
                        .controlSize(.small)
                        .frame(width: 60)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .padding(.bottom, showsZoomPicker ? 64 : 14)
            .transition(.move(edge: .bottom).combined(with: .opacity))

            // The gate reason must be VISIBLE, not a hover tooltip: `.help` is
            // a no-op on iOS, so a disabled menu with no explanation would just
            // look broken.
            if let block = albumEditBlock {
                Label(block.reason, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, showsZoomPicker ? 64 : 14)
                    .padding(.horizontal, 24)
                    .transition(.opacity)
            }
        }
    }

    /// Why album editing is unavailable for the current selection, if it is.
    /// Reads the LIVE sync list so toggling a job re-enables the UI without a
    /// relaunch.
    private var albumEditBlock: PhotosAlbumEditGate.Block? {
        guard let selection, !selection.selectedItems.isEmpty,
              let context = albumEditContext else { return nil }
        if context.isScanning { return .scanning }
        return PhotosAlbumEditGate.block(
            forItems: selection.selectedItems,
            syncs: ScheduledSyncManager.shared.scheduledSyncs
        )
    }

    @ViewBuilder
    private var albumMenu: some View {
        let block = albumEditBlock
        // Don't offer to add to an album the whole selection is already in.
        let offered = offeredAlbumTitles.filter { !albumTitlesInSelection.contains($0) }
        Menu {
            Button {
                promptingNewAlbum = true
            } label: {
                Label("New Album…", systemImage: "rectangle.stack.badge.plus")
            }
            if !offered.isEmpty {
                Divider()
                ForEach(offered, id: \.self) { title in
                    Button(title) { runAlbumEdit(.add(title: title)) }
                }
            }
            if !albumTitlesInSelection.isEmpty {
                Divider()
                ForEach(albumTitlesInSelection, id: \.self) { title in
                    Button(role: .destructive) {
                        runAlbumEdit(.remove(title: title))
                    } label: {
                        Label("Remove from \(title)", systemImage: "minus.circle")
                    }
                }
            }
        } label: {
            Label("Album", systemImage: "rectangle.stack")
                .labelStyle(Self.selectionBarLabelStyle)
        }
        .menuIndicator(.hidden)
        .disabled(albumEditContext == nil || block != nil || actions.albumEditProgress != nil)
        .help(block?.reason ?? "Add the selection to an album, or remove it from one")
    }

    private func refreshAlbumMenuState() async {
        guard let context = albumEditContext else {
            albumTitlesInSelection = []
            offeredAlbumTitles = []
            return
        }
        offeredAlbumTitles = await PhotosAlbumEditContext.offeredAlbumTitles(store: context.store)
        guard let selection, !selection.selectedItems.isEmpty else {
            albumTitlesInSelection = []
            return
        }
        let ids = selection.selectedItems.map(\.id)
        albumTitlesInSelection = (try? await context.store.sidecarAlbumTitles(itemIDs: ids)) ?? []
    }

    private func runAlbumEdit(_ edit: PhotosSelectionActions.AlbumEdit) {
        guard let selection, let context = albumEditContext else { return }
        let items = selection.selectedItems
        Task {
            let changed = await actions.editAlbum(edit, items: items, store: context.store)
            if changed > 0 {
                await refreshAlbumMenuState()
                await model.reload(anchor: model.visibleAnchorDate)
            }
        }
    }

    /// iOS: icon-only (narrow capsule, words wrapped); macOS: icon+text.
    private static var selectionBarLabelStyle: some LabelStyle {
        #if os(iOS)
        return IconOnlyLabelStyle()
        #else
        return TitleAndIconLabelStyle()
        #endif
    }

    private var selectionSupport: some ViewModifier {
        SelectionSupportModifier(
            selection: selection,
            actions: actions,
            confirmingDelete: $confirmingDelete,
            deleteCount: selection?.count ?? 0,
            toolbar: AnyView(selectionToolbar),
            onSelectAll: { selection?.selectAll() },
            onEscape: { selection?.clear() },
            onConfirmDelete: {
                guard let selection, let onDeleteItems else { return }
                let items = selection.selectedItems
                selection.remove(ids: items.map(\.id))
                let removed = await actions.delete(items) { deleted in
                    onDeleteItems(deleted)
                }
                selection.remove(ids: removed)
                // Refresh this grid too — hosts without a live-reload token
                // (album detail) would otherwise keep showing deleted items
                // until the pane is reopened.
                if !removed.isEmpty {
                    await model.reload(anchor: model.visibleAnchorDate)
                }
            }
        )
    }
    #else
    private var selectionSupport: some ViewModifier { EmptyModifier() }
    #endif

    // MARK: Zoom controls

    private var liveScale: CGFloat {
        // Subtle live feedback while pinching; the real transition is the
        // discrete zoom/column switch on gesture end.
        min(max(pinchScale, 0.9), 1.12)
    }

    #if !os(tvOS)
    private var magnification: some Gesture {
        MagnifyGesture()
            .updating($pinchScale) { value, state, _ in
                state = value.magnification
            }
            .onEnded { value in
                handlePinchEnd(value.magnification)
            }
    }

    private func handlePinchEnd(_ magnification: CGFloat) {
        let anchor = model.visibleAnchorDate
        withAnimation(.spring(duration: 0.35)) {
            if magnification > 1.6 {
                zoomIn(anchor: anchor)
            } else if magnification > 1.15 {
                // Fewer columns = bigger cells; past the floor, zoom in.
                if model.zoom == .day && dayColumns <= 3 {
                    zoomIn(anchor: anchor) // day is max detail; no-op there
                } else if dayColumns > 2 {
                    dayColumns -= 1
                } else {
                    zoomIn(anchor: anchor)
                }
            } else if magnification < 0.55 {
                zoomOut(anchor: anchor)
            } else if magnification < 0.87 {
                if dayColumns < 8 {
                    dayColumns += 1
                } else {
                    zoomOut(anchor: anchor)
                }
            }
        }
    }
    #endif

    private func zoomIn(anchor: Date?) {
        switch model.zoom {
        case .year: model.setZoom(.month, anchor: anchor)
        case .month: model.setZoom(.day, anchor: anchor)
        case .day: break
        }
    }

    private func zoomOut(anchor: Date?) {
        switch model.zoom {
        case .day: model.setZoom(.month, anchor: anchor)
        case .month: model.setZoom(.year, anchor: anchor)
        case .year: break
        }
    }

    /// Modern glassmorphic zoom toolbar: three glass pill buttons
    /// (Years / Months / Days) with the active one highlighted, plus an
    /// order toggle (Capture Time ↔ Recently Added). Matches the app's
    /// `glassEffect` header-button styling.
    private var glassZoomToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(TimelineZoom.allCases, id: \.self) { z in
                    zoomPill(z)
                }
            }
            #if os(tvOS)
            .padding(4)
            .background(.thinMaterial, in: .capsule)
            #else
            .padding(4)
            .glassEffect(.regular, in: .capsule)
            #endif

            orderToggle
        }
        .padding(.bottom, 12)
    }

    private func zoomPill(_ z: TimelineZoom) -> some View {
        let isActive = model.zoom == z
        return Button {
            model.setZoom(z, anchor: model.visibleAnchorDate)
        } label: {
            Text(z.displayName)
                .font(.subheadline.weight(isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? Color.white : Color.primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background {
                    if isActive {
                        Capsule().fill(Color.accentColor)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Capture-time (default) vs. Recently Added order toggle. See the model's
    /// `order` note for the store limitation.
    private var orderToggle: some View {
        Menu {
            ForEach(TimelineOrder.allCases, id: \.self) { o in
                Button {
                    model.order = o
                } label: {
                    Label(o.displayName, systemImage: model.order == o ? "checkmark" : o.symbolName)
                }
            }
        } label: {
            Image(systemName: model.order.symbolName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(9)
                .contentShape(Circle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        #if os(tvOS)
        .background(.thinMaterial, in: .circle)
        #else
        .glassEffect(.regular.interactive(), in: .circle)
        #endif
        .help("Sort: \(model.order.displayName)")
    }

    // MARK: Sections

    @ViewBuilder
    private func sectionHeader(_ section: TimelineSection) -> some View {
        HStack(spacing: 8) {
            Text(section.title)
                .font(model.zoom == .year ? .title2.bold() : .headline)
            Text("\(section.itemCount)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(.quaternary, in: Capsule())
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private func sectionBody(_ section: TimelineSection, width: CGFloat) -> some View {
        switch model.zoom {
        case .year:
            YearSectionGrid(
                yearSection: section,
                monthSections: model.monthSections.filter { section.dateRange.overlaps($0.dateRange) },
                model: model,
                userState: userState,
                width: width
            ) { anchorDate in
                withAnimation(.spring(duration: 0.35)) {
                    model.setZoom(.month, anchor: anchorDate)
                }
            }
        case .month, .day:
            TimelineSectionGrid(
                section: section,
                items: model.loadedItems[section.id],
                columns: columns,
                library: model.library,
                userState: userState,
                isSelected: { item in isSelected(item) },
                isSelecting: isSelectingNow,
                dragItemsFor: dragItemsResolver
            ) { item, index in
                handleTap(item, in: section, index: index)
            }
        }
    }

    /// Drag-out payload: the dragged cell alone, or the FULL active selection
    /// when the cell is part of one (mirrors the Remote Files browser).
    private var dragItemsResolver: ((MediaIndexItem) -> [MediaIndexItem])? {
        #if os(tvOS)
        return nil
        #else
        let selection = self.selection
        return { item in
            if let selection, selection.count > 1, selection.isSelected(item.id) {
                return selection.selectedItems
            }
            return [item]
        }
        #endif
    }

    /// Selection-aware tap routing. With no selection model (or on iOS with
    /// edit mode off) a plain tap opens the item, exactly as before.
    private func handleTap(_ item: MediaIndexItem, in section: TimelineSection, index: Int) {
        #if os(tvOS)
        openItem(item, in: section, index: index)
        #else
        guard let selection else {
            openItem(item, in: section, index: index)
            return
        }
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            selection.toggle(item)
            return
        }
        if flags.contains(.shift) {
            selection.extend(to: item)
            return
        }
        // Plain click with an active selection deselects then opens; with no
        // selection just opens (macOS Photos behaviour).
        if selection.hasSelection {
            selection.selectOnly(item)
            return
        }
        openItem(item, in: section, index: index)
        #else
        // iOS: edit mode toggles selection on tap; otherwise open.
        if selection.isEditing {
            selection.toggle(item)
        } else {
            openItem(item, in: section, index: index)
        }
        #endif
        #endif
    }

    #if os(iOS)
    @State private var sweepStore = DragSelectFrameStore()
    #endif

    /// iOS edit mode: press and hold a cell, then sweep to select every photo
    /// the finger passes (edge-scrolling near the top/bottom). No-op elsewhere.
    @ViewBuilder
    private func sweepSelectable<C: View>(_ content: C) -> some View {
        #if os(iOS)
        if let selection {
            content.dragSelectContainer(
                enabled: selection.isEditing,
                store: sweepStore,
                orderedIDs: { selection.orderedItems.map(\.id) },
                selection: { selection.selected },
                setSelection: { selection.setSelected($0) }
            )
        } else {
            content
        }
        #else
        content
        #endif
    }

    /// iOS edit mode — selection circles on, hold-and-sweep armed.
    private var isSelectingNow: Bool {
        #if os(iOS)
        return selection?.isEditing ?? false
        #else
        return false
        #endif
    }

    private func isSelected(_ item: MediaIndexItem) -> Bool {
        #if os(tvOS)
        return false
        #else
        return selection?.isSelected(item.id) ?? false
        #endif
    }

    private func openItem(_ item: MediaIndexItem, in section: TimelineSection, index: Int) {
        if let onOpenItem {
            onOpenItem(item)
            return
        }
        // Open immediately on the current section (responsive), then swap in
        // the FULL ordered timeline so prev/next crosses section/day
        // boundaries. Route through the root coordinator when hosted (so the
        // presentation can't collapse an enclosing NavigationStack); otherwise
        // drive the local viewer.
        //
        // TAPPED-ITEM GUARANTEE: the viewer must never open on (or jump to)
        // anything but the tapped photo. The seed run is positioned by ID —
        // never the grid's numeric index, which can go stale against the
        // paged array after a live reload — and falls back to a single-item
        // run when the id isn't found. The full-run swap below repositions by
        // id too and keeps the seed run when the id is absent; the old
        // `?? 0` fallback opened the FIRST photo instead of the tapped one.
        let sectionItems = model.loadedItems[section.id] ?? [item]
        if let seedIndex = sectionItems.firstIndex(where: { $0.id == item.id }) {
            present(items: sectionItems, index: seedIndex)
        } else {
            present(items: [item], index: 0)
        }
        Task {
            let all = await model.allItems()
            guard isViewerOpen else { return } // closed already
            // `allItems()` bails with a PARTIAL list when the filter changes
            // mid-walk — the tapped id may be missing. Keep the seed run then;
            // never reposition to an item the user didn't tap.
            guard let globalIndex = all.firstIndex(where: { $0.id == item.id }) else { return }
            present(items: all, index: globalIndex)
        }
    }

    /// Present in the root coordinator when hosted, else the local viewer.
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

// MARK: - Local viewer host

/// Attaches the built-in `.photosItemViewer` only when `enabled` (no root
/// coordinator in the environment). Kept as a modifier so the timeline body can
/// conditionally host its own viewer without an `if` in the view builder.
private struct LocalViewerHost: ViewModifier {
    let enabled: Bool
    @Binding var context: PhotosViewerContext?
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    let onActiveChanged: ((Bool) -> Void)?
    var onDeleteItems: (([MediaIndexItem]) -> Void)? = nil

    func body(content: Content) -> some View {
        if enabled {
            content.photosItemViewer(
                context: $context,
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

// MARK: - Selection support modifier

#if !os(tvOS)
/// Bundles the selection overlay, keyboard shortcuts, and the delete/share
/// presentation so `PhotosTimelineView.body` stays readable. No-ops entirely
/// when `selection` is nil.
private struct SelectionSupportModifier: ViewModifier {
    let selection: PhotosSelectionModel?
    @ObservedObject var actions: PhotosSelectionActions
    @Binding var confirmingDelete: Bool
    let deleteCount: Int
    let toolbar: AnyView
    let onSelectAll: () -> Void
    let onEscape: () -> Void
    let onConfirmDelete: () async -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                toolbar.animation(.spring(duration: 0.3), value: selection?.hasSelection)
            }
            #if os(macOS)
            .modifier(SelectionKeyboardShortcuts(
                enabled: selection != nil,
                onSelectAll: onSelectAll,
                onEscape: onEscape
            ))
            #endif
            .confirmationDialog(
                deleteCount == 1
                    ? "Delete this item from the remote?"
                    : "Delete \(deleteCount) items from the remote?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button(
                    deleteCount == 1 ? "Delete" : "Delete \(deleteCount)",
                    role: .destructive
                ) {
                    Task { await onConfirmDelete() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This permanently removes the file\(deleteCount == 1 ? "" : "s") from your remote. This can't be undone.")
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

#if os(macOS)
/// Cmd+A select-all and Escape clear, scoped to the timeline. Uses hidden
/// zero-size buttons so the shortcuts register without a visible control.
private struct SelectionKeyboardShortcuts: ViewModifier {
    let enabled: Bool
    let onSelectAll: () -> Void
    let onEscape: () -> Void

    func body(content: Content) -> some View {
        content.background {
            if enabled {
                ZStack {
                    Button("", action: onSelectAll)
                        .keyboardShortcut("a", modifiers: .command)
                    Button("", action: onEscape)
                        .keyboardShortcut(.cancelAction)
                }
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
    }
}
#endif
#endif

// MARK: - Section grid (Month + Day zoom)

/// Grid for one section. Renders `itemCount` cells immediately (stable
/// geometry for scrubbing) and fills them as the paged items arrive.
private struct TimelineSectionGrid: View {
    let section: TimelineSection
    let items: [MediaIndexItem]?
    let columns: Int
    let library: any PhotosLibraryDataSource
    @ObservedObject var userState: PhotosUserStateStore
    var isSelected: (MediaIndexItem) -> Bool = { _ in false }
    /// iOS edit mode (selection circles shown, hold-and-sweep active).
    var isSelecting: Bool = false
    /// Drag-out payload resolver: the items a drag starting on this cell
    /// exports (the item, or the whole active selection). nil = no dragging.
    var dragItemsFor: ((MediaIndexItem) -> [MediaIndexItem])? = nil
    let onTap: (MediaIndexItem, Int) -> Void

    private static let spacing: CGFloat = 2

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: columns),
            spacing: Self.spacing
        ) {
            ForEach(0..<section.itemCount, id: \.self) { idx in
                let item = items.flatMap { idx < $0.count ? $0[idx] : nil }
                let resolved = item.map(userState.resolve)
                let drag: (() -> [MediaIndexItem])? = {
                    guard let resolved, let dragItemsFor else { return nil }
                    return { dragItemsFor(resolved) }
                }()
                let cell = PhotosThumbCell(
                    item: resolved,
                    library: library,
                    userState: userState,
                    isSelected: resolved.map(isSelected) ?? false,
                    isSelecting: isSelecting,
                    dragItems: drag
                ) {
                    if let item { onTap(userState.resolve(item), idx) }
                }
                #if os(tvOS)
                cell
                #else
                cell.dragSelectItem(id: resolved?.id ?? "", active: isSelecting && resolved != nil)
                #endif
            }
        }
        .padding(.horizontal, Self.spacing)
        .padding(.bottom, 10)
    }
}

// MARK: - Year zoom grid

/// One year row: a month-key-photo mosaic (posters are LIMIT-1-style
/// queries — no month item arrays stay resident).
private struct YearSectionGrid: View {
    let yearSection: TimelineSection
    let monthSections: [TimelineSection]
    @ObservedObject var model: PhotosTimelineModel
    @ObservedObject var userState: PhotosUserStateStore
    let width: CGFloat
    let onSelectMonth: (Date) -> Void

    private var monthColumns: Int {
        #if os(macOS)
        return 6
        #else
        return width > 700 ? 6 : 3
        #endif
    }

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: monthColumns),
            spacing: 4
        ) {
            ForEach(monthSections) { month in
                monthCell(month)
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private func monthCell(_ month: TimelineSection) -> some View {
        let poster = model.posters[month.id]
        let content = ZStack(alignment: .bottomLeading) {
            PhotosThumbImage(item: poster, library: model.library, cornerRadius: 8)
                .aspectRatio(1, contentMode: .fit)
            LinearGradient(
                colors: [.black.opacity(0.55), .clear],
                startPoint: .bottom, endPoint: .center
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(month.title)
                    .font(.caption.bold())
                Text("\(month.itemCount) items")
                    .font(.caption2)
                    .opacity(0.85)
            }
            .foregroundStyle(.white)
            .padding(6)
        }
        .onAppear { model.posterNeeded(for: month) }

        #if os(tvOS)
        Button { onSelectMonth(month.dateRange.lowerBound) } label: { content }
            .buttonStyle(.card)
        #else
        content
            .contentShape(Rectangle())
            .onTapGesture { onSelectMonth(month.dateRange.lowerBound) }
        #endif
    }
}

// MARK: - Fast scrubber

#if !os(tvOS)
/// Photos-style right-edge scrubber with time tick marks. Year labels are
/// derived from the sections and pinned along the track so the user can fling
/// straight to a date. Idle it shows only the slim thumb; hovering the
/// scrubber zone (macOS pointer) or dragging expands the track and fades the
/// date tick labels in, Apple-Photos style, fading back out on exit. Dragging
/// jumps the grid to the section under the thumb and floats a "Month Year"
/// bubble beside it.
///
/// LAYOUT (the "cut off from the right side" fix): the scrubber frame is
/// deliberately WIDE (220 pt) so every piece of content — thumb, rail, year
/// ticks, and the drag bubble — lays out INSIDE it by construction, each
/// trailing-aligned with an explicit trailing inset. The previous 64 pt
/// frame relied on oversized `fixedSize` children overflowing a
/// union-sized ZStack to the left; in practice SwiftUI resolved that layout
/// by spilling the ticks and bubble PAST the right window edge (verified
/// with offscreen renders), clipping them. Nothing here is wider than the
/// frame, so nothing can clip. Only the 44 pt hit strip is hit-testable —
/// the rest of the wide frame passes clicks through to the grid.
///
/// INTERACTION (the "jumps or doesn't respond" fix): the drag gesture lives
/// on the trailing 44 pt strip, which spans the thumb's full travel path,
/// and the thumb/bubble are `allowsHitTesting(false)` so they can never
/// swallow the click (the old thumb capsule was a later sibling with no
/// gesture — clicking exactly ON it did nothing). A drag that STARTS on the
/// thumb anchors relative to the grab point (grab-and-move, no jump); a
/// click/drag elsewhere on the track jumps to that position (Apple Photos
/// behavior) and continues dragging from there.
private struct PhotosFastScrubber: View {
    let sections: [TimelineSection]
    /// The grid's real scroll position (0 = top/newest, 1 = bottom/oldest),
    /// published by the ScrollView. This is the thumb's resting truth: the
    /// scrubber used to own `fraction` outright with a default of 1, so the
    /// thumb parked at the BOTTOM while the grid opened at the top, and the
    /// only thing that ever wrote it was a drag — which is why the first
    /// click "fixed" it. The thumb now tracks scrolling, not just dragging.
    @ObservedObject var scrollBox: ScrollFractionBox
    private var scrollFraction: CGFloat { scrollBox.value }
    @Binding var isScrubbing: Bool
    let onScrub: (TimelineSection) -> Void

    /// Set only while dragging, so the thumb follows the finger without
    /// waiting for the grid to catch up. Cleared on drag end, handing the
    /// thumb back to the scroll position it landed on.
    @State private var dragFraction: CGFloat?
    private var fraction: CGFloat { dragFraction ?? scrollFraction }
    @State private var lastSectionID: TimelineSection.ID?
    /// Pointer inside the scrubber zone (macOS; iPad pointer). Reveals the
    /// expanded track + date ticks without needing to start a drag.
    @State private var hovering = false
    /// When the drag started ON the thumb: the y-distance from the grab
    /// point to the thumb's center, so the thumb tracks the finger without
    /// snapping its center to it. nil = track drag (absolute positioning).
    @State private var thumbGrabOffset: CGFloat?

    /// Full layout width. Wide enough that the longest "September 2024"-style
    /// bubble plus thumb fits inside; see the layout note above.
    private static let frameWidth: CGFloat = 220
    /// Width of the hit-testable strip along the trailing edge.
    private static let hitStripWidth: CGFloat = 44
    private static let thumbHeight: CGFloat = 36
    /// Extra grab slop above/below the thumb that still counts as grabbing it.
    private static let thumbGrabSlop: CGFloat = 8

    /// Expanded presentation (track + date tick labels) while hovered or
    /// dragged; slim-thumb-only when idle.
    private var revealed: Bool { hovering || isScrubbing }

    /// A tick: the year label + the fractional position (0…1) of its first
    /// section within the section list.
    private struct Tick: Identifiable {
        let id: String
        let label: String
        let fraction: CGFloat
    }

    /// One tick per distinct year present in the sections, positioned at the
    /// first section of that year.
    private var ticks: [Tick] {
        guard !sections.isEmpty else { return [] }
        let cal = Calendar.current
        var out: [Tick] = []
        var seen: Set<Int> = []
        for (i, section) in sections.enumerated() {
            guard let date = section.startDate else { continue }
            let year = cal.component(.year, from: date)
            if seen.contains(year) { continue }
            seen.insert(year)
            out.append(Tick(
                id: "\(year)",
                label: "\(year)",
                fraction: CGFloat(i) / CGFloat(max(sections.count - 1, 1))
            ))
        }
        return out
    }

    /// The thumb's top offset for the current fraction (clamped inside the
    /// track). Shared by rendering AND the grab hit-test so they can never
    /// disagree.
    private func thumbOffset(height: CGFloat) -> CGFloat {
        min(max(fraction * height - Self.thumbHeight / 2, 0), max(height - Self.thumbHeight, 0))
    }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            ZStack(alignment: .topTrailing) {
                // Expanded track: a slim rail under the thumb's travel path,
                // shown only while revealed (hover/drag).
                Capsule()
                    .fill(.quaternary)
                    .frame(width: 3)
                    .frame(maxHeight: .infinity)
                    .padding(.trailing, 5.5)
                    .opacity(revealed && !sections.isEmpty ? 1 : 0)
                    .allowsHitTesting(false)

                // Date tick labels along the track (fade in on hover/drag).
                // Each row is exactly frame-wide with its content trailing-
                // aligned at a fixed inset — inside the frame by construction.
                ForEach(ticks) { tick in
                    HStack(spacing: 4) {
                        Text(tick.label)
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Rectangle()
                            .fill(.secondary)
                            .frame(width: 6, height: 1)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 10)
                    .offset(y: min(max(tick.fraction * height - 6, 0), height - 12))
                    .opacity(revealed ? 0.9 : 0)
                    .allowsHitTesting(false)
                }

                // Hit target strip along the trailing edge — the ONLY
                // hit-testable child (everything else passes through to the
                // grid). Covers the thumb's entire travel path. Hovering it
                // reveals the track + ticks; dragging scrubs.
                Color.clear
                    .frame(width: Self.hitStripWidth)
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !isScrubbing {
                                    // Drag start: grabbing the thumb anchors
                                    // relative; anywhere else on the track
                                    // jumps to the pressed position.
                                    let center = thumbOffset(height: height) + Self.thumbHeight / 2
                                    let grabZone = Self.thumbHeight / 2 + Self.thumbGrabSlop
                                    thumbGrabOffset = abs(value.startLocation.y - center) <= grabZone
                                        ? value.startLocation.y - center
                                        : nil
                                    isScrubbing = true
                                }
                                let targetCenter = value.location.y - (thumbGrabOffset ?? 0)
                                dragFraction = min(max(targetCenter / height, 0), 1)
                                scrub()
                            }
                            .onEnded { _ in
                                isScrubbing = false
                                thumbGrabOffset = nil
                                dragFraction = nil
                            }
                    )

                // Thumb (+ drag bubble while scrubbing). One trailing-aligned
                // frame-wide row: the bubble grows LEFTWARD inside the wide
                // frame instead of overflowing it. Never hit-testable — the
                // strip above owns the gesture, so clicking exactly on the
                // thumb grabs it instead of being swallowed.
                HStack(spacing: 8) {
                    if isScrubbing, let current = currentSection {
                        Text(bubbleLabel(for: current))
                            .font(.subheadline.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                            .transition(.opacity)
                    }
                    scrubHandle
                        .opacity(sections.isEmpty ? 0 : (revealed ? 1 : 0.7))
                }
                // Row height == thumb height (the bubble is shorter and the
                // HStack centers vertically), so the row's top offset IS the
                // thumb's top offset — rendering and the grab hit-test share
                // `thumbOffset` and can never disagree.
                .frame(maxWidth: .infinity, alignment: .trailing)
                .offset(y: thumbOffset(height: height))
                .zIndex(10) // above the tick labels/rail, never underneath
                .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topTrailing)
        }
        .frame(width: Self.frameWidth)
        .animation(.easeOut(duration: 0.15), value: isScrubbing)
        .animation(.easeOut(duration: 0.15), value: hovering)
    }

    private var scrubHandle: some View {
        Capsule()
            .fill(.secondary)
            .frame(width: 6, height: Self.thumbHeight)
            .padding(.trailing, 4)
    }

    /// Drag-bubble label: always a full "Month Year" (e.g. "June 2024") from
    /// the section's start date, regardless of zoom — day-zoom titles carry
    /// day-level noise and year-zoom titles lack the month.
    private static let bubbleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter
    }()

    private func bubbleLabel(for section: TimelineSection) -> String {
        guard let date = section.startDate else { return section.title }
        return Self.bubbleFormatter.string(from: date)
    }

    private var currentSection: TimelineSection? {
        guard !sections.isEmpty else { return nil }
        // Map over count-1, matching `ticks` and `thumbOffset`. This used to
        // scale by `count` and only landed on the last section because of the
        // clamp — which made every fraction resolve one section too far.
        let idx = Int((fraction * CGFloat(sections.count - 1)).rounded())
        return sections[min(max(idx, 0), sections.count - 1)]
    }

    private func scrub() {
        guard let section = currentSection, section.id != lastSectionID else { return }
        lastSectionID = section.id
        onScrub(section)
    }
}

#if os(macOS)
/// Removes the enclosing NSScrollView's overlay scroller outright.
/// `.scrollIndicators(.never)` is advisory on macOS — with "Show scroll
/// bars: Always" (or during scroll flashes) the AppKit scroller still drew
/// NEXT TO the custom fast scrubber (two thumbs) and, because AppKit
/// scrollers layer ABOVE SwiftUI content, ON TOP of the scrub-date bubble
/// (the "cut off under the scroll bar" feedback). Walking up to the scroll
/// view and disabling its vertical scroller is deterministic.
private struct ScrollerSuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let probe = NSView()
        DispatchQueue.main.async { suppress(from: probe) }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { suppress(from: nsView) }
    }

    private func suppress(from view: NSView) {
        var current: NSView? = view
        while let candidate = current {
            if let scrollView = candidate as? NSScrollView {
                scrollView.hasVerticalScroller = false
                scrollView.verticalScroller?.alphaValue = 0
                scrollView.autohidesScrollers = true
                return
            }
            current = candidate.superview
        }
    }
}
#endif
#endif
