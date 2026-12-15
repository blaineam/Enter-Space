//
//  TVPhotosWindowingTests.swift
//  EnterSpaceTVTests
//
//  The rules that keep the Apple TV Photos grid small however large the
//  library is: row layout, the row window around the focus, item paging,
//  page eviction, the thumbnail byte cap and load order, and the grid model
//  that ties them together (driven with stub data, no store or network).
//

import Testing
import UIKit
@testable import EnterSpaceTV

// MARK: - Layout

@MainActor
struct TVPhotosGridLayoutTests {
    private func layout(_ counts: [Int], columns: Int = 6) -> TVPhotosGridLayout {
        TVPhotosGridLayout(
            sections: counts.enumerated().map { (id: "m\($0.offset)", title: "Month \($0.offset)", itemCount: $0.element) },
            columns: columns)
    }

    @Test func rowsAreAHeaderThenFullRowsThenTheRemainder() {
        let l = layout([13, 6])
        // m0: header, 6, 6, 1 → rows 0...3; m1: header, 6 → rows 4...5.
        #expect(l.totalRows == 6)
        #expect(l.row(at: 0) == .header(span: 0))
        #expect(l.row(at: 1) == .cells(span: 0, firstItem: 0, count: 6))
        #expect(l.row(at: 3) == .cells(span: 0, firstItem: 12, count: 1))
        #expect(l.row(at: 4) == .header(span: 1))
        #expect(l.row(at: 5) == .cells(span: 1, firstItem: 0, count: 6))
        #expect(l.row(at: 6) == nil)
        #expect(l.row(at: -1) == nil)
    }

    @Test func emptyMonthsTakeNoRows() {
        let l = layout([0, 5, 0])
        #expect(l.spans.map(\.id) == ["m1"])
        #expect(l.totalRows == 2)
        #expect(layout([]).totalRows == 0)
        #expect(layout([]).nearestCellRow(to: 0) == nil)
    }

    @Test func aFortyThousandItemLibraryIsDescribedWithoutItsItems() {
        let l = layout(Array(repeating: 1_000, count: 40))
        #expect(l.totalRows == 40 * (1 + 167))
        #expect(l.spanIndex(containingRow: 0) == 0)
        #expect(l.spanIndex(containingRow: 167) == 0)
        #expect(l.spanIndex(containingRow: 168) == 1)
        #expect(l.spanIndex(containingRow: l.totalRows - 1) == 39)
        #expect(l.row(at: l.totalRows - 1) == .cells(span: 39, firstItem: 996, count: 4))
    }

    @Test func anchorsSurviveMonthsBeingAddedAbove() {
        let before = layout([13, 6])
        let anchor = before.anchor(forRow: 3)
        #expect(anchor == .init(sectionID: "m0", itemIndex: 12))

        let after = TVPhotosGridLayout(
            sections: [(id: "new", title: "New", itemCount: 20), (id: "m0", title: "Month 0", itemCount: 13)],
            columns: 6)
        // "new": header + 4 rows → m0 header at row 5, item 12 on row 8.
        #expect(after.globalRow(sectionID: "m0", itemIndex: 12) == 8)
        #expect(after.globalRow(sectionID: "gone", itemIndex: 0) == nil)
        #expect(after.globalRow(sectionID: "m0", itemIndex: 500) == 8, "clamped to the month's last row")
        #expect(before.anchor(forRow: 0) == .init(sectionID: "m0", itemIndex: 0), "a header anchors to its first item")
    }

    @Test func movingBetweenRowsSkipsHeaders() {
        let l = layout([13, 6])
        #expect(l.cellRow(after: 3) == 5, "skips the month header on row 4")
        #expect(l.cellRow(after: 5) == nil)
        #expect(l.nearestCellRow(to: 0) == 1)
        #expect(l.nearestCellRow(to: 4) == 5)
        #expect(l.nearestCellRow(to: 99) == 5)
        #expect(l.firstRowOfNextSection(after: 2) == 5)
        #expect(l.firstRowOfNextSection(after: 5) == 1, "wraps from the last month to the first")
        #expect(layout([13]).firstRowOfNextSection(after: 1) == nil)
    }

    @Test func heightsCountHeadersAndRowsSeparately() {
        let l = layout([13, 6])
        let m = TVPhotosGridMetrics(contentWidth: 1920, columns: 6)
        #expect(l.headerCount(in: 0..<6) == 2)
        #expect(l.headerCount(in: 1..<4) == 0)
        #expect(l.headerCount(in: 1..<5) == 1)
        #expect(l.headerCount(in: 4..<4) == 0)
        #expect(l.height(of: 0..<6, metrics: m) == 2 * m.headerHeight + 4 * m.rowHeight)
        #expect(l.height(of: 0..<0, metrics: m) == 0)
        // Spacer above + window + spacer below is always the whole grid.
        let total = l.height(of: 0..<l.totalRows, metrics: m)
        for split in 0...l.totalRows {
            #expect(l.height(of: 0..<split, metrics: m) + l.height(of: split..<l.totalRows, metrics: m) == total)
        }
    }

