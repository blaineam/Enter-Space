//
//  UploadQueueMonitorTests.swift
//  EnterSpaceTests
//
//  The volume's upload queue as the person sees it: what the bridge reports, when it counts
//  as uploading or failing, when a failure is worth a notification, and what quitting does.
//  The bridge and the network are scripted fakes.
//

#if os(macOS)
import XCTest
@testable import EnterSpace

@MainActor
final class UploadQueueMonitorTests: XCTestCase {

    // MARK: - Fixtures

    /// Exactly what `RcloneVFSBridgeUploadStatus()` returns (rclone-fork durability.go).
    private let bridgeJSON = """
    {"remotes":[{"remote":"pcloud","queuedFiles":2,"uploadingFiles":1,"queuedBytes":3145728,
    "failingFiles":1,"items":[
    {"remote":"pcloud","path":"Docs/big.mov","size":2097152,"uploading":true,"tries":1,"retryIn":-0.5,"failing":false},
    {"remote":"pcloud","path":"Docs/stuck.txt","size":1048576,"uploading":false,"tries":3,"retryIn":4.0,"failing":true}]}],
    "queuedFiles":2,"queuedBytes":3145728,"failingFiles":1}
    """

    private func item(_ path: String, remote: String = "r", size: Int64 = 1_000_000, uploading: Bool = false,
                      tries: Int = 0, failing: Bool = false) -> UploadQueueItem {
        UploadQueueItem(remote: remote, path: path, size: size, uploading: uploading, tries: tries,
                        retryIn: 0, failing: failing)
    }

    private func status(_ items: [UploadQueueItem]) -> UploadQueueStatus {
        UploadQueueStatus(
            remotes: items.isEmpty ? [] : [RemoteUploads(
                remote: "r", queuedFiles: items.count, uploadingFiles: items.filter(\.uploading).count,
                queuedBytes: items.reduce(0) { $0 + $1.size }, failingFiles: items.filter(\.failing).count,
                items: items)],
            queuedFiles: items.count, queuedBytes: items.reduce(0) { $0 + $1.size },
            failingFiles: items.filter(\.failing).count)
    }

    private final class FakeNetwork: NetworkStabilityProviding {
        var onlineSince: Date?
        init(onlineSince: Date?) { self.onlineSince = onlineSince }
    }

    private struct FakeSource: UploadQueueSource {
        var currentStatus: UploadQueueStatus?
        var currentTransfers: [UploadTransfer] = []
        func status() -> UploadQueueStatus? { currentStatus }
        func transfers() -> [UploadTransfer] { currentTransfers }
        func rescue(into destination: URL, onlyFailing: Bool) -> UploadRescueResult? {
            UploadRescueResult(dest: destination.path, rescued: [], skipped: [])
        }
    }

    // MARK: - The bridge's JSON

    func testDecodesWhatTheBridgeSends() throws {
        let decoded = try JSONDecoder().decode(UploadQueueStatus.self, from: Data(bridgeJSON.utf8))
        XCTAssertEqual(decoded.queuedFiles, 2)
        XCTAssertEqual(decoded.queuedBytes, 3_145_728)
        XCTAssertEqual(decoded.failingFiles, 1)
        XCTAssertEqual(decoded.remotes.first?.remote, "pcloud")
        XCTAssertEqual(decoded.items.map(\.fileName), ["big.mov", "stuck.txt"])
        XCTAssertEqual(decoded.failingItems.map(\.path), ["Docs/stuck.txt"])
        XCTAssertEqual(decoded.uploadingItems.map(\.path), ["Docs/big.mov"])
        XCTAssertEqual(decoded.items[1].id, "pcloud/Docs/stuck.txt")
    }

    func testDecodesAnEmptyBridge() throws {
        let json = #"{"remotes":[],"queuedFiles":0,"queuedBytes":0,"failingFiles":0}"#
        let decoded = try JSONDecoder().decode(UploadQueueStatus.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.isEmpty)
        XCTAssertEqual(decoded, .empty)
    }

