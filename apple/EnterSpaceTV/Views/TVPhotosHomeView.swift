//
//  TVPhotosHomeView.swift
//  EnterSpaceTV
//
//  Photos Library home for tvOS: focus-engine browsing over the pulled
//  media index. Structure:
//    * a quick-filter row (All / Favorites / Videos / 360° / Panoramas / Screenshots),
//    * one vertically-scrolling grid grouped by month (newest first), built
//      from fixed-height rows. Only the rows near the focused one exist as
//      views; the rest of the library is two spacers (see
//      TVPhotosWindowing / TVPhotosGridModel). Each row is ONE focus target
//      and moves its own highlight left and right, so the focus engine sees
//      about twenty targets however large the library is. Play/Pause jumps
//      to the next month.
//    * selecting a card opens the full-screen `TVPhotosViewerView` over
//      that month's items.
//
//  The Apple TV never scans — `TVPhotosCoordinator` pulls the slices peer
//  devices published to `.enterspace/media-index/`, so the empty state
//  points the user at their Mac/iPhone.
//

import SwiftUI

struct TVPhotosHomeView: View {
    @EnvironmentObject private var rcloneManager: RcloneManager
    @StateObject private var coordinator: TVPhotosCoordinator

    /// `coordinator` is injectable so tests can host the view over their own
    /// instance; the app always uses the shared one.
    @MainActor
    init(coordinator: TVPhotosCoordinator? = nil) {
        let coordinator = coordinator ?? TVPhotosCoordinator.shared
        _coordinator = StateObject(wrappedValue: coordinator)
        _grid = State(initialValue: TVPhotosGridModel(source: .init(
            items: { [weak coordinator] sectionID, offset, limit in
                await coordinator?.items(in: sectionID, offset: offset, limit: limit) ?? []
            },
            thumbnail: { [weak coordinator] item in
                await coordinator?.gridThumbnail(for: item)
            },
            prefetch: { [weak coordinator] items in
                coordinator?.prefetchTask(for: items)
            })))
    }

    /// Held, not observed: the grid view observes the model. Observing it
    /// here too re-evaluated this whole tab every time the row window moved.
    @State private var grid: TVPhotosGridModel
    /// Width the grid lays out in: the Apple TV screen is always 1920
    /// points wide, at 1080p and at 4K.
    private static let contentWidth: CGFloat = 1920
    @State private var quickFilter: TVPhotosQuickFilter = .all
    @State private var viewerContext: TVPhotosViewerContext?
    @State private var showingSources = false
    @State private var showingJump = false
    @State private var showingRefreshChoices = false
    /// The filter chip holding the focus; set to send the focus there.
    @FocusState private var filterRowFocus: TVPhotosQuickFilter?

    private var remoteNames: [String] {
        rcloneManager.remotes.compactMap(\.name)
    }

    var body: some View {
        Group {
            // The full-screen loading/empty states may ONLY appear when no
            // quick filter is active: they carry no filter row, and a state
            // with zero focusable views kills the tvOS focus engine dead
            // ("selected 360°, whole app froze except the sync spinner" —
            // the filtered sections came back empty mid-sync and this Group
            // swapped the entire tab, filter chips included, for a bare
            // spinner). With a filter active, `content` always renders: the
            // chips stay focusable and an inline status row explains the
            // empty result (see `filteredStatusBlock`).
            if coordinator.sections.isEmpty && coordinator.filter.isEmpty {
                if coordinator.isLoading || coordinator.scanningSourceName != nil {
                    loadingState
                } else {
                    emptyState
                }
            } else {
                content
            }
        }
        .task {
            coordinator.loadIfNeeded(remoteNames: remoteNames)
            syncGrid()
            #if DEBUG
            if ProcessInfo.processInfo.environment["TVPHOTOS_OPEN_JUMP"] == "1" { showingJump = true }
            #endif
        }
        .onChange(of: coordinator.sections) { syncGrid() }
        .onChange(of: coordinator.reloadToken) { syncGrid() }
        .fullScreenCover(item: $viewerContext) { context in
            TVPhotosViewerView(source: context.source, startIndex: context.startIndex)
        }
        .sheet(isPresented: $showingSources) { manageSourcesSheet }
        .fullScreenCover(isPresented: $showingJump) {
            TVPhotosJumpSheet(
                years: TVPhotosJumpIndex.years(
                    sections: coordinator.sections.map { (id: $0.id, title: $0.title, itemCount: $0.itemCount) },
                    monthSymbols: Calendar.current.monthSymbols),
                currentSectionID: grid.focusedSectionID
            ) { sectionID in
                showingJump = false
                grid.jump(toSectionID: sectionID)
            }
        }
    }

