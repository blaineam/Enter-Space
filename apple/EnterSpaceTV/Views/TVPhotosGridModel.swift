//
//  TVPhotosGridModel.swift
//  EnterSpaceTV
//
//  State behind the windowed tvOS Photos grid. Holds only what is near the
//  focused row:
//    * `window`: the rows that exist as views (TVPhotosRowWindow),
//    * one `TVPhotosRowState` per cell row in the window. A row view observes
//      its own state and nothing else, so a thumbnail arriving redraws six
//      cells, not the grid,
//    * item pages for the window (paged store queries, LRU-evicted),
//    * decoded thumbnails under a byte cap (TVPhotosThumbBudget), loaded
//      nearest-first with a small concurrency limit and released when their
//      row falls out of range.
//  The view publishes exactly two things: the layout and the row window.
//

import SwiftUI
import Combine
import UIKit

/// What one cell row shows. Observed by that row's view only.
@MainActor
final class TVPhotosRowState: ObservableObject {
    let row: Int
    /// Cells the row has (placeholders render until `items` arrives).
    @Published var expectedCount: Int
    @Published var items: [MediaIndexItem] = []
    @Published var thumbs: [String: UIImage] = [:]
    /// Bumped to ask the row view to take focus (month jump, re-anchoring
    /// after the library changed under the focused row).
    @Published var focusRequest = 0
    /// The last request the row view acted on, so a view that is rebuilt
    /// does not act on an old one again.
    var handledFocusRequest = 0

    init(row: Int, expectedCount: Int) {
        self.row = row
        self.expectedCount = expectedCount
    }
}

/// Column the user is on, shared by all rows so moving up and down keeps the
/// column. A plain reference: nothing observes it.
@MainActor
final class TVPhotosColumnMemory {
    var column = 0
}

@MainActor
final class TVPhotosGridModel: ObservableObject {

    /// Where items and thumbnails come from (the coordinator in the app,
    /// stubs in tests).
    struct DataSource {
        var items: (_ sectionID: String, _ offset: Int, _ limit: Int) async -> [MediaIndexItem]
        var thumbnail: (MediaIndexItem) async -> UIImage?
        /// Starts a cancellable background warm-up of a page's thumbnails.
        var prefetch: ([MediaIndexItem]) -> Task<Void, Never>?
    }

    /// Hard cap on decoded grid thumbnails.
    nonisolated static let thumbnailCapBytes = 72 * 1024 * 1024

    @Published private(set) var layout = TVPhotosGridLayout.empty
    @Published private(set) var window: Range<Int> = 0..<0
    /// Rows kept alive around the row that HAS the focus while the focus is
    /// being handed to a row somewhere else (month jump, or the library
    /// changing under the focused row). The focused view must not disappear
    /// before the target takes over: when it did, the focus engine fell
    /// back to the filter chips and the tab scrolled to the top.
    @Published private(set) var departingWindow: Range<Int>?

    let columnMemory = TVPhotosColumnMemory()
    private(set) var focusRow = 0
    /// True while one of the grid's rows holds the focus.
    private(set) var gridHasFocus = false

    private let source: DataSource
    private var reloadToken: Int?

    private var rowStates: [Int: TVPhotosRowState] = [:]

    private var pages: [TVPhotosPageKey: [MediaIndexItem]] = [:]
    /// Loaded pages whose contents predate the last reload. Still shown, and
    /// re-queried when the window needs them.
    private var stalePages: Set<TVPhotosPageKey> = []
    private var pageTasks: [TVPhotosPageKey: Task<Void, Never>] = [:]
    private var prefetchTasks: [TVPhotosPageKey: Task<Void, Never>] = [:]
    private var pageLRU = TVPhotosPageLRU()

    private var images: [String: UIImage] = [:]
    private var budget: TVPhotosThumbBudget
    private var wantedThumbs: [String: (item: MediaIndexItem, row: Int)] = [:]
    private var thumbTasks: [String: Task<Void, Never>] = [:]
    /// Thumbnails that failed since the last reload; not retried until then.
    private var failedThumbs: Set<String> = []
    private var thumbnailFlushScheduled = false
    /// Thumbnails the byte cap turned away at the current focus row. Not
    /// requested again until the focus moves.
    private var overBudgetThumbs: Set<String> = []

    init(source: DataSource, thumbnailCapBytes: Int = TVPhotosGridModel.thumbnailCapBytes) {
        self.source = source
        self.budget = TVPhotosThumbBudget(capBytes: thumbnailCapBytes)
    }