    func testDecodesARescueResult() throws {
        let json = """
        {"dest":"/tmp/out","rescued":[{"remote":"r","path":"a/b.txt","dest":"/tmp/out/r/a/b.txt","size":5}],
        "skipped":[{"remote":"r","path":"c.txt","size":9,"error":"only part of this file is on this Mac"}]}
        """
        let result = try JSONDecoder().decode(UploadRescueResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.rescued.first?.dest, "/tmp/out/r/a/b.txt")
        XCTAssertNil(result.rescued.first?.error)
        XCTAssertNotNil(result.skipped.first?.error)
    }

    // MARK: - Phase and summary

    func testPhases() {
        XCTAssertEqual(UploadQueueRules.phase(of: .empty), .idle)
        XCTAssertEqual(UploadQueueRules.phase(of: status([item("a", uploading: true)])), .uploading)
        XCTAssertEqual(UploadQueueRules.phase(of: status([item("a", uploading: true), item("b", tries: 3, failing: true)])), .failing,
                       "a failing file outranks a healthy upload")
    }

    func testSummaryLines() {
        XCTAssertEqual(UploadQueueRules.summary(.empty, bytesPerSecond: 0), "Everything is uploaded")

        let one = status([item("a", size: 5_000_000, uploading: true)])
        XCTAssertTrue(UploadQueueRules.summary(one, bytesPerSecond: 0).hasPrefix("Uploading 1 file · "), "singular")
        XCTAssertFalse(UploadQueueRules.summary(one, bytesPerSecond: 0).contains("/s"), "no speed until one is known")

        let two = status([item("a", uploading: true), item("b")])
        let line = UploadQueueRules.summary(two, bytesPerSecond: 4_000_000)
        XCTAssertTrue(line.hasPrefix("Uploading 2 files · "))
        XCTAssertTrue(line.hasSuffix("/s"), line)

        let failing = status([item("a", uploading: true), item("b", tries: 3, failing: true)])
        XCTAssertEqual(UploadQueueRules.summary(failing, bytesPerSecond: 1_000_000), "1 file couldn't upload · 2 files waiting")
    }

    func testPollingIsFastOnlyWhenThereIsSomethingToWatch() {
        XCTAssertEqual(UploadQueueRules.pollInterval(status: .empty, watching: false), 5)
        XCTAssertEqual(UploadQueueRules.pollInterval(status: .empty, watching: true), 1)
        XCTAssertEqual(UploadQueueRules.pollInterval(status: status([item("a")]), watching: false), 1)
    }

    // MARK: - Failure notification

    func testNotifiesOnlyOnceTheNetworkHasBeenStableAndAFileKeepsFailing() {
        let now = Date()
        let failing = [item("stuck", tries: 3, failing: true)]
        func decide(online: TimeInterval?, announced: Set<String> = [], last: Date? = nil) -> Bool {
            UploadQueueRules.shouldNotifyFailure(
                failing: failing, alreadyAnnounced: announced, lastAnnounced: last,
                onlineSince: online.map { now.addingTimeInterval(-$0) }, now: now)
        }
        XCTAssertFalse(decide(online: nil), "no network: an outage, not a problem with the file")
        XCTAssertFalse(decide(online: 30), "back online for 30s is not stable yet")
        XCTAssertTrue(decide(online: 300))
        XCTAssertFalse(decide(online: 300, announced: ["r/stuck"], last: now.addingTimeInterval(-60)),
                       "the same file is not announced twice in a row")
        XCTAssertTrue(decide(online: 300, announced: ["r/stuck"], last: now.addingTimeInterval(-7 * 3600)),
                      "but a long-standing one is raised again")
        XCTAssertFalse(UploadQueueRules.shouldNotifyFailure(failing: [], alreadyAnnounced: [], lastAnnounced: nil,
                                                            onlineSince: now.addingTimeInterval(-999), now: now))
    }

