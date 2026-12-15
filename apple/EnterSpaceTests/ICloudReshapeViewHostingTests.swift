//
//  ICloudReshapeViewHostingTests.swift
//  EnterSpaceTests
//
//  The "Merge Split iCloud Backups" window hosted in every phase of its
//  runner: idle, probing (each row stage), ready with repairable and skipped
//  destinations (rename and copy-then-delete backends, measured and
//  unmeasured, already merged, blocked by a refusal), running with retry
//  progress, finished, and failed with its remedies. The runner is a private
//  instance on the fake environment (never the shared one), put in each state
//  through a DEBUG seam rather than by running a probe.
//

#if os(macOS)

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class ICloudReshapeViewHostingTests: SyncUIHostingCase {

    private typealias R = ICloudReshapeRunner
    private typealias Reshape = ICloudDestinationReshape

    private var defaults: UserDefaults!
    private var suite = ""
    private var runner: R!
    private let winSize = CGSize(width: 820, height: 900)

    override func setUp() async throws {
        try await super.setUp()
        suite = "ICloudReshapeViewHosting-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        runner = R(environment: FakeReshapeEnvironment(journalDefaults: defaults), timing: .instant)
    }

    override func tearDown() async throws {
        runner = nil
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func op(_ kind: Reshape.Operation.Kind, _ name: String, bytes: Int64 = 1_000_000, files: Int = 10,
                    known: Bool = true) -> Reshape.Operation {
        Reshape.Operation(
            id: Reshape.Operation.makeID(kind: kind, name: name), kind: kind,
            sourcePath: kind == .promote ? "Backup/Apps/\(name)" : "Backup/\(name)",
            targetPath: kind == .demote ? "Backup/com~apple~CloudDocs/\(name)" : (kind == .promote ? "Backup/\(name)" : nil),
            isDirectory: true, byteCount: bytes, fileCount: files, sizeKnown: known)
    }

    private func plan(key: String = "Ark:Backup", capability: Reshape.MoveCapability = .serverSideRename,
                      operations: [Reshape.Operation]? = nil, refusals: [Reshape.Refusal] = [],
                      reshaped: Bool = false, resumed: Bool = false, notes: [String] = []) -> Reshape.Plan {
        var p = Reshape.Plan(destinationKey: key, remote: String(key.split(separator: ":").first ?? "Ark"),
                             destinationPath: "Backup", backendType: "s3", capability: capability)
        p.operations = operations ?? [op(.createCloudDocsFolder, ""), op(.demote, "Documents"), op(.promote, "Pages"), op(.removeAppsFolder, "")]
        p.refusals = refusals
        p.alreadyReshaped = reshaped
        p.resumed = resumed
        p.alreadyDoneCount = resumed ? 2 : 0
        p.notes = notes
        p.leftInPlace = [".enterspace"]
        return p
    }

    private func candidate(_ p: Reshape.Plan, preflight: [Reshape.Refusal] = [], history: [String] = []) -> R.Candidate {
        R.Candidate(plan: p, preflightRefusals: preflight, historyLines: history,
                    primaryName: "iCloud Drive", companionName: "iCloud Drive (App Data)")
    }

    private var failure: Reshape.RepairFailure {
        Reshape.RepairFailure(
            destinationKey: "Ark:Backup", destinationName: "Ark", stepDescription: "Moving Documents",
            stepNumber: 2, stepCount: 4, reason: "rate limit exceeded",
            state: ["Step 1 finished", "Documents is still at its old path"],
            remedies: ["Press Retry", "Wait a few minutes"])
    }

    private func host() -> Hosted<some View> {
        hosted(ICloudReshapeView(runner: runner).environmentObject(rcloneManager), size: winSize)
    }

    private func assertRenders(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let h = host()
        XCTAssertGreaterThan(h.fittingSize.height, 0, message, file: file, line: line)
        h.tearDown()
    }

    // MARK: - Phases

    func testIdleWindowOffersTheCheck() {
        runner.installStateForTesting(phase: .idle)
        XCTAssertEqual(runner.phase, .idle)
        assertRenders("idle")
    }

    func testProbingShowsARowPerDestinationInEveryStage() {
        let stages: [R.ProbeStage] = [.waiting, .queuedBehind("Vault:Backup"), .queuedBehind(nil), .readingTopLevel,
                                      .readingAppsFolder, .planned, .cancelled, .skipped, .timedOut, .notAttempted]
        let rows = stages.enumerated().map { index, stage in
            R.ProbeRow(destinationKey: "Ark:Backup\(index)", syncName: "Sync \(index)", remoteLabel: "Ark",
                       destinationPath: index == 0 ? "" : "Backup\(index)", onAnotherDevice: index % 2 == 0,
                       stage: stage, entriesRead: index * 7)
        }
        runner.installStateForTesting(phase: .probing, probeRows: rows)
        XCTAssertTrue(runner.isProbing)
        XCTAssertTrue(runner.isWorking)
        assertRenders("probing")
        // Mid-way, with a sizing walk on top.
        runner.installStateForTesting(
            phase: .ready, probeRows: rows,
            sizing: R.SizingProgress(destinationKey: "Ark:Backup", completedMoves: 2, totalMoves: 5, currentPath: "Backup/Documents"))
        XCTAssertTrue(runner.isSizing)
        assertRenders("sizing")
    }

    func testReadyListsRepairableAndSkippedDestinations() {
        let repairable = candidate(plan(), history: ["Backup history keeps its dates"])
        let copyThenDelete = candidate(plan(key: "Vault:Backup", capability: .serverSideCopyThenDelete,
                                            operations: [op(.demote, "Documents", known: false), op(.promote, "Pages", known: false)]))
        let measuredCopy = candidate(plan(key: "Vault2:Backup", capability: .serverSideCopyThenDelete,
                                          operations: [op(.demote, "Documents", bytes: 29_000_000_000, files: 1_200)]))
        let resumed = candidate(plan(key: "Ark2:Backup", resumed: true, notes: ["A stale interrupted record was resolved"]))
        let merged = candidate(plan(key: "Done:Backup", operations: [], reshaped: true))
        let blocked = candidate(plan(key: "Odd:Backup", refusals: [.appsFolderMissing]),
                                preflight: [.cloudDocsFolderAlreadyExists])
        let collision = candidate(plan(key: "Clash:Backup", refusals: [.nameCollision(names: ["A", "B"]), .appsIsNotADirectory]))
        runner.installStateForTesting(
            phase: .ready, candidates: [repairable, copyThenDelete, measuredCopy, resumed, merged, blocked, collision],
            log: ["Read Ark:Backup", "Planned 4 steps"], lastProbedAt: Date(timeIntervalSince1970: 1_780_000_000))
        XCTAssertEqual(runner.repairableCandidates.count, 4)
        XCTAssertEqual(runner.skippedCandidates.count, 3)
        XCTAssertTrue(repairable.willRun)
        XCTAssertTrue(blocked.blocked)
        assertRenders("ready")
        for c in runner.candidates {
            XCTAssertFalse(c.displayLine.isEmpty, c.id)
        }
    }

    func testReadyWithNothingToDoShowsTheEmptyResult() {
        runner.installStateForTesting(phase: .ready, candidates: [])
        assertRenders("ready, no candidates")
        runner.installStateForTesting(phase: .ready, candidates: [candidate(plan(operations: [], reshaped: true))])
        assertRenders("ready, everything merged")
    }

    func testRunningShowsTheDeterminateProgressAndItsRetryLine() {
        let base = Reshape.RepairProgress(
            completedSteps: 3, totalSteps: 8, destinationNumber: 1, destinationCount: 2,
            destinationName: "Ark", stepNumber: 3, stepCount: 4, stepDescription: "Moving Documents")
        var retrying = base
        retrying.attempt = 2; retrying.maxAttempts = 4; retrying.retryDelayRemaining = 12
        var attempting = base
        attempting.attempt = 3; attempting.maxAttempts = 4
        for progress in [base, retrying, attempting] {
            runner.installStateForTesting(
                phase: .running(destinationKey: "Ark:Backup", operationID: "demote:Documents"),
                candidates: [candidate(plan())], repairProgress: progress)
            XCTAssertTrue(runner.isRunning)
            assertRenders("running \(progress.attempt)")
        }
    }

    func testFinishedHidesTheOfferAndShowsTheSummary() {
        runner.installStateForTesting(phase: .finished, candidates: [candidate(plan()), candidate(plan(key: "Odd:B", refusals: [.appsFolderMissing]))],
                                      log: ["Done"])
        assertRenders("finished")
    }

    func testFailureShowsTheStepTheStateAndTheRemedies() {
        runner.installStateForTesting(phase: .failed(failure), candidates: [candidate(plan())], log: ["Step 2 failed"])
        XCTAssertEqual(runner.currentFailure, failure)
        XCTAssertEqual(failure.headline, "Ark stopped at step 2 of 4: Moving Documents")
        assertRenders("failed")
    }
}

#endif
