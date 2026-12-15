import XCTest
@testable import EnterSpace

final class DragSelectLogicTests: XCTestCase {
    private let ids = ["a", "b", "c", "d", "e", "f"]

    func testSweepSelectsEverythingBetweenAnchorAndFingerInEitherDirection() {
        XCTAssertEqual(DragSelectLogic.sweep(base: [], ordered: ids, anchor: 1, current: 3, select: true), ["b", "c", "d"])
        XCTAssertEqual(DragSelectLogic.sweep(base: [], ordered: ids, anchor: 3, current: 1, select: true), ["b", "c", "d"])
        XCTAssertEqual(DragSelectLogic.sweep(base: [], ordered: ids, anchor: 2, current: 2, select: true), ["c"])
    }

    func testSweepKeepsWhatWasAlreadySelected() {
        XCTAssertEqual(DragSelectLogic.sweep(base: ["a", "f"], ordered: ids, anchor: 2, current: 3, select: true),
                       ["a", "c", "d", "f"])
    }

    func testDraggingBackGivesItemsBack() {
        // The selection is recomputed from the starting selection each time.
        let far = DragSelectLogic.sweep(base: ["a"], ordered: ids, anchor: 1, current: 4, select: true)
        XCTAssertEqual(far, ["a", "b", "c", "d", "e"])
        let back = DragSelectLogic.sweep(base: ["a"], ordered: ids, anchor: 1, current: 2, select: true)
        XCTAssertEqual(back, ["a", "b", "c"])
    }

    func testSweepStartedOnASelectedItemDeselects() {
        XCTAssertEqual(DragSelectLogic.sweep(base: Set(ids), ordered: ids, anchor: 1, current: 3, select: false),
                       ["a", "e", "f"])
    }

    func testSweepIgnoresIndicesOutsideTheList() {
        XCTAssertEqual(DragSelectLogic.sweep(base: ["a"], ordered: ids, anchor: 9, current: 2, select: true), ["a"])
    }

    func testEdgeScrollIsZeroInTheMiddleAndSignedAtTheEdges() {
        XCTAssertEqual(DragSelectLogic.edgeScrollVelocity(fingerY: 400, viewportHeight: 800), 0)
        XCTAssertLessThan(DragSelectLogic.edgeScrollVelocity(fingerY: 20, viewportHeight: 800), 0)
        XCTAssertGreaterThan(DragSelectLogic.edgeScrollVelocity(fingerY: 790, viewportHeight: 800), 0)
    }

    func testEdgeScrollSpeedsUpTowardTheEdgeAndCapsPastIt() {
        let near = abs(DragSelectLogic.edgeScrollVelocity(fingerY: 60, viewportHeight: 800))
        let close = abs(DragSelectLogic.edgeScrollVelocity(fingerY: 10, viewportHeight: 800))
        let past = abs(DragSelectLogic.edgeScrollVelocity(fingerY: -50, viewportHeight: 800))
        XCTAssertLessThan(near, close)
        XCTAssertEqual(past, 1100)
    }

    func testNearestPicksTheRowUnderTheFingerAndFallsBackToTheClosest() {
        let frames: [String: CGRect] = [
            "a": CGRect(x: 0, y: 0, width: 300, height: 50),
            "b": CGRect(x: 0, y: 50, width: 300, height: 50),
            "c": CGRect(x: 0, y: 100, width: 300, height: 50),
        ]
        XCTAssertEqual(DragSelectLogic.nearestID(to: CGPoint(x: 10, y: 75), in: frames), "b")
        XCTAssertEqual(DragSelectLogic.nearestID(to: CGPoint(x: 10, y: 400), in: frames), "c")   // past the end
        XCTAssertEqual(DragSelectLogic.nearestID(to: CGPoint(x: 10, y: -30), in: frames), "a")   // above the start
        XCTAssertNil(DragSelectLogic.nearestID(to: .zero, in: [String: CGRect]()))
    }

    func testNearestInAGridPrefersTheRowThenTheColumn() {
        var frames: [Int: CGRect] = [:]
        for i in 0..<6 { frames[i] = CGRect(x: CGFloat(i % 3) * 100, y: CGFloat(i / 3) * 100, width: 98, height: 98) }
        XCTAssertEqual(DragSelectLogic.nearestID(to: CGPoint(x: 150, y: 150), in: frames), 4)
        XCTAssertEqual(DragSelectLogic.nearestID(to: CGPoint(x: 98.4, y: 150), in: frames), 3)  // gutter → closest column
    }
}