    func testANewFailingFileIsAnnouncedEvenSoonAfterAnother() {
        let now = Date()
        XCTAssertTrue(UploadQueueRules.shouldNotifyFailure(
            failing: [item("a", tries: 3, failing: true), item("b", tries: 3, failing: true)],
            alreadyAnnounced: ["r/a"], lastAnnounced: now.addingTimeInterval(-10),
            onlineSince: now.addingTimeInterval(-600), now: now))
    }

    func testMonitorTracksTheBridgeAndSpeedFromItsOwnTransfersOnly() {
        let monitor = UploadQueueMonitor(source: FakeSource(), network: FakeNetwork(onlineSince: nil))
        let queue = status([item("Docs/big.mov", uploading: true), item("Docs/next.mov")])
        monitor.apply(status: queue, transfers: [
            UploadTransfer(name: "Docs/big.mov", size: 100, bytes: 40, speed: 2_000_000),
            // A scheduled sync running at the same time must not count as upload speed.
            UploadTransfer(name: "Backups/other.bin", size: 100, bytes: 1, speed: 50_000_000),
        ])
        XCTAssertEqual(monitor.phase, .uploading)
        XCTAssertEqual(monitor.status.queuedFiles, 2)
        XCTAssertEqual(monitor.bytesPerSecond, 2_000_000, accuracy: 1)

        monitor.apply(status: queue, transfers: [])
        XCTAssertEqual(monitor.bytesPerSecond, 0, "no matching transfer means no speed claimed")

        monitor.apply(status: .empty, transfers: [])
        XCTAssertEqual(monitor.phase, .idle)
        XCTAssertEqual(monitor.summary, "Everything is uploaded")
    }

    func testRecoveryDefaultsToADatedFolderInsideTheContainer() {
        let base = URL(fileURLWithPath: "/tmp/support", isDirectory: true)
        let folder = UploadQueueRules.defaultRecoveryFolder(now: Date(timeIntervalSince1970: 0), base: base)
        XCTAssertTrue(folder.path.hasPrefix("/tmp/support/Enter Space/Upload Recovery/1970-01-01T00-00-00"), folder.path)
        XCTAssertFalse(folder.path.contains(":"), "no colons in a Finder-visible name")
    }

    func testSaveCopiesAsksTheBridgeForFailingFilesByDefault() async {
        let monitor = UploadQueueMonitor(source: FakeSource(), network: nil)
        let destination = URL(fileURLWithPath: "/tmp/recovered", isDirectory: true)
        let result = await monitor.saveCopies(to: destination)
        XCTAssertEqual(result?.dest, "/tmp/recovered")
    }

    // MARK: - Finish notice

    func testOnlyLongUploadsAreAnnouncedWhenTheyFinish() {
        XCTAssertFalse(UploadQueueRules.shouldAnnounceFinish(activeFor: 3, files: 1),
                       "a copy that finished inside a close's wait was already reported by Finder")
        XCTAssertTrue(UploadQueueRules.shouldAnnounceFinish(activeFor: 45, files: 2))
        XCTAssertFalse(UploadQueueRules.shouldAnnounceFinish(activeFor: 600, files: 0))
    }

    func testAnUploadPeriodEndsWhenTheQueueDrains() {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let monitor = UploadQueueMonitor(source: FakeSource(), network: nil, now: { clock })
        monitor.apply(status: status([item("a", uploading: true)]), transfers: [])
        XCTAssertEqual(monitor.phase, .uploading)
        clock.addTimeInterval(60)
        monitor.apply(status: .empty, transfers: [])
        XCTAssertEqual(monitor.phase, .idle, "draining returns to idle (the finish notice is posted, not asserted here)")
    }

    // MARK: - Quitting

    func testQuitAdvice() {
        XCTAssertEqual(UploadQueueRules.quitAdvice(.empty), .quit)
        let pending = status([item("a", size: 2_000_000), item("b", size: 3_000_000)])
        XCTAssertEqual(UploadQueueRules.quitAdvice(pending), .ask(files: 2, bytes: 5_000_000))
    }
}
#endif
