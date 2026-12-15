//
//  SQLiteSuspensionLockTests.swift
//  EnterSpaceTests
//
//  0xdead10cc regression. RunningBoard SIGKILLs a process that is suspended
//  while it holds a file lock on a file in a shared (App Group) container. An
//  IDLE SQLite connection in WAL mode holds a shared fcntl lock on the -shm
//  file's DMS byte (offset 128) for as long as the connection is open — no
//  transaction needed — so every long-lived WAL store in the App Group
//  (media index, backup catalog, bandwidth…) killed the app the moment it
//  suspended. The fix closes those connections on `didEnterBackground` and
//  reopens them lazily.
//
//  The probe is real: an open-file-description lock query (F_OFD_GETLK) on the
//  -shm DMS byte, which reports POSIX locks held by this very process.
//  Hermetic: temp dirs, explicit KEK, no Keychain / App Group.
//

import XCTest
import SQLite3
#if os(iOS)
import UIKit
#endif
@testable import EnterSpace

final class SQLiteSuspensionLockTests: XCTestCase {

    private var dir: URL!
    private let schema = "CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY, v TEXT);"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sqlite-suspension-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// True when SOME lock is held on the WAL-index DMS byte of `dbURL`.
    private func holdsDMSLock(_ dbURL: URL) -> Bool {
        let fd = open(dbURL.path + "-shm", O_RDWR)
        guard fd >= 0 else { return false }   // no -shm: no WAL connection
        defer { close(fd) }
        var fl = flock()
        fl.l_start = 128            // UNIX_SHM_DMS
        fl.l_len = 1
        fl.l_type = Int16(F_WRLCK)
        fl.l_whence = Int16(SEEK_SET)
        let F_OFD_GETLK: Int32 = 92
        guard fcntl(fd, F_OFD_GETLK, &fl) == 0 else { return false }
        return fl.l_type != Int16(F_UNLCK)
    }

    private func makeStore(_ name: String = "shared.sqlite") throws -> EncryptedSQLiteStore {
        try EncryptedSQLiteStore(at: dir.appendingPathComponent(name), schema: schema,
                                 kekSource: .stableWithLegacyFallback(stable: "k", legacy: { [] }),
                                 releasesOnSuspension: true)
    }

