//
//  ICloudIncrementalEvictorTests.swift
//  EnterSpaceTests
//
//  Bookkeeping for evict-as-you-go.
//
//  The behaviour that matters is peak disk: a post-sync pass holds the entire
//  materialized set until the run ends (measured: 28.83 GB / 6,389 files /
//  ~20h on one real container tree), which is the opposite of what the feature
//  promises on a Mac that is short of space. These tests pin the bookkeeping —
//  that a completed transfer is claimed exactly once, that unrelated names
//  cost nothing, and that leftovers are drained — without touching real iCloud
//  files, which no unit test can create.
//

import XCTest
@testable import EnterSpace

final class ICloudIncrementalEvictorTests: XCTestCase {

    private let root = URL(fileURLWithPath: "/Users/test/Library/Mobile Documents")

    private func candidates(_ relativePaths: [String]) -> [URL] {
        relativePaths.map { root.appendingPathComponent($0) }
    }

    private func evictor(_ relativePaths: [String]) -> ICloudIncrementalEvictor {
        ICloudIncrementalEvictor(candidates: candidates(relativePaths), scanRoot: root)
    }

    // MARK: - Claiming

    func testCandidatesAreKeyedByPathRelativeToScanRoot() {
        let e = evictor(["iCloud~com~example~App/Docs/a.txt", "b.txt"])
        XCTAssertEqual(e.pendingCount, 2)
        // rclone reports names relative to srcFs, which IS the scan root.
        e.noteCompleted("b.txt")
        XCTAssertEqual(e.pendingCount, 1)
    }

    /// The common case by far: most completed transfers are files that were
    /// already local and were never eviction candidates.
    func testUnrelatedCompletionsAreIgnored() {
        let e = evictor(["a.txt"])
        e.noteCompleted("something/else.txt")
        e.noteCompleted("")
        XCTAssertEqual(e.pendingCount, 1, "non-candidates must not consume pending entries")
    }

    /// rclone can report the same name more than once (retries, and the
    /// dedupe set upstream is capped). Claiming twice must not double-count.
    func testRepeatedCompletionClaimsOnlyOnce() {
        let e = evictor(["a.txt", "c.txt"])
        e.noteCompleted("a.txt")
        e.noteCompleted("a.txt")
        e.noteCompleted("a.txt")
        XCTAssertEqual(e.pendingCount, 1)
    }

    /// Candidates outside the scan root are dropped rather than mis-keyed —
    /// a stale or wrongly-rooted pre-scan must not produce eviction targets.
    func testCandidatesOutsideTheScanRootAreDiscarded() {
        let e = ICloudIncrementalEvictor(
            candidates: [
                root.appendingPathComponent("inside.txt"),
                URL(fileURLWithPath: "/Users/test/Documents/outside.txt"),
                URL(fileURLWithPath: "/Users/test2/Library/Mobile Documents/sibling.txt"),
            ],
            scanRoot: root
        )
        XCTAssertEqual(e.pendingCount, 1)
    }

    // MARK: - Draining

    /// Leftovers are files rclone never reported — filtered out, unchanged and
    /// never read, or the run was cancelled. Draining must empty the set so a
    /// second drain can't double-count.
    func testDrainEmptiesPendingAndIsIdempotent() {
        let e = evictor(["a.txt", "b.txt"])
        _ = e.drainRemaining()
        XCTAssertEqual(e.pendingCount, 0)
        let second = e.drainRemaining()
        XCTAssertEqual(second.evicted, 0)
        XCTAssertEqual(e.pendingCount, 0)
    }

    /// Files already claimed during the run are not drained again at the end.
    func testClaimedFilesAreNotDrainedTwice() {
        let e = evictor(["a.txt", "b.txt"])
        e.noteCompleted("a.txt")
        XCTAssertEqual(e.pendingCount, 1)
        _ = e.drainRemaining()
        XCTAssertEqual(e.pendingCount, 0)
    }

    // MARK: - Registry

    func testRegistryRoundTripAndUnregister() {
        let group = "unit-test-group-\(UUID().uuidString)"
        let e = evictor(["a.txt"])
        XCTAssertNil(ICloudIncrementalEvictor.registered(forGroup: group))
        ICloudIncrementalEvictor.register(e, forGroup: group)
        XCTAssertTrue(ICloudIncrementalEvictor.registered(forGroup: group) === e)
        XCTAssertTrue(ICloudIncrementalEvictor.unregister(group: group) === e)
        XCTAssertNil(ICloudIncrementalEvictor.registered(forGroup: group),
                     "a stranded evictor would receive the NEXT run's completions")
    }

    func testUnregisteringAnUnknownGroupIsHarmless() {
        XCTAssertNil(ICloudIncrementalEvictor.unregister(group: "never-registered-\(UUID().uuidString)"))
    }
}