    // MARK: - Source management (standalone TV setup)

    private var manageSourcesSheet: some View {
        TVManageSourcesSheet(
            title: "Photo Folders",
            subtitle: "Folders holding your photos and videos. Changes sync to your other devices through iCloud.",
            rows: coordinator.sources.map {
                TVMediaSourceRow(id: $0.id, title: $0.displayName, remote: $0.remote, path: $0.path)
            },
            onAdd: { remote, path in
                coordinator.addSource(remote: remote, path: path)
            },
            onRemove: { row in
                guard let source = coordinator.sources.first(where: { $0.id == row.id }) else { return }
                coordinator.removeSource(source)
            },
            mirrorDomain: .photos,
            onMirrorsChanged: { coordinator.reload(remoteNames: remoteNames) }
        )
    }

    // MARK: - Content

    /// Open the viewer on a grid cell, paging through the whole library
    /// for the current filter from there.
    private func openViewer(at selection: TVPhotosGridLayout.Anchor) {
        let layout = grid.layout
        guard let start = layout.ordinal(sectionID: selection.sectionID, itemIndex: selection.itemIndex) else { return }
        let source = TVPhotosViewerSource(layout: layout) { [weak coordinator] sectionID, offset, limit in
            await coordinator?.items(in: sectionID, offset: offset, limit: limit) ?? []
        }
        viewerContext = TVPhotosViewerContext(source: source, startIndex: start)
    }

    private func syncGrid() {
        grid.update(sections: coordinator.sections, reloadToken: coordinator.reloadToken)
    }

    private var content: some View {
        #if DEBUG
        let _ = TVPhotosPerf.shared.tick("homeBody")
        #endif
        // The filter row is pinned above the scrolling grid. Menu in the
        // grid moves the focus up to it without scrolling anything, so the
        // place in the library is kept and Down goes straight back to it.
        return VStack(alignment: .leading, spacing: 0) {
            filterRow
                .padding(.top, 20)

            // A scan on this Apple TV is something the user started (or
            // a first-ever index), so it says so. Checking other devices'
            // indexes happens quietly: the library is already on screen.
            if coordinator.scanningSourceName != nil
                || (coordinator.isLoading && coordinator.sections.isEmpty) {
                syncProgressLine
                    .padding(.top, 12)
            }

            ScrollView {
                // Not lazy: the grid decides which rows exist.
                VStack(alignment: .leading, spacing: 24) {
                    if coordinator.sections.isEmpty {
                        filteredStatusBlock
                    }

                    TVPhotosWindowedGrid(
                        model: grid,
                        metrics: gridMetrics,
                        onSelect: { selection in openViewer(at: selection) },
                        onMenu: { filterRowFocus = quickFilter }
                    )
                }
                .padding(.top, 12)
                .padding(.bottom, 60)
            }
            // Wherever the grid is scrolled to with the focus elsewhere
            // (the system can scroll it when the tab bar takes over), the
            // rows there are built, so it never shows an empty stretch.
            .onScrollGeometryChange(for: Int.self) { geometry in
                Int(max(0, geometry.contentOffset.y + geometry.contentInsets.top) / 40)
            } action: { _, bucket in
                grid.scrolled(toOffset: CGFloat(bucket) * 40, metrics: gridMetrics)
            }
        }
    }

    private var gridMetrics: TVPhotosGridMetrics {
        TVPhotosGridMetrics(contentWidth: Self.contentWidth, columns: TVPhotosGridWindow.columns)
    }

    // MARK: - Quick filters