    @Test func offsetsMapBackToRows() {
        let l = layout([13, 6])  // header, 3 rows, header, 1 row
        let m = TVPhotosGridMetrics(contentWidth: 1920, columns: 6)
        #expect(l.row(atOffset: 0, metrics: m) == 0)
        #expect(l.row(atOffset: m.headerHeight - 1, metrics: m) == 0)
        #expect(l.row(atOffset: m.headerHeight, metrics: m) == 1)
        #expect(l.row(atOffset: m.headerHeight + 2.5 * m.rowHeight, metrics: m) == 3)
        #expect(l.row(atOffset: m.headerHeight + 3 * m.rowHeight, metrics: m) == 4, "the second month's header")
        #expect(l.row(atOffset: 1_000_000, metrics: m) == 5, "clamped to the last row")
        #expect(l.row(atOffset: -50, metrics: m) == 0)
        #expect(layout([]).row(atOffset: 0, metrics: m) == nil)
        // Round trip across a large library.
        let big = layout(Array(repeating: 1_000, count: 40))
        for row in stride(from: 0, to: big.totalRows, by: 97) {
            let y = big.height(of: 0..<row, metrics: m)
            #expect(big.row(atOffset: y, metrics: m) == row)
            #expect(big.row(atOffset: y + 1, metrics: m) == row)
        }
    }

    @Test func sixCellsFillTheTVWidth() {
        let m = TVPhotosGridMetrics(contentWidth: 1920, columns: 6)
        #expect(m.cellWidth == 284)
        #expect(m.cellHeight == 189)
        #expect(m.rowHeight == 221)
        #expect(6 * m.cellWidth + 5 * TVPhotosGridMetrics.columnSpacing + 2 * TVPhotosGridMetrics.horizontalPadding <= 1920)
    }
}

// MARK: - Row window

@MainActor
struct TVPhotosRowWindowTests {
    private typealias W = TVPhotosRowWindow

    @Test func theWindowIsBoundedHoweverManyRowsThereAre() {
        let total = 6_720
        for focus in stride(from: 0, to: total, by: 37) {
            let window = W.range(focusRow: focus, totalRows: total)
            #expect(window.contains(focus))
            #expect(window.count <= W.step + 2 * W.margin)
            #expect(window.lowerBound >= 0 && window.upperBound <= total)
        }
    }

    @Test func theWindowFollowsTheFocusOneRowAtATime() {
        let total = 1_000
        #expect(W.range(focusRow: 100, totalRows: total) == 92..<109)
        #expect(W.range(focusRow: 101, totalRows: total) == 93..<110)
        // One row in, one row out.
        let a = Set(W.range(focusRow: 100, totalRows: total))
        let b = Set(W.range(focusRow: 101, totalRows: total))
        #expect(b.subtracting(a) == [109] && a.subtracting(b) == [92])
    }

    @Test func thereIsAlwaysABuiltRowAboveAndBelowTheFocus() {
        let total = 500
        for focus in 1..<(total - 1) {
            let window = W.range(focusRow: focus, totalRows: total)
            #expect(window.contains(focus - 1) && window.contains(focus + 1))
        }
    }

    @Test func edgesAndEmptyLibrariesClamp() {
        #expect(W.range(focusRow: 0, totalRows: 0) == 0..<0)
        #expect(W.range(focusRow: 0, totalRows: 5) == 0..<5)
        #expect(W.range(focusRow: -3, totalRows: 100) == 0..<9)
        #expect(W.range(focusRow: 999, totalRows: 100) == 91..<100)
        #expect(W.thumbnailKeepRange(window: 92..<112, totalRows: 1_000) == 80..<124)
        #expect(W.thumbnailKeepRange(window: 0..<12, totalRows: 20) == 0..<20)
    }
}

// MARK: - Paging

@MainActor
struct TVPhotosPagingTests {
    private func key(_ section: String, _ page: Int) -> TVPhotosPageKey {
        TVPhotosPageKey(sectionID: section, page: page)
    }

    @Test func aRowNeverStraddlesTwoPages() {
        #expect(TVPhotosPaging.pageSize % TVPhotosGridWindow.columns == 0)
    }

    @Test func theWindowNeedsOnlyThePagesItsRowsFallIn() {
        let l = TVPhotosGridLayout(
            sections: [(id: "a", title: "A", itemCount: 1_000), (id: "b", title: "B", itemCount: 10)],
            columns: 6)
        // Rows 1...10 hold items 0..<60 (page 0); row 11 starts page 1.
        #expect(TVPhotosPaging.requiredPages(layout: l, window: 0..<11) == [key("a", 0)])
        #expect(TVPhotosPaging.requiredPages(layout: l, window: 8..<24) == [key("a", 0), key("a", 1), key("a", 2)])
        // The end of month a (167 rows) and the start of month b.
        #expect(TVPhotosPaging.requiredPages(layout: l, window: 165..<172) == [key("a", 16), key("b", 0)])
        #expect(TVPhotosPaging.requiredPages(layout: l, window: 0..<0).isEmpty)
    }

    @Test func oldPagesAreDroppedOldestFirstAndRequiredOnesNever() {
        var lru = TVPhotosPageLRU()
        for page in 0..<10 { lru.touch(key("a", page)) }
        lru.touch(key("a", 0))  // most recent again

        let required: Set = [key("a", 8), key("a", 9)]
        let evicted = lru.evict(keeping: required, maxSpare: 4)
        #expect(evicted == [key("a", 1), key("a", 2), key("a", 3), key("a", 4)])
        #expect(Set(lru.order) == [key("a", 0), key("a", 5), key("a", 6), key("a", 7), key("a", 8), key("a", 9)])

        // Required pages stay even when they are the oldest and over the limit.
        var tight = TVPhotosPageLRU()
        for page in 0..<6 { tight.touch(key("b", page)) }
        #expect(tight.evict(keeping: Set((0..<6).map { key("b", $0) }), maxSpare: 0).isEmpty)
        #expect(tight.evict(keeping: [], maxSpare: 0).count == 6)
        #expect(tight.order.isEmpty)
    }
}