    /// The row ranges that exist as views, top to bottom, never overlapping.
    var segments: [Range<Int>] {
        guard let departing = departingWindow, !departing.isEmpty else { return [window] }
        if departing.overlaps(window) || departing.upperBound == window.lowerBound
            || window.upperBound == departing.lowerBound {
            return [min(departing.lowerBound, window.lowerBound)
                        ..< max(departing.upperBound, window.upperBound)]
        }
        return departing.lowerBound < window.lowerBound ? [departing, window] : [window, departing]
    }

    /// Row a focus hand-over is aiming at, and how often it has been asked.
    private var transferTarget: Int?
    private var transferTask: Task<Void, Never>?

    // MARK: - Inspection (tests, perf log)

    var residentPageCount: Int { pages.count }
    var residentItemCount: Int { pages.values.reduce(0) { $0 + $1.count } }
    var residentThumbnailCount: Int { images.count }
    var residentThumbnailBytes: Int { budget.totalBytes }
    var rowStateCount: Int { rowStates.count }
    var activeThumbnailLoads: Int { thumbTasks.count }

    func rowState(for row: Int) -> TVPhotosRowState? { rowStates[row] }

    // MARK: - Library changes

    /// Adopt the coordinator's sections. `reloadToken` moving means the
    /// index contents changed (merge, filter), so loaded pages are re-queried.
    func update(sections: [TimelineSection], reloadToken: Int) {
        let fresh = TVPhotosGridLayout(
            sections: sections.map { (id: $0.id, title: $0.title, itemCount: $0.itemCount) },
            columns: TVPhotosGridWindow.columns)
        let tokenChanged = self.reloadToken != nil && self.reloadToken != reloadToken
        self.reloadToken = reloadToken
        guard fresh != layout || tokenChanged else { return }

        let anchor = layout.anchor(forRow: focusRow)
        let previousFocusRow = focusRow
        layout = fresh
        // Row indices may now mean different photos. Blank the rows; the
        // window pass below refills them from the loaded pages in the same
        // turn, so nothing flashes when the pages are still valid.
        for state in rowStates.values where !state.items.isEmpty {
            state.items = []
        }

        if tokenChanged {
            for task in pageTasks.values { task.cancel() }
            pageTasks.removeAll()
            stalePages = Set(pages.keys)
            failedThumbs.removeAll()
            overBudgetThumbs.removeAll()
        }

        let anchored = anchor.flatMap { fresh.globalRow(sectionID: $0.sectionID, itemIndex: $0.itemIndex) }
        let target = anchored ?? fresh.nearestCellRow(to: previousFocusRow) ?? 0
        if gridHasFocus, target != previousFocusRow, fresh.isCellRow(previousFocusRow) {
            // The photos under the focus moved to another row index. Keep
            // the focused view until the row now showing them takes over.
            beginFocusTransfer(from: previousFocusRow, to: target)
        } else {
            endFocusTransfer()
            focusRow = target
            applyWindow()
            if gridHasFocus, target != previousFocusRow { requestFocus(row: target) }
        }
    }

    // MARK: - Focus

    func focusChanged(row: Int, focused: Bool) {
        if focused {
            gridHasFocus = true
            if transferTarget != nil {
                // Either the hand-over landed, or the user moved on their
                // own; both end it.
                endFocusTransfer()
            } else if row == focusRow {
                return
            }
            focusRow = row
            overBudgetThumbs.removeAll()
            applyWindow()
        } else if row == focusRow, transferTarget == nil {
            gridHasFocus = false
        }
    }

    /// Move to the first row of the next month (wraps at the end).
    func jumpToNextSection(from row: Int) {
        guard let target = layout.firstRowOfNextSection(after: row) else { return }
        beginFocusTransfer(from: row, to: target)
    }

    /// The grid was scrolled to `offset` while none of its rows has the
    /// focus (the system scrolling it, not the user moving in it). Build
    /// the rows there if they are not built, so it never shows an empty
    /// stretch. With the focus in the grid the window follows the focus
    /// and this does nothing.
    func scrolled(toOffset offset: CGFloat, metrics: TVPhotosGridMetrics) {
        guard !gridHasFocus, transferTarget == nil,
              let top = layout.row(atOffset: offset, metrics: metrics) else { return }
        // About five rows are on screen; act only when most are missing.
        let visible = top..<min(layout.totalRows, top + 5)
        guard !window.contains(visible.lowerBound) || !window.contains(visible.upperBound - 1) else { return }
        focusRow = layout.nearestCellRow(to: top + 2) ?? top
        applyWindow()
    }