    private var filterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 24) {
                ForEach(TVPhotosQuickFilter.allCases, id: \.self) { item in
                    Button {
                        quickFilter = item
                        coordinator.setFilter(item.mediaFilter)
                    } label: {
                        Label(item.title, systemImage: item.systemImage)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(quickFilter == item ? Color.accentColor : .primary)
                    }
                    .focused($filterRowFocus, equals: item)
                }

                if !coordinator.sections.isEmpty {
                    Button {
                        showingJump = true
                    } label: {
                        Label("Jump To", systemImage: "calendar")
                            .font(.callout.weight(.medium))
                    }
                }

                Button {
                    showingRefreshChoices = true
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.callout.weight(.medium))
                }
                .confirmationDialog("Refresh Photos", isPresented: $showingRefreshChoices,
                                    titleVisibility: .visible) {
                    Button("Check Other Devices for Updates") {
                        coordinator.reload(remoteNames: remoteNames)
                    }
                    Button("Scan Folders on This Apple TV") {
                        coordinator.rescanOnThisDevice()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Your Mac or iPhone keeps the photo index up to date. Scanning here finds photos added since then, and takes longer.")
                }

                Button {
                    showingSources = true
                } label: {
                    Label("Folders", systemImage: "folder.badge.gearshape")
                        .font(.callout.weight(.medium))
                }
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 12)
        }
        .focusSection()
    }

    private var syncProgressLine: some View {
        HStack(spacing: 14) {
            ProgressView()
            Text(scanOrSyncMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 48)
    }

    private var scanOrSyncMessage: String {
        TVPhotosGridWindow.progressMessage(scanningSourceName: coordinator.scanningSourceName)
    }

    /// Inline status under the (still focusable) filter row when the current
    /// filter has no sections: a settled query means "genuinely nothing
    /// matches" (friendly empty message), an unsettled one means the query is
    /// still running/queued (small spinner). Mirrors the macOS
    /// `settledFilter` fix in PhotosTimelineView — never a full-screen
    /// dead-end on tvOS.
    private var filteredStatusBlock: some View {
        VStack(spacing: 16) {
            if coordinator.settledFilter == coordinator.filter {
                Image(systemName: quickFilter.systemImage)
                    .font(.system(size: 56))
                    .foregroundStyle(.secondary)
                Text("Nothing matches “\(quickFilter.title)”")
                    .font(.title3.weight(.semibold))
                Text("Nothing in your library matches this filter yet. Pick another filter above.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 720)
            } else {
                ProgressView()
                Text("Loading…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 120)
    }

    // MARK: - Loading / empty states

    private var loadingState: some View {
        VStack(spacing: 20) {
            ProgressView()
            Text(coordinator.scanningSourceName.map { "Scanning \($0)…" }
                 ?? "Looking for your photo library…")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 72))
                .foregroundStyle(.secondary)
            Text("No Photos Yet")
                .font(.title.weight(.bold))
            Text(coordinator.failureMessage
                 ?? "Add a photo folder right here, or on your iPhone or Mac — folders sync across your devices through iCloud.")
                .font(.headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 720)
            HStack(spacing: 20) {
                Button {
                    showingSources = true
                } label: {
                    Label("Add Folder", systemImage: "folder.badge.plus")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    coordinator.reload(remoteNames: remoteNames)
                } label: {
                    Label("Check Again", systemImage: "arrow.clockwise")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(60)
    }
}

// MARK: - Quick filter definition

enum TVPhotosQuickFilter: CaseIterable, Hashable {
    case all
    case favorites
    case videos
    case pano360
    case panoramas
    case screenshots

    var title: String {
        switch self {
        case .all: return "All"
        case .favorites: return "Favorites"
        case .videos: return "Videos"
        case .screenshots: return "Screenshots"
        case .pano360: return "360°"
        case .panoramas: return "Panoramas"
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "photo.on.rectangle"
        case .favorites: return "heart"
        case .videos: return "video"
        case .screenshots: return "camera.viewfinder"
        case .pano360: return "globe.americas"
        case .panoramas: return "pano"
        }
    }

    var mediaFilter: MediaFilter {
        switch self {
        case .all: return .all
        case .favorites: return MediaFilter(favoritesOnly: true)
        case .videos: return MediaFilter(kinds: [.video])
        case .screenshots: return MediaFilter(kinds: [.screenshot])
        case .pano360: return MediaFilter(kinds: [.pano360])
        case .panoramas: return MediaFilter(kinds: [.panorama])
        }
    }
}

// MARK: - Jump To picker

/// Full-screen list of years, each with its months as wide buttons showing
/// the month's name and photo count. Choosing a month closes it and moves
/// the grid to that month.
struct TVPhotosJumpSheet: View {
    let years: [TVPhotosJumpIndex.Year]
    let currentSectionID: String?
    let onPick: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedMonth: String?

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 28), count: 4)

    var body: some View {
        ZStack {
            Color.black.opacity(0.92).ignoresSafeArea()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 44) {
                    Text("Jump To")
                        .font(.title.weight(.bold))
                    ForEach(years) { year in
                        VStack(alignment: .leading, spacing: 20) {
                            HStack(alignment: .firstTextBaseline, spacing: 16) {
                                Text(verbatim: year.id.isEmpty ? tvLocalized("Other") : year.id)
                                    .font(.title2.weight(.semibold))
                                Text("\(year.itemCount)")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                            }
                            LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 28) {
                                ForEach(year.months) { month in
                                    Button {
                                        onPick(month.id)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Text(verbatim: month.label)
                                                .font(.headline)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.7)
                                            Spacer(minLength: 8)
                                            Text("\(month.itemCount)")
                                                .font(.callout.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        .padding(.horizontal, 8)
                                        .frame(maxWidth: .infinity, minHeight: 52)
                                    }
                                    .focused($focusedMonth, equals: month.id)
                                    .accessibilityIdentifier("photos-jump-\(month.id)")
                                }
                            }
                        }
                        .focusSection()
                    }
                }
                .padding(.horizontal, 90)
                .padding(.vertical, 60)
            }
        }
        // Open on the month the grid is in.
        .defaultFocus($focusedMonth, currentSectionID)
        .onExitCommand { dismiss() }
    }
}