    private func insert(_ store: EncryptedSQLiteStore, _ id: String) {
        var stmt: OpaquePointer?
        XCTAssertEqual(store.prepare("INSERT OR REPLACE INTO items(id, v) VALUES (?, 'x')", &stmt), SQLITE_OK)
        sqlite3_bind_text(stmt, 1, id, -1, ENC_SQLITE_TRANSIENT)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)
    }

    private func count(_ store: EncryptedSQLiteStore) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM items", &stmt) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
    }

    /// Documents the root cause: an idle open WAL connection holds the lock.
    func testIdleOpenWALConnectionHoldsALock() throws {
        let store = try makeStore()
        insert(store, "a")
        XCTAssertTrue(holdsDMSLock(store.url), "premise: an idle WAL connection holds the shm DMS lock")
    }

    func testReleaseForSuspensionDropsEveryLockAndReopensLazily() throws {
        let store = try makeStore()
        insert(store, "a")
        EncryptedSQLiteStore.releaseAllForSuspension()
        XCTAssertFalse(store.isOpen)
        XCTAssertFalse(holdsDMSLock(store.url), "no lock may be held when the process suspends")

        // Foreground: the next use reopens transparently; data survived.
        XCTAssertEqual(count(store), 1)
        insert(store, "b")
        XCTAssertEqual(count(store), 2)
        XCTAssertTrue(store.isOpen)
    }

    func testOpenTransactionIsNotReleasedFromUnderItsOwner() throws {
        let store = try makeStore()
        store.withTransaction {
            insert(store, "a")
            EncryptedSQLiteStore.releaseAllForSuspension()   // must not yank a live transaction
            insert(store, "b")
        }
        XCTAssertEqual(count(store), 2)
        EncryptedSQLiteStore.releaseAllForSuspension()
        XCTAssertFalse(holdsDMSLock(store.url))
    }

    func testExplicitlyClosedStoreStaysClosed() throws {
        let store = try makeStore()
        store.close()
        XCTAssertNil(store.handleForTesting)
        EncryptedSQLiteStore.releaseAllForSuspension()
        XCTAssertFalse(store.isOpen)
    }

    func testStoreNotInSharedContainerIsLeftOpen() throws {
        let store = try EncryptedSQLiteStore(at: dir.appendingPathComponent("private.sqlite"), schema: schema,
                                             kekSource: .stableWithLegacyFallback(stable: "k", legacy: { [] }),
                                             releasesOnSuspension: false)
        EncryptedSQLiteStore.releaseAllForSuspension()
        XCTAssertTrue(store.isOpen)
    }

    /// A store reopened by background work AFTER the didEnterBackground release
    /// would otherwise sit open — holding the -shm lock — until the process
    /// suspends. Reopening while suspending must schedule another release.
    func testReopenWhileSuspendingSchedulesAnotherRelease() throws {
        let store = try makeStore()
        insert(store, "a")
        EncryptedSQLiteStore.releaseAllForSuspension()
        XCTAssertFalse(store.isOpen)

        var releases = 0
        let savedProbe = EncryptedSQLiteStore.suspendingProbe
        let savedHandler = EncryptedSQLiteStore.reopenWhileSuspendingHandler
        defer {
            EncryptedSQLiteStore.suspendingProbe = savedProbe
            EncryptedSQLiteStore.reopenWhileSuspendingHandler = savedHandler
        }
        EncryptedSQLiteStore.suspendingProbe = { true }
        EncryptedSQLiteStore.reopenWhileSuspendingHandler = { releases += 1 }

        XCTAssertEqual(count(store), 1)          // background work reopens it
        XCTAssertEqual(releases, 1, "a reopen while suspending must schedule a re-release")
        XCTAssertGreaterThan(count(store), 0)    // already open: no second schedule
        XCTAssertEqual(releases, 1)
    }

    /// A store can be CREATED by background work too (the stores are lazy
    /// singletons). It holds the same lock as a reopened one.
    func testStoreCreatedWhileSuspendingSchedulesARelease() throws {
        var releases = 0
        let savedProbe = EncryptedSQLiteStore.suspendingProbe
        let savedHandler = EncryptedSQLiteStore.reopenWhileSuspendingHandler
        defer {
            EncryptedSQLiteStore.suspendingProbe = savedProbe
            EncryptedSQLiteStore.reopenWhileSuspendingHandler = savedHandler
        }
        EncryptedSQLiteStore.suspendingProbe = { true }
        EncryptedSQLiteStore.reopenWhileSuspendingHandler = { releases += 1 }

        let store = try makeStore()
        XCTAssertTrue(store.isOpen)
        XCTAssertEqual(releases, 1, "a store opened while suspending must schedule its release")
    }

    func testReopenInForegroundDoesNotScheduleRelease() throws {
        let store = try makeStore()
        EncryptedSQLiteStore.releaseAllForSuspension()
        var releases = 0
        let savedProbe = EncryptedSQLiteStore.suspendingProbe
        let savedHandler = EncryptedSQLiteStore.reopenWhileSuspendingHandler
        defer {
            EncryptedSQLiteStore.suspendingProbe = savedProbe
            EncryptedSQLiteStore.reopenWhileSuspendingHandler = savedHandler
        }
        EncryptedSQLiteStore.suspendingProbe = { false }
        EncryptedSQLiteStore.reopenWhileSuspendingHandler = { releases += 1 }
        _ = count(store)
        XCTAssertEqual(releases, 0)
    }

    /// When the background runway expires, iOS suspends as soon as the
    /// assertion ends. A writer that has just been told to stop still holds the
    /// lock, so the assertion must outlive its transaction.
    func testExpiredRunwayEndsTheAssertionOnlyAfterLocksAreReleased() throws {
        let store = try makeStore()
        let began = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            store.withTransaction {
                self.insert(store, "a")
                began.signal()
                Thread.sleep(forTimeInterval: 0.3)
            }
            finished.signal()
        }
        XCTAssertEqual(began.wait(timeout: .now() + 5), .success)
        defer { returnToForeground() }

        var lockedAtEnd: Bool?
        AppSuspensionGate.expireRunway {
            lockedAtEnd = self.holdsDMSLock(store.url)
        }
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(lockedAtEnd, false, "the assertion ended while a SQLite lock was held")
        XCTAssertEqual(count(store), 1)
    }

    /// A writer that never finishes must not hang the expiration handler: iOS
    /// kills an app whose handler does not return.
    func testExpiredRunwayGivesUpOnAWriterThatDoesNotFinish() throws {
        let store = try makeStore()
        var ended = false
        defer { returnToForeground() }
        store.withTransaction {
            let started = Date()
            AppSuspensionGate.expireRunway { ended = true }
            XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        }
        XCTAssertTrue(ended)
    }

    /// On iOS an expired runway really does flip the process-wide flag; put it
    /// back, or every later test in the host sees a suspending app.
    private func returnToForeground() {
        #if os(iOS)
        AppSuspensionGate.install()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertFalse(AppSuspensionGate.isSuspending)
        #endif
    }

    // MARK: - The release must not free a handle a caller is about to use

    /// `BackupCatalog` is the store this crashed in: EXC_BREAKPOINT, "os_unfair_lock
    /// is corrupt", in `sqlite3LockAndPrepare` under `BackupCatalog.runs`. The
    /// suspension release does not take the catalog's lock, so it could close the
    /// connection after a query had read the pointer and before SQLite used it.
    ///
    /// Deterministic: the seam runs the release from another thread at the exact
    /// point a caller holds the handle. It has to wait for the caller to finish.
    func testSuspensionReleaseCannotFreeTheHandleACatalogQueryIsUsing() throws {
        let catalog = try BackupCatalog(at: dir.appendingPathComponent("catalog.sqlite"),
                                        kekSource: .stableWithLegacyFallback(stable: "k", legacy: { [] }),
                                        releasesOnSuspension: true)
        let syncID = UUID()
        let now = Date()
        XCTAssertTrue(catalog.record(BackupManifest(
            runID: UUID(), syncID: syncID, syncName: "race",
            startedAt: now, finishedAt: now,
            sourceFs: "/src", destinationFs: "b2:dst",
            backupDirFs: nil, outcome: .completed,
            stats: BackupManifest.Stats(filesTransferred: 1),
            versionedEntries: [], liveEntries: [], treeCoverage: .full)))

        let store = try XCTUnwrap(catalog.storeForTesting)
        let released = DispatchSemaphore(value: 0)
        var armed = true
        var releaseWonTheRace = false
        EncryptedSQLiteStore.setConnectionVendedHookForTesting { vended in
            guard vended === store, armed else { return }
            armed = false
            Thread.detachNewThread {
                store.releaseForSuspension()
                released.signal()
            }
            releaseWonTheRace = released.wait(timeout: .now() + 1) == .success
        }
        defer { EncryptedSQLiteStore.setConnectionVendedHookForTesting(nil) }

        let runs = catalog.runs(syncID: syncID)

        XCTAssertFalse(armed, "the seam never ran, so this test proved nothing")
        XCTAssertFalse(releaseWonTheRace, "the release closed the handle while a query held it")
        XCTAssertEqual(runs.count, 1)

        // Once the query is done the release goes through, so no lock survives
        // into suspension, and the next query reopens transparently.
        XCTAssertEqual(released.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(store.isOpen)
        XCTAssertFalse(holdsDMSLock(store.url))
        XCTAssertEqual(catalog.runs(syncID: syncID).count, 1)
    }

    /// The fix leans on this: a release may land between a query's prepare and its
    /// step, and `sqlite3_close_v2` must leave that statement working.
    func testAStatementPreparedBeforeAReleaseStillFinishes() throws {
        let store = try makeStore()
        insert(store, "a")
        var stmt: OpaquePointer?
        XCTAssertEqual(store.prepare("SELECT COUNT(*) FROM items", &stmt), SQLITE_OK)
        XCTAssertTrue(store.releaseForSuspension())
        XCTAssertFalse(store.isOpen)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 1)
        sqlite3_finalize(stmt)
        XCTAssertFalse(holdsDMSLock(store.url), "finalizing the last statement must drop the lock")
    }

    /// The crash itself, unscripted. This aborted within seconds before the fix.
    func testCatalogQueriesSurviveAStormOfReleases() throws {
        let catalog = try BackupCatalog(at: dir.appendingPathComponent("storm.sqlite"),
                                        kekSource: .stableWithLegacyFallback(stable: "k", legacy: { [] }),
                                        releasesOnSuspension: true)
        let store = try XCTUnwrap(catalog.storeForTesting)
        let id = UUID()
        let deadline = Date().addingTimeInterval(3)
        let readers = DispatchGroup()
        for _ in 0..<6 {
            readers.enter()
            Thread.detachNewThread {
                while Date() < deadline {
                    _ = catalog.runs(syncID: id)
                    _ = catalog.knownSyncIDs()
                }
                readers.leave()
            }
        }
        while Date() < deadline { store.releaseForSuspension() }
        readers.wait()
        store.releaseForSuspension()
        XCTAssertFalse(store.isOpen)
    }

    #if os(iOS)
    /// The real lifecycle edge: didEnterBackground, then the foreground edge.
    func testDidEnterBackgroundReleasesLocks() async throws {
        AppSuspensionGate.install()
        let store = try makeStore()
        insert(store, "a")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let deadline = Date().addingTimeInterval(15)
        while store.isOpen && Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(holdsDMSLock(store.url))
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertEqual(count(store), 1)
    }
    #endif
}