// MARK: - Thumbnail budget

@MainActor
struct TVPhotosThumbBudgetTests {

    @Test func theCapIsNeverExceeded() {
        var budget = TVPhotosThumbBudget(capBytes: 1_000)
        for i in 0..<200 {
            _ = budget.insert(id: "t\(i)", row: i, cost: 90, focusRow: i)
            #expect(budget.totalBytes <= 1_000)
        }
        #expect(budget.count == 11)
    }

    @Test func theFarthestThumbnailsFromTheFocusGoFirst() {
        var budget = TVPhotosThumbBudget(capBytes: 300)
        #expect(budget.insert(id: "near", row: 10, cost: 100, focusRow: 10).isEmpty)
        #expect(budget.insert(id: "far", row: 90, cost: 100, focusRow: 10).isEmpty)
        #expect(budget.insert(id: "mid", row: 30, cost: 100, focusRow: 10).isEmpty)
        #expect(budget.insert(id: "new", row: 11, cost: 100, focusRow: 10) == ["far"])
        #expect(budget.insert(id: "newer", row: 12, cost: 100, focusRow: 10) == ["mid"])
        #expect(budget.contains("near") && budget.contains("new") && budget.contains("newer"))
    }

    @Test func atEqualDistanceTheOlderOneGoes() {
        var budget = TVPhotosThumbBudget(capBytes: 200)
        _ = budget.insert(id: "old", row: 5, cost: 100, focusRow: 0)
        _ = budget.insert(id: "young", row: 5, cost: 100, focusRow: 0)
        #expect(budget.insert(id: "third", row: 1, cost: 100, focusRow: 0) == ["old"])
    }

    @Test func aThumbnailLargerThanTheCapIsRefused() {
        var budget = TVPhotosThumbBudget(capBytes: 100)
        _ = budget.insert(id: "a", row: 0, cost: 60, focusRow: 0)
        #expect(budget.insert(id: "huge", row: 0, cost: 500, focusRow: 0) == ["a", "huge"])
        #expect(budget.totalBytes == 0 && budget.count == 0)
        // A far thumbnail never pushes out a nearer one.
        _ = budget.insert(id: "near", row: 1, cost: 100, focusRow: 0)
        #expect(budget.insert(id: "far", row: 50, cost: 100, focusRow: 0) == ["far"])
        #expect(budget.contains("near"))
    }

    @Test func reinsertingReplacesTheCostAndTrimReleasesFarRows() {
        var budget = TVPhotosThumbBudget(capBytes: 1_000)
        _ = budget.insert(id: "a", row: 1, cost: 100, focusRow: 0)
        _ = budget.insert(id: "a", row: 1, cost: 40, focusRow: 0)
        #expect(budget.totalBytes == 40)
        _ = budget.insert(id: "b", row: 50, cost: 100, focusRow: 0)
        _ = budget.insert(id: "c", row: 200, cost: 100, focusRow: 0)

        budget.touch(id: "c", row: 3)  // now shown near the top
        budget.touch(id: "missing", row: 3)
        #expect(Set(budget.trim(keepingRows: 0..<20)) == ["b"])
        #expect(budget.totalBytes == 140)
        budget.remove("a")
        #expect(budget.totalBytes == 100)
        budget.removeAll()
        #expect(budget.totalBytes == 0 && budget.count == 0)
    }

    @Test func loadsStartNearestTheFocusAndRespectTheLimit() {
        let wanted = [(id: "far", row: 40), (id: "near", row: 11), (id: "here", row: 10), (id: "above", row: 8)]
        #expect(TVPhotosThumbQueue.next(wanted: wanted, active: [], focusRow: 10, maxConcurrent: 2) == ["here", "near"])
        #expect(TVPhotosThumbQueue.next(wanted: wanted, active: ["here"], focusRow: 10, maxConcurrent: 3) == ["near", "above"])
        #expect(TVPhotosThumbQueue.next(wanted: wanted, active: ["a", "b"], focusRow: 10, maxConcurrent: 2).isEmpty)
    }
}

// MARK: - Viewer paging and slideshow rules

@MainActor
struct TVPhotosViewerTests {
    private func layout(_ counts: [Int]) -> TVPhotosGridLayout {
        TVPhotosGridLayout(
            sections: counts.enumerated().map { (id: "m\($0.offset)", title: "M", itemCount: $0.element) },
            columns: 6)
    }

    @Test func ordinalsCountAcrossMonths() {
        let l = layout([10, 0, 5, 7])
        #expect(l.totalItems == 22)
        #expect(l.ordinal(sectionID: "m0", itemIndex: 9) == 9)
        #expect(l.ordinal(sectionID: "m2", itemIndex: 0) == 10)
        #expect(l.ordinal(sectionID: "m3", itemIndex: 6) == 21)
        #expect(l.ordinal(sectionID: "m3", itemIndex: 7) == nil)
        #expect(l.ordinal(sectionID: "m1", itemIndex: 0) == nil, "an empty month has no items")
        for ordinal in 0..<22 {
            let place = l.locate(ordinal: ordinal)!
            #expect(l.ordinal(sectionID: place.sectionID, itemIndex: place.itemIndex) == ordinal)
        }
        #expect(l.locate(ordinal: 22) == nil && l.locate(ordinal: -1) == nil)
    }