// MARK: - Windowed grid

/// The month grid: a top spacer, the rows in the model's window, a bottom
/// spacer. Row heights are fixed, so the content height and every row's
/// position stay the same as the window moves.
struct TVPhotosWindowedGrid: View {
    @ObservedObject var model: TVPhotosGridModel
    let metrics: TVPhotosGridMetrics
    /// Receives the selected cell's month and offset in it.
    let onSelect: (TVPhotosGridLayout.Anchor) -> Void
    /// Menu pressed on a row.
    var onMenu: () -> Void = {}

    var body: some View {
        #if DEBUG
        let _ = TVPhotosPerf.shared.tick("gridBody")
        #endif
        let layout = model.layout
        let elements = Self.elements(segments: model.segments, totalRows: layout.totalRows)
        return VStack(alignment: .leading, spacing: 0) {
            // One flat list, so a row keeps its identity (and the focus)
            // when the row ranges around it change.
            ForEach(elements) { element in
                switch element {
                case .gap(let rows):
                    Color.clear.frame(height: layout.height(of: rows, metrics: metrics))
                case .row(let row):
                    rowView(row, layout: layout)
                }
            }
        }
        #if DEBUG
        .task(id: layout.totalRows > 0) {
            guard TVPhotosCoordinator.autoNavEnabled, layout.totalRows > 0 else { return }
            await autoNavigate()
        }
        #endif
    }

    /// What the grid stacks: the built rows, and a spacer for each run of
    /// rows that is not built. Usually spacer, rows, spacer; while the focus
    /// is being handed to a row far away there are two runs of rows.
    enum Element: Identifiable, Equatable {
        case gap(Range<Int>)
        case row(Int)

        var id: Int {
            switch self {
            case .row(let row): return row
            // Negative, so a spacer never shares an id with a row.
            case .gap(let rows): return -1 - rows.lowerBound
            }
        }
    }

    nonisolated static func elements(segments: [Range<Int>], totalRows: Int) -> [Element] {
        var out: [Element] = []
        var cursor = 0
        for segment in segments {
            if segment.lowerBound > cursor { out.append(.gap(cursor..<segment.lowerBound)) }
            out.append(contentsOf: segment.map(Element.row))
            cursor = segment.upperBound
        }
        if cursor < totalRows { out.append(.gap(cursor..<totalRows)) }
        return out
    }

