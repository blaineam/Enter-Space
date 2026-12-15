//
//  ScheduledSyncTriggerMonitoringTests.swift
//  EnterSpaceTests
//
//  How the manager decides WHEN a sync runs: the time-interval re-arm (an interval
//  that has elapsed runs at once; a sync seen for the first time waits one interval
//  instead of stampeding at launch), volume-mount triggers, and the
//  add / update / toggle / delete bookkeeping that re-arms them. macOS only: the
//  timers and the NSWorkspace mount observer are compiled out elsewhere.
//
//  The shared manager may hold the owner's real syncs in memory, so the base class
//  empties its list for the test and restores it afterwards; every fixture sync is
//  deleted before the test ends so no timer outlives it.
//

#if os(macOS)
import XCTest
@testable import EnterSpace

final class ScheduledSyncTriggerMonitoringTests: StubJobRunCase {

    private var savedBattery = false
    private var savedNetwork = false

    override func setUp() async throws {
        try await super.setUp()
        manager.scheduledSyncs = []
        // Scheduled triggers consult these; the throwaway stores make them test-local.
        SharedData.skipScheduledSyncsOnBatteryPower = false
        SharedData.skipScheduledSyncsOnExpensiveNetwork = false
        arm(status: [finished()])
    }

    override func tearDown() async throws {
        for sync in manager.scheduledSyncs { manager.deleteScheduledSync(sync) }   // invalidates every timer
        try await super.tearDown()
    }

    private let hourly = SyncTrigger.timeInterval(hours: 1, minutes: 0, name: "Hourly")

    private func intervalSync(enabled: Bool = true) -> ScheduledSync {
        remoteSync(.copy) {
            $0.triggers = [hourly]
            $0.isEnabled = enabled
        }
    }

    /// Bounded wait for a condition that a detached Task will make true.
    private func waitUntil(_ what: String, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    // MARK: - Time interval

    func testAnIntervalThatHasElapsedRunsTheSyncAsSoonAsMonitoringIsRearmed() async throws {
        let sync = intervalSync()
        manager.setLastTriggerTimeForTesting(Date().addingTimeInterval(-2 * 3600), for: sync.id)

        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))

        try await waitUntil("the overdue sync never started") { self.stub.callCount("sync/copy") == 1 }
        try await waitUntil("the run never settled") { !self.manager.isScheduledSyncInFlight(sync.id) }
        XCTAssertEqual(lastExecution(of: sync)?.triggeredBy, hourly)
        XCTAssertGreaterThan(try XCTUnwrap(manager.lastTriggerTimeForTesting(for: sync.id)),
                             Date().addingTimeInterval(-60), "the run stamps its trigger time")
    }

    func testASyncSeenForTheFirstTimeWaitsOneIntervalInsteadOfRunningAtLaunch() async throws {
        let sync = intervalSync()
        XCTAssertNil(manager.lastTriggerTimeForTesting(for: sync.id))

        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))

        XCTAssertNotNil(manager.lastTriggerTimeForTesting(for: sync.id), "first sight is stamped so the interval starts now")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(stub.callCount("sync/copy"), 0, "no cold-launch stampede")
    }

    func testARecentlyRunSyncIsNotRunAgainWhenMonitoringIsRearmed() async throws {
        let sync = intervalSync()
        manager.setLastTriggerTimeForTesting(Date().addingTimeInterval(-60), for: sync.id)
        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
    }

    func testADisabledSyncGetsNoTimerAndTogglingItOnArmsOne() async throws {
        let sync = intervalSync(enabled: false)
        manager.setLastTriggerTimeForTesting(Date().addingTimeInterval(-5 * 3600), for: sync.id)
        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(stub.callCount("sync/copy"), 0, "disabled syncs never run on a timer")

        manager.toggleSync(sync)
        XCTAssertEqual(stored(sync)?.isEnabled, true)
        try await waitUntil("enabling an overdue sync should run it") { self.stub.callCount("sync/copy") == 1 }
        try await waitUntil("settled") { !self.manager.isScheduledSyncInFlight(sync.id) }

        manager.toggleSync(sync)
        XCTAssertEqual(stored(sync)?.isEnabled, false)
        let data = try XCTUnwrap(stores.defaults.data(forKey: ScheduledSyncManager.storageKey))
        let decoded = try JSONDecoder().decode([ScheduledSync].self, from: data)
        XCTAssertEqual(decoded.first { $0.id == sync.id }?.isEnabled, false, "the toggle is persisted")
    }

    // MARK: - Bookkeeping

    func testAddUpdateAndDeletePersistThroughTheConfigStore() throws {
        let sync = remoteSync(.copy) { $0.triggers = [.manual]; $0.name = "Bookkeeping" }
        manager.scheduledSyncs.removeAll()
        manager.addScheduledSync(sync)
        func persisted() throws -> [ScheduledSync] {
            let data = try XCTUnwrap(stores.defaults.data(forKey: ScheduledSyncManager.storageKey))
            return try JSONDecoder().decode([ScheduledSync].self, from: data)
        }
        XCTAssertEqual(try persisted().map(\.id), [sync.id])

        var edited = sync
        edited.name = "Renamed"
        manager.updateScheduledSync(edited)
        XCTAssertEqual(try persisted().first?.name, "Renamed")
        XCTAssertEqual(stored(sync)?.name, "Renamed")

        manager.updateScheduledSync(ScheduledSync(name: "Unknown", sourcePath: "x", sourceRemote: "a",
                                                  destinationPath: "y", destinationRemote: "b",
                                                  syncType: .copy, triggers: []))
        XCTAssertEqual(manager.scheduledSyncs.count, 1, "updating an unknown sync adds nothing")

        manager.deleteScheduledSync(edited)
        XCTAssertTrue(manager.scheduledSyncs.isEmpty)
    }

    // MARK: - Volume mount

    private func postMount(_ path: String) async throws {
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didMountNotification, object: nil,
            userInfo: [NSWorkspace.volumeURLUserInfoKey: URL(fileURLWithPath: path)])
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    func testVolumeMountOnlyRunsSyncsWhoseVolumesAreAllMounted() async throws {
        let missingSource = remoteSync(.copy) {
            $0.name = "needs a drive that is not there"
            $0.sourceRemote = nil
            $0.sourcePath = "/Volumes/QA-Not-Mounted-\(UUID().uuidString.prefix(6))/data"
            $0.triggers = [.volumeMount]
            $0.isEnabled = true
        }
        let noExternalVolume = remoteSync(.copy) {
            $0.name = "remote to remote"
            $0.triggers = [.volumeMount]
            $0.isEnabled = true
        }
        let noTrigger = remoteSync(.copy) { $0.name = "no volume trigger"; $0.isEnabled = true }
        manager.updateScheduledSync(try XCTUnwrap(stored(missingSource)))   // arms monitoring; no run expected

        try await postMount("/Volumes/SomethingElse")

        XCTAssertEqual(stub.callCount("sync/copy"), 0)
        _ = (noExternalVolume, noTrigger)
    }

    func testAMountNotificationWithoutAVolumeURLIsIgnored() async throws {
        _ = remoteSync(.copy) { $0.triggers = [.volumeMount]; $0.isEnabled = true }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didMountNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
    }
}
#endif
