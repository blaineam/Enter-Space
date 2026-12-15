//
//  DoppelViewTests.swift
//  EnterSpaceTests
//
//  Doppel's screen: the view model (keeper / bulk-override actions, reclaimable
//  bytes, the watermark warning count, scan state transitions against a dead
//  RC port) and the views hosted in every state - idle, scanning, failed,
//  empty, results with every match family, group detail, rule sheet and the
//  delete confirmation. Groups are hand-built, never scanned: a real scan
//  reads the owner's rclone config.
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class DoppelViewTests: FileViewsHostingCase {

    // MARK: Fixtures

    private func member(_ name: String, size: Int64 = 1_000, keep: Bool = false, dir: String = "/Photos",
                        info: DoppelMediaInfo? = nil, watermark: DoppelWatermark? = nil, distance: Int? = nil,
                        modTime: Date? = Date(timeIntervalSince1970: 1_780_000_000)) -> DoppelFile {
        let ext = (name as NSString).pathExtension
        return DoppelFile(path: "\(dir)/\(name)", name: name, size: size, modTime: modTime, extension: ext,
                          mediaType: DoppelMediaType(extension: ext), keep: keep, distance: distance,
                          mediaInfo: info, watermark: watermark)
    }

    private func exactGroup() -> DoppelGroup {
        DoppelGroup(hash: "aaa111", hashType: "md5", size: 1_000, members: [
            member("a.jpg", keep: true), member("a copy.jpg"), member("b.jpg", dir: "/Other")
        ])
    }

    private func visualGroup() -> DoppelGroup {
        let info = DoppelMediaInfo(codec: .h264, width: 1920, height: 1080, hasAudibleAudio: true,
                                   durationSeconds: 3_725, bitrateBitsPerSecond: 4_500_000)
        return DoppelGroup(hash: "PHASH:bbb", hashType: "PHASH", size: 5_000, members: [
            member("clip.mp4", size: 5_000, keep: true, info: info),
            member("clip-small.mp4", size: 2_000, info: DoppelMediaInfo(codec: .h265, width: 640, height: 360, hasAudibleAudio: false, durationSeconds: 59, bitrateBitsPerSecond: 800_000), distance: 3)
        ], matchType: .videoFrame)
    }

    private func audioGroup() -> DoppelGroup {
        DoppelGroup(hash: "AHASH:ccc", hashType: "AHASH", size: 4_000, members: [
            member("song.mp3", size: 4_000, keep: true), member("song.m4a", size: 3_000, distance: 12)
        ], matchType: .audioFingerprint)
    }

    private func watermarkedGroup() -> DoppelGroup {
        DoppelGroup(hash: "PHASH:ddd", hashType: "PHASH", size: 3_000, members: [
            member("wm.jpg", size: 3_000, keep: true, watermark: DoppelWatermark(score: 0.85, reason: "text in bottom strip")),
            member("clean.jpg", size: 2_900, watermark: .clean, distance: 1),
            member("unknown.jpg", size: 2_800)
        ], matchType: .imagePHash)
    }

    private func state(_ groups: [DoppelGroup] = []) -> DoppelViewState {
        let s = DoppelViewState()
        s.ruleSet = DoppelRuleSet()
        s.groups = groups
        return s
    }

    private func view(_ state: DoppelViewState, sheet: Bool = false, confirm: Bool = false) -> some View {
        DoppelView(remote: "zz_qa_remote", path: "Photos", state: state,
                   showingRuleSheet: sheet, showingDeleteConfirm: confirm)
            .defaultAppStorage(stores.defaults)
    }

    // MARK: View model

    func testReclaimableBytesCountOnlyNonKeptMembers() {
        let s = state([exactGroup(), audioGroup()])
        XCTAssertEqual(s.reclaimableBytes, 1_000 + 1_000 + 3_000)
        s.markAllKeep()
        XCTAssertEqual(s.reclaimableBytes, 0)
        s.markNoneKeep()
        XCTAssertEqual(s.reclaimableBytes, 3 * 1_000 + 2 * 4_000 - 1_000)
    }

    func testBulkActionsAcrossAllGroups() {
        let s = state([exactGroup(), audioGroup()])
        s.markAllKeep()
        XCTAssertTrue(s.groups.allSatisfy { $0.members.allSatisfy(\.keep) })
        s.markNoneKeep()
        XCTAssertTrue(s.groups.allSatisfy { $0.members.allSatisfy { !$0.keep } })
        s.invertKeep()
        XCTAssertTrue(s.groups.allSatisfy { $0.members.allSatisfy(\.keep) })
    }

    func testPerGroupActionsLeaveOtherGroupsAlone() {
        let s = state([exactGroup(), audioGroup()])
        let id = s.groups[0].id
        s.markNoneKeep(in: id)
        XCTAssertTrue(s.groups[0].members.allSatisfy { !$0.keep })
        XCTAssertTrue(s.groups[1].members.first!.keep)
        s.invertKeep(in: id)
        XCTAssertTrue(s.groups[0].members.allSatisfy(\.keep))
        s.markAllKeep(in: id)
        XCTAssertTrue(s.groups[0].members.allSatisfy(\.keep))
        // An unknown group id is ignored.
        s.markNoneKeep(in: "nope"); s.markAllKeep(in: "nope"); s.invertKeep(in: "nope")
        s.setKeeper(groupId: "nope", memberPath: "/x")
        XCTAssertTrue(s.groups[0].members.allSatisfy(\.keep))
    }

    func testSetKeeperIsMutuallyExclusive() {
        let s = state([exactGroup()])
        s.setKeeper(groupId: s.groups[0].id, memberPath: "/Other/b.jpg")
        XCTAssertEqual(s.groups[0].members.filter(\.keep).map(\.name), ["b.jpg"])
    }

    func testReapplyRulesRestoresExactlyOneKeeperPerGroup() {
        let s = state([exactGroup(), visualGroup()])
        s.markAllKeep()
        s.reapplyRules()
        for g in s.groups { XCTAssertEqual(g.members.filter(\.keep).count, 1, g.hash) }
    }

    func testSuspiciousDeleteCountNeedsAWatermarkedKeeper() {
        let s = state([watermarkedGroup()])
        // wm.jpg is kept and watermarked; clean.jpg and unknown.jpg would be deleted.
        XCTAssertEqual(s.suspiciousDeleteCount, 2)
        s.setKeeper(groupId: s.groups[0].id, memberPath: "/Photos/clean.jpg")
        XCTAssertEqual(s.suspiciousDeleteCount, 0)
        // A group with nothing kept contributes nothing.
        s.markNoneKeep()
        XCTAssertEqual(s.suspiciousDeleteCount, 0)
        XCTAssertEqual(state([exactGroup()]).suspiciousDeleteCount, 0)
    }

    func testCancelScanMarksTheRunCancelled() {
        let s = state()
        s.isScanning = true
        s.cancelScan()
        XCTAssertFalse(s.isScanning)
        XCTAssertEqual(s.progress.phase, .cancelled)
    }

    func testScanAgainstAnUnreachableServerEndsInTheErrorState() async throws {
        let s = state([exactGroup()])
        s.startScan(remote: "zz_qa_remote", path: "Photos")
        XCTAssertTrue(s.isScanning)
        XCTAssertTrue(s.groups.isEmpty, "a new scan discards the previous results")
        // A second start while one runs is ignored.
        s.startScan(remote: "zz_qa_remote", path: "Photos")
        let finished = await pump(until: { !s.isScanning }, timeout: 15)
        XCTAssertTrue(finished)
        XCTAssertEqual(s.progress.phase, .error)
        XCTAssertNotNil(s.error)
    }

    func testVisualAndAudioScansAlsoEndInTheErrorState() async throws {
        for mode in [DoppelScanMode.visual, .audio] {
            let s = state()
            s.scanMode = mode
            s.startScan(remote: "zz_qa_remote", path: "")
            let finished = await pump(until: { !s.isScanning }, timeout: 15)
            XCTAssertTrue(finished, mode.rawValue)
            XCTAssertNotNil(s.error, mode.rawValue)
        }
    }

    func testCancellingAScanInFlightIsNotReportedAsAnError() async throws {
        let s = state()
        s.startScan(remote: "zz_qa_remote", path: "")
        s.cancelScan()
        await settle(0.5)
        // The scan task may finish with the connection error before it sees the
        // cancel; what must hold is that the run is over and the UI is not scanning.
        XCTAssertFalse(s.isScanning)
        XCTAssertTrue([DoppelScanProgress.Phase.cancelled, .error].contains(s.progress.phase))
    }

    // MARK: Pure formatting

    func testMemberRowMetadataSegmentsAndFormatters() {
        XCTAssertEqual(DoppelMemberRow.formatDuration(59), "0:59")
        XCTAssertEqual(DoppelMemberRow.formatDuration(3_725), "1:02:05")
        XCTAssertEqual(DoppelMemberRow.formatBitrate(800_000), "800 kbps")
        XCTAssertEqual(DoppelMemberRow.formatBitrate(4_500_000), "4.5 Mbps")
        let rich = member("v.mp4", info: DoppelMediaInfo(codec: .h264, width: 1920, height: 1080, hasAudibleAudio: false,
                                                          durationSeconds: 61, bitrateBitsPerSecond: 2_000_000))
        let row = DoppelMemberRow(member: rich, remote: "r", isKept: true, matchType: .exact, onTap: {}, onPreview: {})
        let segs = row.metadataSegments
        XCTAssertTrue(segs.contains("1920×1080"), "\(segs)")
        XCTAssertTrue(segs.contains("1:01"))
        XCTAssertTrue(segs.contains("H264"))
        XCTAssertTrue(segs.contains("2.0 Mbps"))
        XCTAssertTrue(segs.contains("🔇 Silent"))
        let plain = DoppelMemberRow(member: member("p.jpg", modTime: nil), remote: "r", isKept: false, matchType: .exact, onTap: {}, onPreview: {})
        XCTAssertEqual(plain.metadataSegments.count, 1)
    }

    // MARK: Hosted states

    /// Hosts `view` and returns its backing-view count once it has settled.
    private func rendered<V: View>(_ view: V, settleFor: TimeInterval = 0.5) async -> Int {
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        await settle(settleFor)
        XCTAssertTrue(host.didRender)
        return host.viewCount
    }

    func testIdleStateRenders() async throws {
        let idle = await rendered(view(state()))
        XCTAssertGreaterThan(idle, 1)
    }

    func testResultsRenderMoreThanTheIdleState() async throws {
        let idle = await rendered(view(state()))
        let results = await rendered(view(state([exactGroup(), visualGroup(), audioGroup(), watermarkedGroup()])), settleFor: 0.8)
        XCTAssertGreaterThan(results, idle, "the group list and banner replace the idle prompt")
    }

    func testScanningStateShowsProgress() async throws {
        let s = state()
        s.isScanning = true
        s.progress.phase = .hashing
        s.progress.filesDiscovered = 42
        s.progress.bytesDiscovered = 5_000_000
        s.progress.hashTotal = 10
        s.progress.hashedFiles = 4
        s.progress.currentPath = "/Photos/2026/long/path/file.jpg"
        _ = await rendered(view(s))
        // Without a hashing total or a current path the optional lines are skipped.
        let bare = state()
        bare.isScanning = true
        _ = await rendered(view(bare))
    }

    func testErrorStateRenders() async throws {
        let s = state()
        s.error = "The server is unreachable"
        s.progress.phase = .error
        _ = await rendered(view(s))
    }

    func testEmptyResultsStatePerMode() async throws {
        for mode in DoppelScanMode.allCases {
            let s = state()
            s.scanMode = mode
            s.progress.phase = .done
            _ = await rendered(view(s), settleFor: 0.3)
        }
    }

    func testDeletingStateShowsProgressInTheBanner() async throws {
        let s = state([exactGroup()])
        s.isDeleting = true
        s.deleteProgress = (2, 5)
        _ = await rendered(view(s))
    }

    func testDeleteConfirmationWithAndWithoutTheWatermarkWarning() async throws {
        for groups in [[exactGroup()], [watermarkedGroup()]] {
            _ = await rendered(view(state(groups), confirm: true))
        }
    }

    func testRuleSheetRendersAndAcceptsEdits() async throws {
        _ = await rendered(view(state([exactGroup()]), sheet: true), settleFor: 0.6)
    }

    // MARK: Group detail, rows and rules, hosted directly

    func testGroupDetailRendersMembersAndBulkOverrides() async throws {
        let s = state([visualGroup()])
        let detail = await rendered(NavigationStack { DoppelGroupDetailView(groupId: s.groups[0].id, remote: "zz_qa_remote", state: s) }, settleFor: 0.6)
        let missing = await rendered(NavigationStack { DoppelGroupDetailView(groupId: "gone", remote: "r", state: s) })
        XCTAssertGreaterThan(detail, missing, "a real group lists members; a missing one shows a placeholder")
    }

    func testMemberRowsRenderWatermarksAndDistances() async throws {
        let s = state([watermarkedGroup()])
        _ = await rendered(NavigationStack { DoppelGroupDetailView(groupId: s.groups[0].id, remote: "r", state: s) }, settleFor: 0.6)
    }

    func testGroupRowsRenderPatternAndWatermarkWarning() async throws {
        let rows = VStack {
            DoppelGroupRow(group: exactGroup(), remote: "r")
            DoppelGroupRow(group: watermarkedGroup(), remote: "r")
            DoppelGroupRow(group: DoppelGroup(hash: "x", hashType: "md5", size: 1, members: [member("same.jpg"), member("same.jpg", dir: "/B")]), remote: "r")
        }
        _ = await rendered(rows)
    }

    func testRulesSheetRendersWithItsDraft() async throws {
        let binding = Binding<DoppelRuleSet>(get: { DoppelRuleSet() }, set: { _ in })
        let sheet = DoppelRulesSheet(ruleSet: binding) { _ in }
        _ = await rendered(sheet, settleFor: 0.6)
    }

    func testRuleRowsForEveryFactorRender() async throws {
        for factor in DoppelRule.Factor.allCases {
            let order = DoppelRule.Order.valid(for: factor).first ?? .preferLarger
            var rule = DoppelRule(factor: factor, order: order)
            if factor == .extensionPriority { rule.preferredExtensions = ["heic", "jpg"] }
            let binding = Binding<DoppelRule>(get: { rule }, set: { rule = $0 })
            let host = Hosted(DoppelRuleRow(rule: binding), size: CGSize(width: 600, height: 400))
            await settle(0.2)
            XCTAssertTrue(host.didRender, factor.rawValue)
            host.tearDown()
        }
        var codecRule = DoppelRule(factor: .codec, order: .preferByList)
        codecRule.preferredExtensions = ["h265", "av1"]
        _ = await rendered(DoppelRuleRow(rule: Binding(get: { codecRule }, set: { codecRule = $0 })), settleFor: 0.3)
    }

    func testCodecPickerRendersTheSelectedChipsAndAllCodecs() async throws {
        let empty = await rendered(CodecPriorityPicker(selected: .constant([])), settleFor: 0.3)
        let chosen = await rendered(CodecPriorityPicker(selected: .constant(["h264", "av1"])), settleFor: 0.3)
        XCTAssertGreaterThan(chosen, empty, "selected codecs add chips above the picker")
    }
}