    @ViewBuilder
    private func rowView(_ row: Int, layout: TVPhotosGridLayout) -> some View {
        switch layout.row(at: row) {
        case .header(let span):
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(layout.spans[span].title)
                    .font(.title3.weight(.semibold))
                Text("\(layout.spans[span].itemCount)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, TVPhotosGridMetrics.horizontalPadding)
            .frame(height: metrics.headerHeight, alignment: .bottomLeading)
        case .cells:
            if let state = model.rowState(for: row) {
                TVPhotosRowView(
                    state: state,
                    stateID: ObjectIdentifier(state),
                    metrics: metrics,
                    columnMemory: model.columnMemory,
                    onFocusChange: { [weak model] row, focused in
                        model?.focusChanged(row: row, focused: focused)
                    },
                    onSelect: { [weak model] row, column in
                        guard let hit = model?.selection(row: row, column: column) else { return }
                        onSelect(hit)
                    },
                    onPlayPause: { [weak model] row in
                        model?.jumpToNextSection(from: row)
                    },
                    onMenu: onMenu
                )
                .equatable()
            } else {
                Color.clear.frame(height: metrics.rowHeight)
            }
        case nil:
            EmptyView()
        }
    }

    #if DEBUG
    /// Measurement only (`TVPHOTOS_AUTONAV=1`): take the focus, then move it
    /// down one row every 200 ms through the real focus path.
    private func autoNavigate() async {
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        guard let first = model.layout.nearestCellRow(to: 0) else { return }
        model.requestFocus(row: first)
        for _ in 0..<150 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
            guard let next = model.layout.cellRow(after: model.focusRow) else { return }
            model.requestFocus(row: next)
        }
    }
    #endif
}

/// One row of cells and ONE focus target. Left and right move the row's own
/// highlight; up and down are left to the focus engine, which only has the
/// rows in the window to consider.
private struct TVPhotosRowView: View, Equatable {
    /// The callbacks are the same for every row and never change, so a row
    /// is the same row as long as it shows the same state at the same size.
    /// Without this, every window move re-evaluated all twenty rows.
    nonisolated static func == (lhs: TVPhotosRowView, rhs: TVPhotosRowView) -> Bool {
        lhs.stateID == rhs.stateID && lhs.metrics == rhs.metrics
    }

    @ObservedObject var state: TVPhotosRowState
    let stateID: ObjectIdentifier
    let metrics: TVPhotosGridMetrics
    let columnMemory: TVPhotosColumnMemory
    let onFocusChange: (Int, Bool) -> Void
    let onSelect: (Int, Int) -> Void
    let onPlayPause: (Int) -> Void
    let onMenu: () -> Void

    @FocusState private var focused: Bool
    @State private var column = 0