    @Test func theViewerCountsTheWholeLibraryAndLoadsAPageAtATime() async {
        var requests: [String] = []
        let source = TVPhotosViewerSource(layout: layout([1_000, 30, 34_000])) { sectionID, offset, limit in
            requests.append("\(sectionID)@\(offset)")
            return (offset..<offset + limit).map {
                MediaIndexItem(id: "\(sectionID)-\($0)", remote: "nas", path: "\(sectionID)/\($0).jpg", kind: .photo, size: 1)
            }
        }
        #expect(source.count == 35_030)
        #expect(await source.item(at: 184)?.id == "m0-184")
        #expect(await source.item(at: 185)?.id == "m0-185")
        #expect(requests == ["m0@180"], "neighbours come from the same page")
        #expect(await source.item(at: 1_000)?.id == "m1-0")
        #expect(await source.item(at: 35_029)?.id == "m2-33999")
        #expect(await source.item(at: 35_030) == nil)
        #expect(await source.item(at: -1) == nil)
        for ordinal in stride(from: 2_000, to: 30_000, by: 500) { _ = await source.item(at: ordinal) }
        #expect(source.residentPageCount <= 3, "pages behind the viewer are dropped")
    }

    @Test func aFixedListIsPagedThroughAsGiven() async {
        let items = (0..<3).map { MediaIndexItem(id: "s\($0)", remote: "nas", path: "\($0).jpg", kind: .photo, size: 1) }
        let source = TVPhotosViewerSource(items: items)
        #expect(source.count == 3)
        #expect(await source.item(at: 2)?.id == "s2")
        #expect(await source.item(at: 3) == nil)
    }

    @Test func theSlideshowWalksForwardAndBackAndWraps() {
        typealias R = TVSlideshowRules
        #expect(R.nextIndex(after: 3, count: 10, shuffle: false) == 4)
        #expect(R.nextIndex(after: 9, count: 10, shuffle: false) == 0)
        #expect(R.previousIndex(before: 0, count: 10) == 9)
        #expect(R.previousIndex(before: 4, count: 10) == 3)
        #expect(R.nextIndex(after: 0, count: 1, shuffle: true) == 0)
        #expect(R.previousIndex(before: 0, count: 1) == 0)
    }

    @Test func thePhotosEitherSideAreLoadedAhead() {
        typealias R = TVSlideshowRules
        #expect(R.neighbours(of: 5, count: 10, shuffling: false) == [6, 4], "next first")
        #expect(R.neighbours(of: 0, count: 10, shuffling: false) == [1, 9], "wraps")
        #expect(R.neighbours(of: 9, count: 10, shuffling: false) == [0, 8])
        #expect(R.neighbours(of: 0, count: 2, shuffling: false) == [1], "two items: the other one, once")
        #expect(R.neighbours(of: 0, count: 1, shuffling: false).isEmpty)
        #expect(R.neighbours(of: 5, count: 10, shuffling: true).isEmpty, "a random next slide cannot be loaded ahead")
    }

    @Test func shuffleNeverRepeatsTheCurrentItem() {
        typealias R = TVSlideshowRules
        for current in 0..<5 {
            for pick in 0..<4 {
                let next = R.nextIndex(after: current, count: 5, shuffle: true, random: { _ in pick })
                #expect(next != current && (0..<5).contains(next))
            }
            let reachable = Set((0..<4).map { pick in
                R.nextIndex(after: current, count: 5, shuffle: true, random: { _ in pick })
            })
            #expect(reachable.count == 4, "every other item can come next")
        }
    }

    @Test func intervalsAndTransitionsCycle() {
        typealias R = TVSlideshowRules
        #expect(R.nextInterval(after: 4) == 6)
        #expect(R.nextInterval(after: 30) == 4)
        #expect(R.nextInterval(after: 7) == R.defaultInterval, "an unknown stored value resets")
        var seen: [TVSlideshowTransition] = []
        var t = TVSlideshowTransition.crossDissolve
        for _ in TVSlideshowTransition.allCases { seen.append(t); t = t.next }
        #expect(Set(seen) == Set(TVSlideshowTransition.allCases) && t == .crossDissolve)
        #expect(TVSlideshowTransition.none.duration == 0)
        #expect(Set(TVSlideshowTransition.allCases.map(\.title)).count == TVSlideshowTransition.allCases.count)
    }

    @Test func kenBurnsAlternatesZoomAndVariesThePan() {
        let a = TVSlideshowRules.kenBurns(sequence: 0)
        let b = TVSlideshowRules.kenBurns(sequence: 1)
        #expect(a.startScale < a.endScale, "zooms in")
        #expect(b.startScale > b.endScale, "then out")
        #expect(a.startOffset != a.endOffset)
        #expect(a.endOffset != b.endOffset, "the pan direction changes from slide to slide")
        // The image always covers more than its frame, so the pan never
        // shows an edge moving in.
        for sequence in 0..<8 {
            let move = TVSlideshowRules.kenBurns(sequence: sequence)
            #expect(min(move.startScale, move.endScale) > 1)
        }
    }
}

// MARK: - Slideshow video monitor

@MainActor
struct TVSlideshowVideoMonitorTests {
    private typealias M = TVSlideshowVideoMonitor

    /// Feed samples every half second; returns the sample index at which
    /// the monitor said to move on, or nil.
    private func run(_ samples: [(position: Double, duration: Double?, failed: Bool, paused: Bool)]) -> Int? {
        var monitor = M()
        for (index, s) in samples.enumerated() {
            if monitor.sample(position: s.position, duration: s.duration, failed: s.failed,
                              paused: s.paused, interval: 0.5) == .finished { return index }
        }
        return nil
    }