    /// Move to the first row of a month chosen in the Jump To picker. The
    /// focus is usually on the picker's button, not in the grid, so there
    /// may be no row to keep alive; the request is still retried until the
    /// row takes focus.
    func jump(toSectionID sectionID: String) {
        guard let target = layout.globalRow(sectionID: sectionID, itemIndex: 0) else { return }
        beginFocusTransfer(from: gridHasFocus ? focusRow : nil, to: target)
    }

    /// The month holding the focused row.
    var focusedSectionID: String? {
        layout.anchor(forRow: focusRow)?.sectionID
    }

    /// Build the rows around `target` while keeping the rows around `origin`
    /// (which holds the focus), then ask the target row to take focus until
    /// it does. If it never does, the target rows are dropped and the user
    /// is left where they were.
    private func beginFocusTransfer(from origin: Int?, to target: Int) {
        transferTask?.cancel()
        transferTarget = target
        departingWindow = origin.map {
            TVPhotosRowWindow.range(focusRow: $0, totalRows: layout.totalRows)
        }
        focusRow = target
        overBudgetThumbs.removeAll()
        applyWindow()
        let attempts = focusTransferAttempts
        let pause = focusTransferRetryNanoseconds
        transferTask = Task { @MainActor [weak self] in
            for _ in 0..<attempts {
                await Task.yield()
                guard let self, !Task.isCancelled, self.transferTarget == target else { return }
                self.rowStates[target]?.focusRequest += 1
                try? await Task.sleep(nanoseconds: pause)
            }
            guard let self, !Task.isCancelled, self.transferTarget == target else { return }
            // The target never took focus: go back to where the focus is.
            self.transferTarget = nil
            self.transferTask = nil
            self.departingWindow = nil
            // With no row to go back to, the target rows simply stay built.
            guard let origin else { return }
            self.focusRow = self.layout.nearestCellRow(to: origin) ?? 0
            self.applyWindow()
        }
    }

    private func endFocusTransfer() {
        transferTask?.cancel()
        transferTask = nil
        transferTarget = nil
        departingWindow = nil
    }

    /// How long a hand-over keeps asking: 30 tries, 100 ms apart.
    var focusTransferAttempts = 30
    var focusTransferRetryNanoseconds: UInt64 = 100_000_000

    /// Ask the row view for `row` to take focus once it exists.
    func requestFocus(row: Int) {
        Task { @MainActor [weak self] in
            // One turn later, so the row view built by the window change is
            // in the hierarchy before it is asked to take focus.
            await Task.yield()
            self?.rowStates[row]?.focusRequest += 1
        }
    }

    // MARK: - Viewer

    /// The item under a selected cell, as its month and offset in it.
    func selection(row: Int, column: Int) -> TVPhotosGridLayout.Anchor? {
        guard case .cells(let span, let firstItem, let count) = layout.row(at: row),
              column >= 0, column < count else { return nil }
        return .init(sectionID: layout.spans[span].id, itemIndex: firstItem + column)
    }

    // MARK: - Window

    private func applyWindow() {
        let fresh = TVPhotosRowWindow.range(focusRow: focusRow, totalRows: layout.totalRows)

        if let departing = departingWindow {
            // Clamp to the current layout; drop it once it adds nothing.
            let clamped = departing.clamped(to: 0..<layout.totalRows)
            departingWindow = clamped.isEmpty || fresh.contains(clamped.lowerBound)
                && fresh.contains(clamped.upperBound - 1) ? nil : clamped
        }
        let built = [fresh] + (departingWindow.map { [$0] } ?? [])
        func inBuilt(_ row: Int) -> Bool { built.contains { $0.contains(row) } }

        // Row states: one per cell row that exists as a view, nothing else.
        for row in rowStates.keys where !inBuilt(row) || !layout.isCellRow(row) {
            rowStates[row] = nil
        }
        for row in built.joined() {
            guard case .cells(_, _, let count) = layout.row(at: row) else { continue }
            if let state = rowStates[row] {
                if state.expectedCount != count { state.expectedCount = count }
            } else {
                rowStates[row] = TVPhotosRowState(row: row, expectedCount: count)
            }
        }

        // Pages: load what the window needs, drop what it left behind.
        let required = built.flatMap { TVPhotosPaging.requiredPages(layout: layout, window: $0) }
        for key in required {
            pageLRU.touch(key)
            if (pages[key] == nil || stalePages.contains(key)), pageTasks[key] == nil {
                loadPage(key)
            }
        }
        let requiredSet = Set(required)
        for (key, task) in pageTasks where !requiredSet.contains(key) {
            task.cancel()
            pageTasks[key] = nil
        }
        for key in pageLRU.evict(keeping: requiredSet, maxSpare: TVPhotosPaging.maxSparePages) {
            pages[key] = nil
            stalePages.remove(key)
            prefetchTasks[key]?.cancel()
            prefetchTasks[key] = nil
        }
        // Pages that were loading for a window we left never reached the LRU.
        for key in pages.keys where !pageLRU.order.contains(key) {
            pages[key] = nil
        }

        // Thumbnails: release the ones whose rows are now far away.
        // (Not during a hand-over: two separate row ranges are in use.)
        if departingWindow == nil {
            let keep = TVPhotosRowWindow.thumbnailKeepRange(window: fresh, totalRows: layout.totalRows)
            for id in budget.trim(keepingRows: keep) {
                images[id] = nil
            }
        }

        fillRows()
        if window != fresh { window = fresh }
        pumpThumbnails()
    }

