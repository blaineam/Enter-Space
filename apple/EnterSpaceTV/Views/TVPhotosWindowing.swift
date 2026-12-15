//
//  TVPhotosWindowing.swift
//  EnterSpaceTV
//
//  Pure windowing rules behind the tvOS Photos grid. No SwiftUI, no store:
//  everything here is a value type so the rules can be unit-tested.
//
//  The grid is a flat list of fixed-height ROWS (a month header row, then
//  that month's cell rows of `columns` items each). Because every row has a
//  known height, the view only ever builds the rows in a small window around
//  the focused row and stands in for the rest with two spacers. Item pages
//  and decoded thumbnails follow the same window and are dropped when the
//  focus moves away.
//

import CoreGraphics
import Foundation

// MARK: - Layout

/// Row geometry of the whole library, derived from section item counts only.
nonisolated struct TVPhotosGridLayout: Equatable, Sendable {

    /// One month: a header row followed by `cellRows` rows of cells.
    nonisolated struct Span: Equatable, Sendable {
        let id: String
        let title: String
        let itemCount: Int
        /// Global row index of the month header.
        let headerRow: Int
        let cellRows: Int
        /// One past the month's last row.
        var endRow: Int { headerRow + 1 + cellRows }
    }

    nonisolated enum Row: Equatable, Sendable {
        case header(span: Int)
        /// `firstItem` is the offset inside the month; `count` is 1...columns.
        case cells(span: Int, firstItem: Int, count: Int)
    }

    /// A position that survives a layout change (months added or resized).
    nonisolated struct Anchor: Equatable, Sendable {
        let sectionID: String
        let itemIndex: Int
    }

    let columns: Int
    let spans: [Span]
    let totalRows: Int

    static let empty = TVPhotosGridLayout(sections: [], columns: 6)

    /// Sections with no items take no rows at all.
    init(sections: [(id: String, title: String, itemCount: Int)], columns: Int) {
        let columns = max(1, columns)
        var spans: [Span] = []
        var row = 0
        for section in sections where section.itemCount > 0 {
            let cellRows = (section.itemCount + columns - 1) / columns
            spans.append(Span(id: section.id, title: section.title, itemCount: section.itemCount,
                              headerRow: row, cellRows: cellRows))
            row += 1 + cellRows
        }
        self.columns = columns
        self.spans = spans
        self.totalRows = row
    }

    /// Items in the whole library.
    var totalItems: Int { spans.reduce(0) { $0 + $1.itemCount } }

    /// Position of an item counted from the start of the library.
    func ordinal(sectionID: String, itemIndex: Int) -> Int? {
        var before = 0
        for span in spans {
            if span.id == sectionID {
                guard itemIndex >= 0, itemIndex < span.itemCount else { return nil }
                return before + itemIndex
            }
            before += span.itemCount
        }
        return nil
    }

    /// The month and offset of the item at `ordinal`.
    func locate(ordinal: Int) -> Anchor? {
        guard ordinal >= 0 else { return nil }
        var before = 0
        for span in spans {
            if ordinal < before + span.itemCount {
                return Anchor(sectionID: span.id, itemIndex: ordinal - before)
            }
            before += span.itemCount
        }
        return nil
    }

    /// Index of the month holding `row` (binary search), or nil out of range.
    func spanIndex(containingRow row: Int) -> Int? {
        guard row >= 0, row < totalRows else { return nil }
        var low = 0
        var high = spans.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if spans[mid].headerRow <= row { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func row(at row: Int) -> Row? {
        guard let index = spanIndex(containingRow: row) else { return nil }
        let span = spans[index]
        if row == span.headerRow { return .header(span: index) }
        let firstItem = (row - span.headerRow - 1) * columns
        return .cells(span: index, firstItem: firstItem,
                      count: min(columns, span.itemCount - firstItem))
    }

    func isCellRow(_ row: Int) -> Bool {
        if case .cells = self.row(at: row) { return true }
        return false
    }

    /// The row showing item `itemIndex` of a month. An index past the end of
    /// a month that shrank lands on the month's last row.
    func globalRow(sectionID: String, itemIndex: Int) -> Int? {
        guard let span = spans.first(where: { $0.id == sectionID }) else { return nil }
        let index = min(max(itemIndex, 0), span.itemCount - 1)
        return span.headerRow + 1 + index / columns
    }

    /// The first item of a cell row (a header row anchors to its month's
    /// first item).
    func anchor(forRow row: Int) -> Anchor? {
        switch self.row(at: row) {
        case .header(let index):
            return Anchor(sectionID: spans[index].id, itemIndex: 0)
        case .cells(let index, let firstItem, _):
            return Anchor(sectionID: spans[index].id, itemIndex: firstItem)
        case nil:
            return nil
        }
    }

    /// The closest cell row to `row` (a header resolves to the row under it).
    func nearestCellRow(to row: Int) -> Int? {
        guard totalRows > 0 else { return nil }
        let clamped = min(max(row, 0), totalRows - 1)
        return isCellRow(clamped) ? clamped : clamped + 1
    }

    /// The next cell row below `row`, skipping month headers; nil at the end.
    func cellRow(after row: Int) -> Int? {
        var next = row + 1
        while next < totalRows {
            if isCellRow(next) { return next }
            next += 1
        }
        return nil
    }

    /// First cell row of the month after the one holding `row`, wrapping to
    /// the first month from the last one. Nil when there is only one month.
    func firstRowOfNextSection(after row: Int) -> Int? {
        guard spans.count > 1, let index = spanIndex(containingRow: row) else { return nil }
        return spans[(index + 1) % spans.count].headerRow + 1
    }

    /// Number of month headers among the rows in `range`.
    func headerCount(in range: Range<Int>) -> Int {
        let clamped = range.clamped(to: 0..<totalRows)
        guard !clamped.isEmpty,
              let first = spanIndex(containingRow: clamped.lowerBound),
              let last = spanIndex(containingRow: clamped.upperBound - 1) else { return 0 }
        // Months after `first` up to `last` all start inside the range; the
        // first one counts only when the range starts on its header.
        return (last - first) + (spans[first].headerRow == clamped.lowerBound ? 1 : 0)
    }

    /// The row at vertical offset `y` from the top of the grid (clamped to
    /// the first and last row), or nil for an empty grid.
    func row(atOffset y: CGFloat, metrics: TVPhotosGridMetrics) -> Int? {
        guard totalRows > 0 else { return nil }
        var low = 0
        var high = totalRows - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if height(of: 0..<mid, metrics: metrics) <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// Total height of the rows in `range`.
    func height(of range: Range<Int>, metrics: TVPhotosGridMetrics) -> CGFloat {
        let clamped = range.clamped(to: 0..<totalRows)
        let headers = headerCount(in: clamped)
        return CGFloat(headers) * metrics.headerHeight
            + CGFloat(clamped.count - headers) * metrics.rowHeight
    }
}

/// Fixed sizes of the grid for a given content width.
nonisolated struct TVPhotosGridMetrics: Equatable, Sendable {
    static let horizontalPadding: CGFloat = 48
    static let columnSpacing: CGFloat = 24
    /// Vertical room between rows so the focused cell's scale and shadow
    /// never clip against the rows above and below.
    static let rowSpacing: CGFloat = 32
    static let aspectRatio: CGFloat = 3.0 / 2.0

    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let rowHeight: CGFloat
    let headerHeight: CGFloat = 76

    init(contentWidth: CGFloat, columns: Int) {
        let columns = CGFloat(max(1, columns))
        let usable = contentWidth - 2 * Self.horizontalPadding - (columns - 1) * Self.columnSpacing
        cellWidth = max(40, (usable / columns).rounded(.down))
        cellHeight = (cellWidth / Self.aspectRatio).rounded(.down)
        rowHeight = cellHeight + Self.rowSpacing
    }
}

// MARK: - Row window

/// Which rows exist as views: the focused row and a margin either side.
nonisolated enum TVPhotosRowWindow {
    /// Rows the focus moves before the window follows. One: each move then
    /// builds one row and drops one. Moving four at a time built four rows
    /// in a single frame and dropped a frame on every fourth move.
    static let step = 1
    /// Rows kept above and below the focused step. About five rows fit on
    /// screen, so this leaves more than a screen of built rows either side.
    static let margin = 8
    /// Rows beyond the window whose decoded thumbnails may stay cached.
    static let thumbnailKeepMargin = 12

    static func range(focusRow: Int, totalRows: Int) -> Range<Int> {
        guard totalRows > 0 else { return 0..<0 }
        let focus = min(max(focusRow, 0), totalRows - 1)
        let stepStart = (focus / step) * step
        return max(0, stepStart - margin)..<min(totalRows, stepStart + step + margin)
    }

    /// The rows whose thumbnails are allowed to stay decoded.
    static func thumbnailKeepRange(window: Range<Int>, totalRows: Int) -> Range<Int> {
        max(0, window.lowerBound - thumbnailKeepMargin)
            ..< min(totalRows, window.upperBound + thumbnailKeepMargin)
    }
}

// MARK: - Item pages

nonisolated struct TVPhotosPageKey: Hashable, Sendable {
    let sectionID: String
    let page: Int
}

nonisolated enum TVPhotosPaging {
    /// Items per query. A multiple of the column count, so a row never
    /// straddles two pages.
    static let pageSize = 60
    /// Pages kept loaded beyond the ones the window needs.
    static let maxSparePages = 4

    /// The pages holding the cell rows inside `window`, top to bottom.
    static func requiredPages(layout: TVPhotosGridLayout, window: Range<Int>) -> [TVPhotosPageKey] {
        var keys: [TVPhotosPageKey] = []
        for row in window.clamped(to: 0..<layout.totalRows) {
            guard case .cells(let span, let firstItem, _) = layout.row(at: row) else { continue }
            let key = TVPhotosPageKey(sectionID: layout.spans[span].id, page: firstItem / pageSize)
            if keys.last != key { keys.append(key) }
        }
        return keys
    }
}

/// Least-recently-used order of loaded pages.
nonisolated struct TVPhotosPageLRU: Sendable {
    private(set) var order: [TVPhotosPageKey] = []

    mutating func touch(_ key: TVPhotosPageKey) {
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
        order.append(key)
    }

    mutating func remove(_ key: TVPhotosPageKey) {
        order.removeAll { $0 == key }
    }

    mutating func removeAll() {
        order.removeAll()
    }

    /// Drops the oldest pages the window no longer needs until at most
    /// `maxSpare` of them remain. Required pages are never dropped.
    mutating func evict(keeping required: Set<TVPhotosPageKey>, maxSpare: Int) -> [TVPhotosPageKey] {
        var spare = order.filter { !required.contains($0) }
        var evicted: [TVPhotosPageKey] = []
        while spare.count > max(0, maxSpare) {
            evicted.append(spare.removeFirst())
        }
        if !evicted.isEmpty {
            let gone = Set(evicted)
            order.removeAll { gone.contains($0) }
        }
        return evicted
    }
}

// MARK: - Thumbnail budget

/// Byte accounting for decoded grid thumbnails with a hard cap. When the cap
/// is exceeded the thumbnails farthest from the focused row go first.
nonisolated struct TVPhotosThumbBudget: Sendable {
    private nonisolated struct Entry: Sendable {
        var row: Int
        var cost: Int
        var tick: UInt64
    }

    let capBytes: Int
    private(set) var totalBytes = 0
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(capBytes: Int) {
        self.capBytes = max(0, capBytes)
    }

    var count: Int { entries.count }

    func contains(_ id: String) -> Bool { entries[id] != nil }

    /// Records a decoded thumbnail and returns the ids that must be released
    /// to get back under the cap, farthest from the focused row first. The
    /// new thumbnail is among them when it is the farthest one.
    mutating func insert(id: String, row: Int, cost: Int, focusRow: Int) -> [String] {
        clock += 1
        if let old = entries[id] { totalBytes -= old.cost }
        entries[id] = Entry(row: row, cost: max(0, cost), tick: clock)
        totalBytes += max(0, cost)

        var evicted: [String] = []
        while totalBytes > capBytes {
            guard let victim = entries.max(by: { a, b in
                let da = abs(a.value.row - focusRow)
                let db = abs(b.value.row - focusRow)
                // Farther is worse; at equal distance the older one goes.
                return da != db ? da < db : a.value.tick > b.value.tick
            }) else { break }
            remove(victim.key)
            evicted.append(victim.key)
        }
        return evicted
    }

    /// Moves a cached thumbnail to the row it is now shown in.
    mutating func touch(id: String, row: Int) {
        guard var entry = entries[id] else { return }
        clock += 1
        entry.row = row
        entry.tick = clock
        entries[id] = entry
    }

    /// Releases every thumbnail whose row is outside `rows`.
    mutating func trim(keepingRows rows: Range<Int>) -> [String] {
        let gone = entries.filter { !rows.contains($0.value.row) }.map(\.key)
        for id in gone { remove(id) }
        return gone
    }

    mutating func remove(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        totalBytes -= entry.cost
    }

    mutating func removeAll() {
        entries.removeAll()
        totalBytes = 0
    }
}

// MARK: - Thumbnail load order

nonisolated enum TVPhotosThumbQueue {
    /// Thumbnails decoding or downloading at once.
    static let maxConcurrent = 6

    /// The next ids to start, nearest the focused row first, given how many
    /// loads are already running.
    static func next(wanted: [(id: String, row: Int)], active: Set<String>, focusRow: Int,
                     maxConcurrent: Int = TVPhotosThumbQueue.maxConcurrent) -> [String] {
        let free = maxConcurrent - active.count
        guard free > 0 else { return [] }
        return wanted
            .filter { !active.contains($0.id) }
            .sorted {
                let da = abs($0.row - focusRow)
                let db = abs($1.row - focusRow)
                return da != db ? da < db : $0.id < $1.id
            }
            .prefix(free)
            .map(\.id)
    }
}

// MARK: - Jump index

/// The months of the library grouped by year, for the Jump To picker.
nonisolated enum TVPhotosJumpIndex {

    nonisolated struct Month: Equatable, Identifiable, Sendable {
        /// The timeline section id.
        let id: String
        let label: String
        let itemCount: Int
    }

    nonisolated struct Year: Equatable, Identifiable, Sendable {
        /// "2024", or "" for sections that are not a calendar month
        /// (photos with no date).
        let id: String
        let months: [Month]
        var itemCount: Int { months.reduce(0) { $0 + $1.itemCount } }
    }

    /// Year and month of a "month:YYYY-MM" section id.
    static func yearMonth(ofSectionID id: String) -> (year: Int, month: Int)? {
        guard id.hasPrefix("month:") else { return nil }
        let parts = id.dropFirst("month:".count).split(separator: "-")
        guard parts.count == 2, parts[0].count == 4,
              let year = Int(parts[0]), let month = Int(parts[1]), (1...12).contains(month) else { return nil }
        return (year, month)
    }

    /// Years in the order the sections come (newest first), each with its
    /// months in that same order. Empty sections are left out. Sections
    /// that are not a calendar month keep their own title and go in a last
    /// group with an empty year.
    static func years(sections: [(id: String, title: String, itemCount: Int)],
                      monthSymbols: [String]) -> [Year] {
        var order: [String] = []
        var byYear: [String: [Month]] = [:]
        var other: [Month] = []
        for section in sections where section.itemCount > 0 {
            if let (year, month) = yearMonth(ofSectionID: section.id), monthSymbols.count == 12 {
                let key = String(year)
                if byYear[key] == nil { order.append(key) }
                byYear[key, default: []].append(
                    Month(id: section.id, label: monthSymbols[month - 1], itemCount: section.itemCount))
            } else {
                other.append(Month(id: section.id, label: section.title, itemCount: section.itemCount))
            }
        }
        var out = order.map { Year(id: $0, months: byYear[$0] ?? []) }
        if !other.isEmpty { out.append(Year(id: "", months: other)) }
        return out
    }
}
