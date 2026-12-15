//
//  DoppelRulesEngineTests.swift
//  EnterSpaceTests
//
//  Doppel deletes every member whose `keep` is false. The rules engine is what
//  sets those flags, so the invariants that matter are:
//    - after rules, EXACTLY one member per group is kept (never zero → never
//      "delete every copy" unless the user explicitly picks Keep None),
//    - each factor/order picks the member it says it does,
//    - the bulk Keep / Keep None / Invert / single-keeper actions do what
//      their labels say and the deleter's work list is exactly the non-kept.
//

import XCTest
@testable import EnterSpace

final class DoppelRulesEngineTests: XCTestCase {

    private func file(_ name: String, size: Int64 = 100, mod: TimeInterval? = 1_000,
                      info: DoppelMediaInfo? = nil, watermark: DoppelWatermark? = nil) -> DoppelFile {
        let ext = (name as NSString).pathExtension
        return DoppelFile(path: "/dir/\(name)", name: name, size: size,
                          modTime: mod.map { Date(timeIntervalSince1970: $0) },
                          extension: ext, mediaType: DoppelMediaType(extension: ext),
                          mediaInfo: info, watermark: watermark)
    }

    private func group(_ members: [DoppelFile], hash: String = "h1") -> DoppelGroup {
        DoppelGroup(hash: hash, hashType: "MD5", size: members.first?.size ?? 0, members: members)
    }

    private func keeper(_ g: DoppelGroup, _ rules: [DoppelRule]) -> String {
        g.members[DoppelRulesEngine.pickKeeper(in: g, ruleSet: DoppelRuleSet(rules: rules))].name
    }

    // MARK: - Single factors