    private func loadPage(_ key: TVPhotosPageKey) {
        pageTasks[key] = Task { [weak self] in
            guard let self else { return }
            let items = await self.source.items(
                key.sectionID, key.page * TVPhotosPaging.pageSize, TVPhotosPaging.pageSize)
            guard !Task.isCancelled else { return }
            self.pageTasks[key] = nil
            self.pages[key] = items
            self.stalePages.remove(key)
            self.pageLRU.touch(key)
            self.prefetchTasks[key]?.cancel()
            self.prefetchTasks[key] = self.source.prefetch(items)
            self.fillRows()
            self.pumpThumbnails()
        }
    }

    /// Give every row in the window its items and whatever thumbnails are
    /// already decoded, and work out which thumbnails still need loading.
    private func fillRows() {
        var wanted: [String: (item: MediaIndexItem, row: Int)] = [:]
        for (row, state) in rowStates {
            guard case .cells(let span, let firstItem, let count) = layout.row(at: row) else { continue }
            let key = TVPhotosPageKey(sectionID: layout.spans[span].id,
                                      page: firstItem / TVPhotosPaging.pageSize)
            guard let page = pages[key] else { continue }
            let start = firstItem % TVPhotosPaging.pageSize
            let slice = start < page.count ? Array(page[start..<min(page.count, start + count)]) : []
            if state.items != slice { state.items = slice }

            var thumbs: [String: UIImage] = [:]
            for item in slice {
                if let image = images[item.id] {
                    thumbs[item.id] = image
                    budget.touch(id: item.id, row: row)
                } else if !failedThumbs.contains(item.id), !overBudgetThumbs.contains(item.id) {
                    wanted[item.id] = (item, row)
                }
            }
            if state.thumbs.count != thumbs.count
                || !thumbs.allSatisfy({ state.thumbs[$0.key] === $0.value }) {
                state.thumbs = thumbs
            }
        }
        wantedThumbs = wanted
        // Loads for cells that left the window are abandoned.
        for (id, task) in thumbTasks where wanted[id] == nil {
            task.cancel()
            thumbTasks[id] = nil
        }
    }

    private func pumpThumbnails() {
        let next = TVPhotosThumbQueue.next(
            wanted: wantedThumbs.map { (id: $0.key, row: $0.value.row) },
            active: Set(thumbTasks.keys),
            focusRow: focusRow)
        for id in next {
            guard let entry = wantedThumbs[id] else { continue }
            let item = entry.item
            thumbTasks[id] = Task { [weak self] in
                guard let self else { return }
                let image = await self.source.thumbnail(item)
                guard !Task.isCancelled else { return }
                self.thumbTasks[id] = nil
                self.finishThumbnail(id: id, image: image)
                self.pumpThumbnails()
            }
        }
    }

    private func finishThumbnail(id: String, image: UIImage?) {
        // The cell left the window while this was loading: drop the result.
        guard let entry = wantedThumbs.removeValue(forKey: id) else { return }
        guard let image else {
            failedThumbs.insert(id)
            return
        }
        images[id] = image
        for evicted in budget.insert(id: id, row: entry.row, cost: Self.byteCost(of: image),
                                     focusRow: focusRow) {
            images[evicted] = nil
        }
        guard images[id] != nil else {
            overBudgetThumbs.insert(id)
            return
        }
        scheduleThumbnailFlush()
    }

    /// Thumbnails that finish in the same main-queue turn reach their rows
    /// in one pass, so a row redraws once, not once per thumbnail.
    private func scheduleThumbnailFlush() {
        guard !thumbnailFlushScheduled else { return }
        thumbnailFlushScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            self.thumbnailFlushScheduled = false
            self.fillRows()
        }
    }

    static func byteCost(of image: UIImage) -> Int {
        if let cg = image.cgImage { return cg.bytesPerRow * cg.height }
        return Int(image.size.width * image.scale * image.size.height * image.scale) * 4
    }
}