    @Test func aVideoThatPlaysThroughMovesOnAtItsEnd() {
        let samples = stride(from: 0.0, through: 10.0, by: 0.5).map {
            (position: $0, duration: Optional(10.0), failed: false, paused: false)
        }
        #expect(run(samples) == 20, "at 10.0 of 10.0 s; 9.5 s is still playing")
    }

    @Test func aVideoThatStopsAtTheEndWithoutSayingSoStillMovesOn() {
        // Unknown duration (some streams never report one): plays to 4 s,
        // then the player sits paused.
        var samples = stride(from: 0.0, through: 4.0, by: 0.5).map {
            (position: $0, duration: Optional<Double>.none, failed: false, paused: false)
        }
        samples += Array(repeating: (position: 4.0, duration: nil, failed: false, paused: true), count: 10)
        #expect(run(samples) == 8 + 3, "1.5 s paused with no progress after playing")
    }

    @Test func aFailedVideoMovesOnAtOnce() {
        #expect(run([(position: 0, duration: nil, failed: true, paused: false)]) == 0)
    }

    @Test func aVideoThatNeverStartsIsGivenUpOn() {
        let samples = Array(repeating: (position: 0.0, duration: Optional<Double>.none, failed: false, paused: false),
                            count: 100)
        let stoppedAt = run(samples)
        #expect(stoppedAt != nil)
        // The first sample only sets the baseline; then 30 s of nothing.
        #expect(Double(stoppedAt! + 1) * 0.5 >= M.startLimit && Double(stoppedAt!) * 0.5 <= M.startLimit + 1)
    }

    @Test func bufferingMidVideoIsToleratedUpToTheStallLimit() {
        var samples = stride(from: 0.0, through: 5.0, by: 0.5).map {
            (position: $0, duration: Optional(60.0), failed: false, paused: false)
        }
        // Ten seconds of buffering (not paused), then it carries on.
        samples += Array(repeating: (position: 5.0, duration: 60.0, failed: false, paused: false), count: 20)
        samples += stride(from: 5.5, through: 8.0, by: 0.5).map {
            (position: $0, duration: Optional(60.0), failed: false, paused: false)
        }
        #expect(run(samples) == nil, "a short stall does not end the video")

        var stuck = stride(from: 0.0, through: 5.0, by: 0.5).map {
            (position: $0, duration: Optional(60.0), failed: false, paused: false)
        }
        stuck += Array(repeating: (position: 5.0, duration: 60.0, failed: false, paused: false), count: 80)
        #expect(run(stuck) != nil, "a video stuck for good cannot hold the show")
    }
}

// MARK: - Load timing

@MainActor
struct TVPhotosLoadStatsTests {
    @Test func theSummaryNamesWhereThumbnailsCameFrom() {
        let stats = TVPhotosLoadStats()
        #expect(stats.summary() == nil)
        let start = ContinuousClock.now
        stats.record(.thumbFromDisk, since: start)
        stats.record(.thumbFromDisk, since: start)
        stats.record(.thumbGenerated, since: start)
        stats.record(.fullImage, since: start, bytes: 3 * 1_048_576)
        let line = stats.summary() ?? ""
        #expect(line.hasPrefix("[TVPhotos] loads in 15s: "))
        #expect(line.contains("thumbs on TV 2 (avg"))
        #expect(line.contains("thumbs made here 1 (avg"))
        #expect(line.contains("full photos 1 (avg"))
        #expect(line.hasSuffix("3.0 MB of photos"))
        #expect(!line.contains("failed"))
    }
}

// MARK: - Jump index

@MainActor
struct TVPhotosJumpIndexTests {
    private let symbols = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    @Test func monthsAreGroupedByYearInTimelineOrder() {
        let years = TVPhotosJumpIndex.years(sections: [
            (id: "month:2026-11", title: "November 2026", itemCount: 40),
            (id: "month:2026-02", title: "February 2026", itemCount: 5),
            (id: "month:2025-12", title: "December 2025", itemCount: 0),
            (id: "month:2025-07", title: "July 2025", itemCount: 300),
            (id: "nodate", title: "No Date", itemCount: 12),
        ], monthSymbols: symbols)
        #expect(years.map(\.id) == ["2026", "2025", ""])
        #expect(years[0].months.map(\.label) == ["Nov", "Feb"])
        #expect(years[0].itemCount == 45)
        #expect(years[1].months == [.init(id: "month:2025-07", label: "Jul", itemCount: 300)],
                "a month with nothing in it is left out")
        #expect(years[2].months == [.init(id: "nodate", label: "No Date", itemCount: 12)])
    }

    @Test func onlyCalendarMonthIdsAreParsed() {
        #expect(TVPhotosJumpIndex.yearMonth(ofSectionID: "month:2024-06")! == (2024, 6))
        #expect(TVPhotosJumpIndex.yearMonth(ofSectionID: "month:2024-13") == nil)
        #expect(TVPhotosJumpIndex.yearMonth(ofSectionID: "month:synth-3") == nil)
        #expect(TVPhotosJumpIndex.yearMonth(ofSectionID: "year:2024") == nil)
        #expect(TVPhotosJumpIndex.yearMonth(ofSectionID: "nodate") == nil)
        #expect(TVPhotosJumpIndex.years(sections: [], monthSymbols: symbols).isEmpty)
    }
}

// MARK: - Grid model

@MainActor
@Suite(.serialized)
struct TVPhotosGridModelTests {

