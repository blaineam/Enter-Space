//
//  DestinationCleanupViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the "Clean Up Destination" sheet in every phase it has: intro,
//  scanning, findings (evidence and inference sections, armed and unarmed),
//  nothing found, deleting, the outcome with refused and failed rows, and the
//  problem notice. The scan path runs for real against a fake in-memory
//  remote, so a refused sync and a failing listing reach their problem
//  notices too. Nothing here can reach a real destination: the remote is a
//  fake and the "local source" is a path that does not exist.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private final class CountingCleanupRemote: DestinationCleanupRemote, @unchecked Sendable {
    private let lock = NSLock()
    private let objects: [DestinationObject]
    private let failure: Error?
    private var lists = 0
    init(objects: [DestinationObject] = [], failure: Error? = nil) {
        self.objects = objects
        self.failure = failure
    }
    private func bump() { lock.lock(); lists += 1; lock.unlock() }
    var listCount: Int { lock.lock(); defer { lock.unlock() }; return lists }
    func listObjects(fs: String) async throws -> [DestinationObject] {
        bump()
        if let failure { throw failure }
        return objects
    }
    func deleteObject(fs: String, remote: String) async throws {}
}

@MainActor
final class DestinationCleanupViewHostingTests: SyncUIHostingCase {

    private func cleanupSync(_ configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        var s = Self.sync("Home backup", type: .sync, source: "/nonexistent-qa-source", destinationRemote: "Stronghold",
                          destination: "Backup/Home")
        configure(&s)
        return s
    }

    private let docker = DestinationObject(
        relativePath: "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", size: 3_958_241_161_216)
    private let staging = DestinationObject(
        relativePath: "Library/Containers/x/Data/tmp/TemporaryItems/.com.apple.Foundation.NSItemProvider.AB/a.h",
        size: 214_748_364_800)
    private let cache = DestinationObject(relativePath: "Library/Caches/com.apple.Safari/Cache.db", size: 1_073_741_824)
    private let blob = DestinationObject(relativePath: "Archive/unknown-blob.img", size: 42_949_672_960)

    private func plan(_ objects: [DestinationObject], warnings: [String] = []) -> DestinationCleanupPlan {
        var p = DestinationCleanup.classify(objects: objects)
        p.warnings = warnings
        return p
    }

    private func render(_ view: DestinationCleanupView, file: StaticString = #filePath, line: UInt = #line) {
        let h = hosted(view, size: CGSize(width: 640, height: 760))
        XCTAssertTrue(h.didRender, file: file, line: line)
        h.tearDown()
    }

    // MARK: Phases

    func testIntroScanningDeletingAndProblemPhases() {
        let sync = cleanupSync()
        render(DestinationCleanupView(sync: sync, remote: CountingCleanupRemote()))
        render(DestinationCleanupView(sync: sync, remote: CountingCleanupRemote(), initialPhase: .scanning))
        render(DestinationCleanupView(sync: sync, remote: CountingCleanupRemote(), initialPhase: .deleting))
        render(DestinationCleanupView(sync: sync, remote: CountingCleanupRemote(), initialPhase: .problem("Couldn't read Stronghold:Backup/Home: offline")))
    }