    var body: some View {
        #if DEBUG
        let _ = TVPhotosPerf.shared.tick("rowBody")
        #endif
        // A Button, so one press of Select opens the photo. (A plain
        // focusable view with a tap gesture needed two presses on a real
        // Apple TV.)
        return Button {
            onSelect(state.row, column)
        } label: {
            HStack(spacing: TVPhotosGridMetrics.columnSpacing) {
                ForEach(0..<state.expectedCount, id: \.self) { index in
                    let item = index < state.items.count ? state.items[index] : nil
                    TVPhotoCell(
                        item: item,
                        image: item.flatMap { state.thumbs[$0.id] },
                        highlighted: focused && index == column,
                        metrics: metrics
                    )
                    .equatable()
                    .zIndex(focused && index == column ? 1 : 0)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, TVPhotosGridMetrics.horizontalPadding)
            .frame(height: metrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(TVPhotosRowButtonStyle())
        .focused($focused)
        .focusEffectDisabled()
        .zIndex(focused ? 1 : 0)
        .onChange(of: focused) { _, isFocused in
            if isFocused {
                column = min(columnMemory.column, max(0, state.expectedCount - 1))
            }
            onFocusChange(state.row, isFocused)
        }
        .onChange(of: state.focusRequest) { takeRequestedFocus() }
        // A request made before this row was on screen.
        .onAppear { takeRequestedFocus() }
        .onMoveCommand { direction in
            switch direction {
            case .left: moveColumn(by: -1)
            case .right: moveColumn(by: 1)
            default: break
            }
        }
        .onPlayPauseCommand { onPlayPause(state.row) }
        .onExitCommand { onMenu() }
        // One element per row for VoiceOver, describing the highlighted cell.
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("photos-row-\(state.row)")
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(column + 1) of \(state.expectedCount)")
        .accessibilityAddTraits(.isButton)
    }

    private var accessibilityLabel: String {
        guard column < state.items.count else { return tvLocalized("Photo") }
        let item = state.items[column]
        let kind = tvLocalized(item.kind == .video ? "Video" : "Photo")
        guard let date = item.captureDate else { return kind }
        return "\(kind), \(date.formatted(date: .long, time: .shortened))"
    }

    private func takeRequestedFocus() {
        guard state.focusRequest != state.handledFocusRequest else { return }
        state.handledFocusRequest = state.focusRequest
        if !focused { focused = true }
    }

    private func moveColumn(by delta: Int) {
        let target = min(max(column + delta, 0), max(0, state.expectedCount - 1))
        guard target != column else { return }
        column = target
        columnMemory.column = target
    }
}

/// The row draws its own highlight, so the button adds nothing: no
/// platter, no press scale.
struct TVPhotosRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// A photo or video cell. Not focusable and holds no state: the row draws
/// the highlight on whichever cell its column points at.
private struct TVPhotoCell: View, Equatable {
    let item: MediaIndexItem?
    let image: UIImage?
    let highlighted: Bool
    let metrics: TVPhotosGridMetrics

    nonisolated static func == (lhs: TVPhotoCell, rhs: TVPhotoCell) -> Bool {
        lhs.item == rhs.item && lhs.image === rhs.image
            && lhs.highlighted == rhs.highlighted && lhs.metrics == rhs.metrics
    }

    var body: some View {
        #if DEBUG
        let _ = TVPhotosPerf.shared.tick("cardBody")
        #endif
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.white.opacity(0.08)
                if let item {
                    Image(systemName: TVPhotosGridWindow.placeholderSymbol(for: item.kind))
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: metrics.cellWidth, height: metrics.cellHeight)
        .overlay(alignment: .bottomLeading) {
            if let item, let badge = TVPhotosGridWindow.durationBadge(kind: item.kind, duration: item.duration) {
                Text(badge)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(10)
            }
        }
        .overlay(alignment: .topTrailing) {
            if item?.favorite == true {
                Image(systemName: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.45), in: Circle())
                    .padding(10)
            }
        }
        .clipShape(shape)
        .overlay {
            if highlighted {
                shape.stroke(Color.white, lineWidth: 5)
            }
        }
        .scaleEffect(highlighted ? 1.08 : 1)
        .shadow(color: .black.opacity(highlighted ? 0.45 : 0), radius: highlighted ? 14 : 0, y: highlighted ? 8 : 0)
        .animation(.easeOut(duration: 0.15), value: highlighted)
    }
}

// MARK: - Grid logic

/// Column count, badge and symbol rules of the Photos grid.
enum TVPhotosGridWindow {
    static let columns = 6
    static func placeholderSymbol(for kind: MediaIndexItem.Kind) -> String {
        switch kind {
        case .video: return "video"
        case .live: return "livephoto"
        case .raw: return "camera.aperture"
        case .screenshot: return "camera.viewfinder"
        case .pano360: return "globe.americas"
        case .panorama: return "pano"
        case .photo: return "photo"
        }
    }

    /// "m:ss" or "h:mm:ss" for videos with a positive duration, else nil.
    static func durationBadge(kind: MediaIndexItem.Kind, duration: Double?) -> String? {
        guard kind == .video, let duration, duration > 0 else { return nil }
        let total = Int(duration.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", seconds))"
        }
        return "\(minutes):\(String(format: "%02d", seconds))"
    }

    static func progressMessage(scanningSourceName: String?) -> String {
        if let name = scanningSourceName {
            return "Scanning \(name)…"
        }
        return "Syncing your photo library…"
    }
}