    /// Counts what the model asks for.
    @MainActor
    final class Recorder {
        var pageRequests: [TVPhotosPageKey] = []
        var thumbnailRequests: [String] = []
        var prefetchCancelled = 0
        var failingThumbnails = false
    }

    private func sections(_ counts: [Int]) -> [TimelineSection] {
        counts.enumerated().map {
            TimelineSection(id: "m\($0.offset)", title: "Month \($0.offset)",
                            startDate: nil, endDate: nil, itemCount: $0.element)
        }
    }

    /// A 64×64 opaque bitmap: 16 KB decoded.
    private static let thumb: UIImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
    }()

    private func model(counts: [Int], recorder: Recorder,
                       capBytes: Int = TVPhotosGridModel.thumbnailCapBytes) -> TVPhotosGridModel {
        let counts = counts
        return TVPhotosGridModel(source: .init(
            items: { sectionID, offset, limit in
                recorder.pageRequests.append(TVPhotosPageKey(sectionID: sectionID, page: offset / limit))
                let total = counts[Int(sectionID.dropFirst())!]
                guard offset < total else { return [] }
                return (offset..<min(total, offset + limit)).map {
                    MediaIndexItem(id: "\(sectionID)-\($0)", remote: "nas", path: "\(sectionID)/\($0).jpg",
                                   kind: .photo, size: 1)
                }
            },
            thumbnail: { item in
                recorder.thumbnailRequests.append(item.id)
                return recorder.failingThumbnails ? nil : Self.thumb
            },
            prefetch: { _ in
                Task {
                    do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {
                        await MainActor.run { recorder.prefetchCancelled += 1 }
                    }
                }
            }), thumbnailCapBytes: capBytes)
    }

    /// Lets the model's page and thumbnail tasks run to completion.
    private func settle(_ model: TVPhotosGridModel) async {
        for _ in 0..<400 {
            await Task.yield()
            if model.activeThumbnailLoads == 0 { await Task.yield() }
        }
    }

    @Test func aHugeLibraryLoadsOnlyWhatIsNearTheTop() async {
        let recorder = Recorder()
        let m = model(counts: Array(repeating: 1_000, count: 40), recorder: recorder)
        m.update(sections: sections(Array(repeating: 1_000, count: 40)), reloadToken: 0)
        await settle(m)

        #expect(m.layout.totalRows == 6_720)
        #expect(m.focusRow == 1, "the first row of photos, under the month header")
        #expect(m.window == 0..<10)
        #expect(m.rowStateCount == 9, "nine cell rows and one header")
        #expect(recorder.pageRequests == [TVPhotosPageKey(sectionID: "m0", page: 0)])
        #expect(m.residentItemCount == 60)
        #expect(m.residentThumbnailCount == 54, "only the cells in the window")
        #expect(m.rowState(for: 1)?.items.map(\.id) == (0..<6).map { "m0-\($0)" })
        #expect(m.rowState(for: 1)?.thumbs.count == 6)
        #expect(m.rowState(for: 0) == nil, "the header row has no cells")
    }

    @Test func scrollingThroughTheWholeLibraryStaysBounded() async {
        let recorder = Recorder()
        let counts = Array(repeating: 1_000, count: 40)
        let m = model(counts: counts, recorder: recorder)
        m.update(sections: sections(counts), reloadToken: 0)

        var row = m.layout.nearestCellRow(to: 0)!
        var peakItems = 0, peakThumbs = 0, peakRows = 0, peakBytes = 0
        var steps = 0
        while let next = m.layout.cellRow(after: row) {
            row = next
            m.focusChanged(row: row, focused: true)
            steps += 1
            if steps % 5 == 0 { await settle(m) }
            peakItems = max(peakItems, m.residentItemCount)
            peakThumbs = max(peakThumbs, m.residentThumbnailCount)
            peakRows = max(peakRows, m.rowStateCount)
            peakBytes = max(peakBytes, m.residentThumbnailBytes)
        }
        await settle(m)

        #expect(steps == 40 * 167 - 1, "every cell row was focused")
        #expect(peakRows <= TVPhotosRowWindow.step + 2 * TVPhotosRowWindow.margin)
        #expect(peakItems <= (4 + TVPhotosPaging.maxSparePages + 2) * TVPhotosPaging.pageSize,
                "resident items never grow with the distance scrolled (peak \(peakItems))")
        #expect(peakThumbs <= 44 * 6, "thumbnails beyond the keep range are released (peak \(peakThumbs))")
        #expect(peakBytes <= TVPhotosGridModel.thumbnailCapBytes)
        #expect(recorder.prefetchCancelled > 600, "warm-ups for pages left behind are cancelled")
        #expect(m.window.contains(m.layout.totalRows - 1))
    }

    @Test func theByteCapHoldsEvenInsideTheWindow() async {
        let recorder = Recorder()
        let cost = TVPhotosGridModel.byteCost(of: Self.thumb)
        #expect(cost == 64 * 64 * 4)
        let m = model(counts: [1_000], recorder: recorder, capBytes: cost * 10)
        m.update(sections: sections([1_000]), reloadToken: 0)
        await settle(m)
        #expect(m.residentThumbnailBytes <= cost * 10)
        #expect(m.residentThumbnailCount == 10)
        // The ones kept are the ones nearest the focused (first) row.
        #expect(m.rowState(for: 1)?.thumbs.count == 6)
    }

    @Test func eachRowMovedLoadsOneMoreRowAndNothingElse() async {
        let recorder = Recorder()
        let m = model(counts: [1_000], recorder: recorder)
        m.update(sections: sections([1_000]), reloadToken: 0)
        await settle(m)
        let pages = recorder.pageRequests.count
        let thumbs = recorder.thumbnailRequests.count

        m.focusChanged(row: 1, focused: true)  // already there
        await settle(m)
        #expect(recorder.pageRequests.count == pages && recorder.thumbnailRequests.count == thumbs)

        m.focusChanged(row: 2, focused: true)
        await settle(m)
        #expect(m.window == 0..<11)
        #expect(recorder.pageRequests.count == pages, "row 10 is still on the first page")
        #expect(recorder.thumbnailRequests.count == thumbs + 6, "one more row of six")
    }

    @Test func aReloadRequeriesTheWindowAndKeepsThePlace() async {
        let recorder = Recorder()
        let m = model(counts: [1_000, 1_000], recorder: recorder)
        m.update(sections: sections([1_000, 1_000]), reloadToken: 0)
        m.focusChanged(row: 50, focused: true)
        await settle(m)
        let before = recorder.pageRequests.count
        #expect(m.rowState(for: 50)?.items.first?.id == "m0-294")

        // Same layout, same token: nothing to do.
        m.update(sections: sections([1_000, 1_000]), reloadToken: 0)
        await settle(m)
        #expect(recorder.pageRequests.count == before)

        // A merge landed: the window's pages are fetched again, the rows
        // keep showing their photos meanwhile and the focus row is unchanged.
        m.update(sections: sections([1_000, 1_000]), reloadToken: 1)
        #expect(m.rowState(for: 50)?.items.first?.id == "m0-294")
        await settle(m)
        #expect(recorder.pageRequests.count > before)
        #expect(m.focusRow == 50)
    }

    @Test func monthsArrivingAboveMoveTheFocusRowWithItsPhotos() async {
        let recorder = Recorder()
        let m = model(counts: [600, 1_000], recorder: recorder)
        // Start with only the second month known (id "m1").
        let later = TimelineSection(id: "m1", title: "Month 1", startDate: nil, endDate: nil, itemCount: 1_000)
        m.update(sections: [later], reloadToken: 0)
        m.focusChanged(row: 21, focused: true)  // items 120...125 of m1
        await settle(m)
        #expect(m.rowState(for: 21)?.items.first?.id == "m1-120")

        // A newer month (100 rows + header) appears above.
        m.update(sections: sections([600, 1_000]), reloadToken: 1)
        await settle(m)
        #expect(m.focusRow == 21 + 101)
        #expect(m.rowState(for: 122)?.items.first?.id == "m1-120")
        #expect((m.rowState(for: 122)?.focusRequest ?? 0) >= 1, "the row now showing those photos is asked to take focus")
        // The view that holds the focus (still row 21) is kept until then.
        #expect(m.rowState(for: 21) != nil)
        #expect(m.segments == [13..<30, 114..<131])

        m.focusChanged(row: 122, focused: true)
        #expect(m.departingWindow == nil)
        #expect(m.segments == [114..<131])
        #expect(m.rowState(for: 21) == nil)
    }

    @Test func aLibraryThatEmptiesReleasesEverything() async {
        let recorder = Recorder()
        let m = model(counts: [1_000], recorder: recorder)
        m.update(sections: sections([1_000]), reloadToken: 0)
        await settle(m)
        m.update(sections: [], reloadToken: 1)
        await settle(m)
        #expect(m.window == 0..<0)
        #expect(m.rowStateCount == 0 && m.residentThumbnailCount == 0 && m.residentPageCount <= TVPhotosPaging.maxSparePages)
    }

    @Test func failedThumbnailsAreNotRetriedUntilAReload() async {
        let recorder = Recorder()
        recorder.failingThumbnails = true
        let m = model(counts: [12], recorder: recorder)
        m.update(sections: sections([12]), reloadToken: 0)
        await settle(m)
        #expect(recorder.thumbnailRequests.count == 12)
        m.focusChanged(row: 2, focused: true)
        await settle(m)
        #expect(recorder.thumbnailRequests.count == 12, "no retry storm")

        recorder.failingThumbnails = false
        m.update(sections: sections([12]), reloadToken: 1)
        await settle(m)
        #expect(recorder.thumbnailRequests.count == 24)
        #expect(m.residentThumbnailCount == 12)
    }

    @Test func aSelectedCellIsReportedAsItsMonthAndOffset() async {
        let m = model(counts: [1_000, 5], recorder: Recorder())
        m.update(sections: sections([1_000, 5]), reloadToken: 0)
        #expect(m.selection(row: 13, column: 2) == .init(sectionID: "m0", itemIndex: 74))
        #expect(m.selection(row: 13, column: 6) == nil, "no such column")
        #expect(m.selection(row: 0, column: 0) == nil, "a header is not selectable")
        // Month m1 (5 items) is one row; its fifth cell is the last.
        #expect(m.selection(row: 169, column: 4) == .init(sectionID: "m1", itemIndex: 4))
        #expect(m.selection(row: 169, column: 5) == nil)
    }

    @Test func playPauseJumpsToTheNextMonthAndWraps() async {
        let recorder = Recorder()
        let m = model(counts: [1_000, 30], recorder: recorder)
        m.update(sections: sections([1_000, 30]), reloadToken: 0)
        m.focusChanged(row: 1, focused: true)
        await settle(m)

        m.jumpToNextSection(from: 1)
        await settle(m)
        #expect(m.focusRow == 169, "first cell row of the second month")
        #expect(m.window.contains(169))
        #expect((m.rowState(for: 169)?.focusRequest ?? 0) >= 1)
        #expect(m.rowState(for: 169)?.items.first?.id == "m1-0")
        // The rows the focus is leaving stay built until it has landed.
        #expect(m.rowState(for: 1) != nil)
        #expect(m.segments.count == 2 && m.segments[0].contains(1))

        m.focusChanged(row: 169, focused: true)
        m.focusChanged(row: 1, focused: false)
        #expect(m.gridHasFocus)
        #expect(m.departingWindow == nil && m.rowState(for: 1) == nil)

        m.jumpToNextSection(from: 169)
        await settle(m)
        #expect(m.focusRow == 1)
        m.focusChanged(row: 1, focused: true)
        #expect(m.segments == [0..<10])
    }

    @Test func thePickerJumpsToAMonthFromOutsideTheGrid() async {
        let m = model(counts: [1_000, 30, 500], recorder: Recorder())
        m.update(sections: sections([1_000, 30, 500]), reloadToken: 0)
        await settle(m)
        #expect(m.focusedSectionID == "m0")
        #expect(!m.gridHasFocus, "the focus is on the picker's button, not a row")

        m.jump(toSectionID: "m2")
        await settle(m)
        // m0: 168 rows, m1: header + 5 rows → m2's header is row 174.
        #expect(m.focusRow == 175)
        #expect(m.segments == [167..<184], "no rows to keep alive: one run around the target")
        #expect((m.rowState(for: 175)?.focusRequest ?? 0) >= 1)
        #expect(m.rowState(for: 175)?.items.first?.id == "m2-0")
        m.focusChanged(row: 175, focused: true)
        #expect(m.gridHasFocus && m.focusedSectionID == "m2")

        m.jump(toSectionID: "gone")
        #expect(m.focusRow == 175, "an unknown month is ignored")
    }

    @Test func aGridScrolledWithoutTheFocusBuildsTheRowsThere() async {
        let m = model(counts: [1_000, 1_000], recorder: Recorder())
        let metrics = TVPhotosGridMetrics(contentWidth: 1920, columns: 6)
        m.update(sections: sections([1_000, 1_000]), reloadToken: 0)
        m.focusChanged(row: 200, focused: true)
        await settle(m)
        #expect(m.window.contains(200) && !m.window.contains(1))

        // With the focus in the grid, a scroll report changes nothing.
        m.scrolled(toOffset: 0, metrics: metrics)
        #expect(m.window.contains(200))

        // The focus left (Menu went to the tab bar) and the system scrolled
        // the grid to the top: the top rows are built, not an empty stretch.
        m.focusChanged(row: 200, focused: false)
        m.scrolled(toOffset: 0, metrics: metrics)
        await settle(m)
        #expect(m.window.contains(1) && !m.window.contains(200))
        #expect(m.rowState(for: 1)?.items.first?.id == "m0-0")

        // Already built where it is scrolled to: nothing moves.
        let before = m.window
        m.scrolled(toOffset: metrics.rowHeight, metrics: metrics)
        #expect(m.window == before)
    }

    @Test func aJumpThatNeverLandsLeavesTheUserWhereTheyWere() async throws {
        let m = model(counts: [1_000, 30], recorder: Recorder())
        m.focusTransferAttempts = 3
        m.focusTransferRetryNanoseconds = 5_000_000
        m.update(sections: sections([1_000, 30]), reloadToken: 0)
        m.focusChanged(row: 5, focused: true)
        await settle(m)

        m.jumpToNextSection(from: 5)
        #expect(m.segments.count == 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        await settle(m)
        #expect(m.focusRow == 5)
        #expect(m.departingWindow == nil)
        #expect(m.segments == [0..<14])
        #expect(m.rowState(for: 169) == nil)
    }

    @Test func movingDuringAJumpCancelsIt() async {
        let m = model(counts: [1_000, 30], recorder: Recorder())
        m.update(sections: sections([1_000, 30]), reloadToken: 0)
        m.focusChanged(row: 5, focused: true)
        await settle(m)
        m.jumpToNextSection(from: 5)
        m.focusChanged(row: 6, focused: true)  // the user pressed Down instead
        await settle(m)
        #expect(m.focusRow == 6)
        #expect(m.departingWindow == nil && m.rowState(for: 169) == nil)
    }

    @Test func gridElementsAreSpacersAroundTheBuiltRows() {
        typealias G = TVPhotosWindowedGrid
        #expect(G.elements(segments: [0..<3], totalRows: 10) == [.row(0), .row(1), .row(2), .gap(3..<10)])
        #expect(G.elements(segments: [4..<6], totalRows: 6) == [.gap(0..<4), .row(4), .row(5)])
        let two = G.elements(segments: [2..<4, 7..<9], totalRows: 12)
        #expect(two == [.gap(0..<2), .row(2), .row(3), .gap(4..<7), .row(7), .row(8), .gap(9..<12)])
        #expect(Set(two.map(\.id)).count == two.count, "ids never collide")
        #expect(G.elements(segments: [0..<0], totalRows: 0).isEmpty)
    }

    @Test func losingFocusIsTrackedPerRow() {
        let m = model(counts: [100], recorder: Recorder())
        m.update(sections: sections([100]), reloadToken: 0)
        #expect(!m.gridHasFocus)
        m.focusChanged(row: 2, focused: true)
        #expect(m.gridHasFocus)
        m.focusChanged(row: 1, focused: false)  // the row we left reports after the new one
        #expect(m.gridHasFocus)
        m.focusChanged(row: 2, focused: false)
        #expect(!m.gridHasFocus)
    }
}