    func testSizeLargerAndSmaller() {
        let g = group([file("a.jpg", size: 10), file("b.jpg", size: 30), file("c.jpg", size: 20)])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .size, order: .preferLarger)]), "b.jpg")
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .size, order: .preferSmaller)]), "a.jpg")
    }

    func testModificationDateNewerOlderAndMissingDatesLose() {
        let g = group([file("a.jpg", mod: nil), file("b.jpg", mod: 50), file("c.jpg", mod: 500)])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .modificationDate, order: .preferNewer)]), "c.jpg")
        // nil modTime scores -inf, so "older" picks it — the documented behaviour.
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .modificationDate, order: .preferOlder)]), "a.jpg")
    }

    func testCreationDatePrefersProbedDateOverModTime() {
        let early = DoppelMediaInfo(codec: .h264, width: 1, height: 1, creationDate: Date(timeIntervalSince1970: 10))
        let g = group([file("a.mov", mod: 500), file("b.mov", mod: 900, info: early)])
        // b's modTime (900) is the newest, but its probed creation date (10) must
        // be used instead — so b is the OLDER of the two (a falls back to 500).
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .creationDate, order: .preferOlder)]), "b.mov")
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .creationDate, order: .preferNewer)]), "a.mov")
    }

    func testFileNameLength() {
        let g = group([file("photo (1) copy.jpg"), file("photo.jpg"), file("photo (1).jpg")])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .fileNameLength, order: .preferShorter)]), "photo.jpg")
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .fileNameLength, order: .preferLonger)]), "photo (1) copy.jpg")
    }

    func testExtensionPriorityListIsCaseInsensitiveAndUnlistedLose() {
        var rule = DoppelRule(factor: .extensionPriority, order: .preferByList)
        rule.preferredExtensions = ["HEIC", "png"]
        let g = group([file("a.jpg"), file("b.PNG"), file("c.heic")])
        XCTAssertEqual(keeper(g, [rule]), "c.heic")
        let g2 = group([file("a.jpg"), file("b.PNG")])
        XCTAssertEqual(keeper(g2, [rule]), "b.PNG")
    }

    func testCodecDefaultRankAndExplicitList() {
        let g = group([
            file("a.mp4", info: DoppelMediaInfo(codec: .h264, width: 1, height: 1)),
            file("b.mp4", info: DoppelMediaInfo(codec: .h265, width: 1, height: 1)),
            file("c.mp4"),
        ])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .codec, order: .preferLarger)]), "b.mp4", "modern codec wins by default")
        var list = DoppelRule(factor: .codec, order: .preferByList)
        list.preferredExtensions = ["h264"]
        XCTAssertEqual(keeper(g, [list]), "a.mp4")
    }

    func testResolutionUnprobedAlwaysLosesToProbedOnLarger() {
        let g = group([
            file("a.jpg"),
            file("b.jpg", info: DoppelMediaInfo(codec: .unknown, width: 4000, height: 3000)),
            file("c.jpg", info: DoppelMediaInfo(codec: .unknown, width: 640, height: 480)),
        ])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .resolution, order: .preferLarger)]), "b.jpg")
    }

    func testWatermarkCleanBeatsUnknownBeatsWatermarked() {
        let marked = DoppelWatermark(score: 0.9)
        let g = group([file("a.jpg", watermark: marked), file("b.jpg"), file("c.jpg", watermark: .clean)])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .watermarkScore, order: .preferSmaller)]), "c.jpg")
        let g2 = group([file("a.jpg", watermark: marked), file("b.jpg")])
        XCTAssertEqual(keeper(g2, [DoppelRule(factor: .watermarkScore, order: .preferSmaller)]), "b.jpg",
                       "an unprobed copy beats a known-watermarked one")
    }

    func testWatermarkIsNoOpWhenNothingProbed() {
        let g = group([file("a.jpg", size: 1), file("b.jpg", size: 9)])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .watermarkScore, order: .preferSmaller),
                                  DoppelRule(factor: .size, order: .preferLarger)]), "b.jpg")
    }

    func testAudioContentAudibleBeatsSilentBeatsUnprobed() {
        let g = group([
            file("a.mp4"),
            file("b.mp4", info: DoppelMediaInfo(codec: .h264, width: 1, height: 1, hasAudibleAudio: false)),
            file("c.mp4", info: DoppelMediaInfo(codec: .h264, width: 1, height: 1, hasAudibleAudio: true)),
        ])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .audioContent, order: .preferLarger)]), "c.mp4")
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .audioContent, order: .preferSmaller)]), "a.mp4")
    }

    func testDurationAndBitrate() {
        let g = group([
            file("trim.mp4", info: DoppelMediaInfo(codec: .h264, width: 1, height: 1, durationSeconds: 30, bitrateBitsPerSecond: 9_000_000)),
            file("full.mp4", info: DoppelMediaInfo(codec: .h264, width: 1, height: 1, durationSeconds: 90, bitrateBitsPerSecond: 2_000_000)),
        ])
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .duration, order: .preferLarger)]), "full.mp4")
        XCTAssertEqual(keeper(g, [DoppelRule(factor: .bitrate, order: .preferLarger)]), "trim.mp4")
    }

    // MARK: - Chaining / tie-breaking

    func testTiesFallThroughToNextRuleThenFirstIndex() {
        let g = group([file("long_name.jpg", size: 50, mod: 1), file("b.jpg", size: 50, mod: 1), file("c.jpg", size: 10, mod: 9)])
        XCTAssertEqual(keeper(g, DoppelRuleSet.defaultRules), "b.jpg",
                       "size ties a/b, mod ties a/b, shorter name breaks it")
        let all = group([file("x.jpg"), file("y.jpg")])
        XCTAssertEqual(keeper(all, [DoppelRule(factor: .format, order: .preferByList)]), "x.jpg",
                       "full tie keeps the first member deterministically")
    }

    func testApplyRulesKeepsExactlyOnePerGroup() {
        var groups = [
            group([file("a.jpg", size: 1), file("b.jpg", size: 2)], hash: "g1"),
            group([file("c.jpg"), file("d.jpg"), file("e.jpg")], hash: "g2"),
            group([file("solo.jpg")], hash: "g3"),
        ]
        DoppelRulesEngine.applyRules(to: &groups, ruleSet: DoppelRuleSet())
        for g in groups {
            XCTAssertEqual(g.members.filter(\.keep).count, 1, "group \(g.hash) must keep exactly one")
        }
        XCTAssertTrue(groups[0].members[1].keep)
    }

    func testEmptyRuleSetStillKeepsOne() {
        var g = group([file("a.jpg"), file("b.jpg")])
        DoppelRulesEngine.applyRules(to: &g, ruleSet: DoppelRuleSet(rules: []))
        XCTAssertEqual(g.members.map(\.keep), [true, false])
    }

    func testWastedBytesUsesLargestAsTheKeptCopy() {
        let g = group([file("a.jpg", size: 100), file("b.jpg", size: 300), file("c.jpg", size: 50)])
        XCTAssertEqual(g.wastedBytes, 150)
        XCTAssertEqual(group([file("a.jpg", size: 100)]).wastedBytes, 0)
    }

    func testRuleSetCodableRoundTripKeepsPreferredExtensions() throws {
        var r = DoppelRule(factor: .extensionPriority, order: .preferByList)
        r.preferredExtensions = ["heic", "jpg"]
        let set = DoppelRuleSet(rules: [r, DoppelRule(factor: .size, order: .preferLarger)])
        let back = try JSONDecoder().decode(DoppelRuleSet.self, from: JSONEncoder().encode(set))
        XCTAssertEqual(back, set)
    }

    func testValidOrdersAlwaysIncludeTheDefaultRuleOrders() {
        for rule in DoppelRuleSet.defaultRules {
            XCTAssertTrue(DoppelRule.Order.valid(for: rule.factor).contains(rule.order),
                          "\(rule.factor) default order must be selectable in the UI")
        }
    }

    func testDateParserAcceptsFractionalAndPlain() {
        XCTAssertEqual(DoppelDateParser.parse("2026-01-02T03:04:05Z")?.timeIntervalSince1970, 1767323045)
        XCTAssertEqual(DoppelDateParser.parse("2026-01-02T03:04:05.5Z")?.timeIntervalSince1970, 1767323045.5)
        XCTAssertNil(DoppelDateParser.parse("yesterday"))
    }

    // MARK: - Bulk actions on the view model

    @MainActor
    func testBulkKeepNoneInvertAndSingleKeeper() {
        let state = DoppelViewState()
        state.groups = [
            group([file("a.jpg", size: 10), file("b.jpg", size: 20)], hash: "g1"),
            group([file("c.jpg", size: 5), file("d.jpg", size: 7), file("e.jpg", size: 9)], hash: "g2"),
        ]
        state.ruleSet = DoppelRuleSet(rules: [DoppelRule(factor: .size, order: .preferLarger)])
        state.reapplyRules()
        XCTAssertEqual(state.groups.flatMap { $0.members.filter(\.keep).map(\.name) }, ["b.jpg", "e.jpg"])
        XCTAssertEqual(state.reclaimableBytes, 10 + 5 + 7)

        state.invertKeep(in: "g1")
        XCTAssertEqual(state.groups[0].members.map(\.keep), [true, false])
        XCTAssertEqual(state.groups[1].members.filter(\.keep).count, 1, "per-group invert leaves other groups alone")

        state.markAllKeep()
        XCTAssertEqual(state.reclaimableBytes, 0, "Keep All deletes nothing")

        state.markNoneKeep(in: "g2")
        XCTAssertEqual(state.groups[1].members.filter(\.keep).count, 0)
        XCTAssertTrue(state.groups[0].members.allSatisfy(\.keep))

        state.setKeeper(groupId: "g2", memberPath: "/dir/d.jpg")
        XCTAssertEqual(state.groups[1].members.map(\.keep), [false, true, false])

        state.invertKeep()
        XCTAssertEqual(state.groups[0].members.map(\.keep), [false, false])
        XCTAssertEqual(state.groups[1].members.map(\.keep), [true, false, true])
    }
}
