//
//  ICloudReshapeDisplayTests.swift
//  EnterSpaceTests
//
//  The words the "Merge Split iCloud Backups" window shows, now that they live
//  on the runner's types rather than inside the view.
//

#if os(macOS)

import XCTest
@testable import EnterSpace

@MainActor
final class ICloudReshapeDisplayTests: XCTestCase {

    private typealias Runner = ICloudReshapeRunner

    private func row(_ stage: Runner.ProbeStage, entries: Int = 0,
                     path: String = "Backup/iCloud Drive", other: Bool = false) -> Runner.ProbeRow {
        Runner.ProbeRow(destinationKey: "Ark:\(path)", syncName: "iCloud Drive", remoteLabel: "Ark",
                        destinationPath: path, onAnotherDevice: other, stage: stage, entriesRead: entries)
    }

    func testEveryStageHasItsOwnSymbol() {
        let stages: [Runner.ProbeStage] = [
            .waiting, .queuedBehind(nil), .readingTopLevel, .planned, .cancelled,
            .skipped, .timedOut, .notAttempted,
        ]
        XCTAssertEqual(Set(stages.map(\.symbolName)).count, stages.count)
        XCTAssertEqual(Runner.ProbeStage.readingAppsFolder.symbolName,
                       Runner.ProbeStage.readingTopLevel.symbolName)
    }

    func testRowDetailSaysWhatIsHappeningAndHowMuchWasRead() {
        let table: [(Runner.ProbeStage, Int, String)] = [
            (.waiting, 0, "waiting"),
            (.queuedBehind("Vault:Backup"), 0, "waiting for ‘Vault:Backup’ to finish"),
            (.queuedBehind(nil), 0, "waiting for the rclone queue"),
            (.readingTopLevel, 0, "reading the top level"),
            (.readingTopLevel, 1, "reading the top level — 1 item"),
            (.readingAppsFolder, 12, "reading ‘Apps’ — 12 items"),
            (.planned, 6, "read — 6 items"),
            (.cancelled, 3, "cancelled"),
            (.skipped, 0, "no backup pair"),
            (.timedOut, 0, "no answer — left unread"),
            (.notAttempted, 0, "not read"),
        ]
        for (stage, entries, expected) in table {
            XCTAssertEqual(row(stage, entries: entries).detail, expected, "\(stage)")
        }
        // A queue wait is never described as reading the destination.
        XCTAssertFalse(row(.queuedBehind("x")).detail.contains("reading"))
    }

    func testSecondaryLineNamesTheRemoteThePathAndAnotherMac() {
        XCTAssertEqual(row(.waiting).secondaryLine, "Ark — Backup/iCloud Drive")
        XCTAssertEqual(row(.waiting, path: "").secondaryLine, "Ark")
        XCTAssertEqual(row(.waiting, other: true).secondaryLine, "Ark — Backup/iCloud Drive · on another Mac")
    }

    func testNextStepLineFollowsThePhase() async {
        let suite = "ICloudReshapeDisplayTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let env = FakeReshapeEnvironment(journalDefaults: defaults)
        let runner = Runner(environment: env, timing: .instant)

        XCTAssertFalse(runner.isWorking)
        XCTAssertNil(runner.currentFailure)
        XCTAssertTrue(runner.nextStepLine?.hasPrefix("Checking reads your destinations") == true)

        // A read that found nothing has nothing to say next.
        await runner.probe()
        XCTAssertEqual(runner.phase, .ready)
        XCTAssertNil(runner.nextStepLine)
    }

    func testWorkingLabelDefaultsToMeasuring() {
        let suite = "ICloudReshapeDisplayTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let runner = Runner(environment: FakeReshapeEnvironment(journalDefaults: defaults), timing: .instant)
        // Not running, not probing: the only other busy state is sizing.
        XCTAssertEqual(runner.workingLabel, "Measuring…")
    }
}

#endif