    func testNothingFoundNoticeSingularAndPlural() {
        let sync = cleanupSync()
        var one = DestinationCleanupPlan()
        one.objectsScanned = 1
        var many = DestinationCleanupPlan()
        many.objectsScanned = 812_004
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(one)))
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(many)))
    }

    func testFindingsWithEvidenceAndInference() {
        let sync = cleanupSync()
        let p = plan([docker, staging, cache, blob], warnings: ["Peers propagate deletes", "The junk will come back"])
        XCTAssertFalse(p.confidentCandidates.isEmpty)
        XCTAssertFalse(p.unexplainedCandidates.isEmpty)
        // Pre-ticked evidence only.
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(p), initialSelection: p.defaultSelection))
        // Nothing ticked.
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(p)))
        // Armed, with an unexplained row ticked as well.
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(p),
                                      initialSelection: p.defaultSelection.union([blob.relativePath]),
                                      initialReviewed: true))
    }

    func testFindingsWithOnlyOneKind() {
        let sync = cleanupSync()
        let evidence = plan([cache])
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(evidence), initialSelection: evidence.defaultSelection))
        let inference = plan([blob])
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(inference)))
    }

    func testSparseEvidenceRowExplainsTheMeasurement() {
        let sync = cleanupSync()
        var p = DestinationCleanupPlan()
        p.objectsScanned = 3
        p.bytesScanned = 3_958_241_161_216
        p.candidates = [DestinationCleanupCandidate(
            relativePath: docker.relativePath, size: docker.size,
            reason: .sparseAtSource(SparseFileGuard.Measurement(apparentBytes: 3_958_241_161_216,
                                                                  allocatedBytes: 4_831_838_208)))]
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(p), initialSelection: p.defaultSelection))
    }

    func testOutcomeShowsDeletedRefusedAndFailed() {
        let sync = cleanupSync()
        var out = DestinationCleanupOutcome()
        out.deletedPaths = ["a", "b"]
        out.deletedBytes = 5_000_000_000
        out.refusedPaths = [.init(path: "kept.bin", reason: "it no longer matches a built-in rule")]
        out.failedPaths = [.init(path: "stuck.bin", error: "remote said no")]
        render(DestinationCleanupView(sync: sync, initialPhase: .finished(out)))
        var one = DestinationCleanupOutcome()
        one.deletedPaths = ["only"]
        render(DestinationCleanupView(sync: sync, initialPhase: .finished(one)))
        render(DestinationCleanupView(sync: sync, initialPhase: .finished(DestinationCleanupOutcome())))
    }

    func testLocalDestinationSyncRenders() {
        let sync = cleanupSync { $0.destinationRemote = nil; $0.destinationPath = "/Volumes/Ark/Backup" }
        render(DestinationCleanupView(sync: sync, initialPhase: .loaded(plan([cache]))))
        render(DestinationCleanupView(sync: sync))
    }

    // MARK: The scan, for real

    private func untilScanned(_ remote: CountingCleanupRemote) async {
        for _ in 0..<3_000 where remote.listCount == 0 {
            await Task.yield()
            ViewHost.spin(0.002)
        }
    }

    func testScanOnAppearReadsTheDestinationOnce() async {
        let remote = CountingCleanupRemote(objects: [docker, staging, cache, blob])
        let view = DestinationCleanupView(sync: cleanupSync(), remote: remote, scanOnAppear: true)
        await ViewHost.session(view, size: CGSize(width: 640, height: 760)) { host in
            await untilScanned(remote)
            await host.settle()
            XCTAssertEqual(remote.listCount, 1)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
    }

    func testScanOfAnEmptyDestinationShowsNothingToCleanUp() async {
        let remote = CountingCleanupRemote(objects: [DestinationObject(relativePath: "Documents/a.pdf", size: 10)])
        await ViewHost.session(DestinationCleanupView(sync: cleanupSync(), remote: remote, scanOnAppear: true)) { host in
            await untilScanned(remote)
            await host.settle()
            XCTAssertEqual(remote.listCount, 1)
        }
    }

    func testScanFailureBecomesAProblemNotice() async {
        let remote = CountingCleanupRemote(failure: NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "offline"]))
        await ViewHost.session(DestinationCleanupView(sync: cleanupSync(), remote: remote, scanOnAppear: true)) { host in
            await untilScanned(remote)
            await host.settle()
            XCTAssertEqual(remote.listCount, 1)
        }
    }

    func testRefusedSyncNeverReadsTheDestination() async {
        let remote = CountingCleanupRemote(objects: [docker])
        let photos = cleanupSync { $0.syncType = .photosBackup }
        await ViewHost.session(DestinationCleanupView(sync: photos, remote: remote, scanOnAppear: true)) { host in
            await host.settle(passes: 30)
            XCTAssertEqual(remote.listCount, 0)
        }
    }
}
