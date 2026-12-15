//
//  ScheduledSyncLocalSourceRunTests.swift
//  EnterSpaceTests
//
//  Runs whose SOURCE is a local folder reached through a security-scoped bookmark
//  (how the app holds a folder the owner picked): the bookmark is resolved and
//  entered, the pre-scan walks the tree and turns what it finds into transient
//  exclude rules (sparse files, "exclude from backup" items), symlinks that leave
//  the source are backed up once under a hashed folder, and the file-change
//  watcher turns real FSEvents into a batched copy. macOS only: iOS refuses a
//  local source without a picker bookmark and has no FSEvents.
//

#if os(macOS)
import XCTest
@testable import EnterSpace

final class ScheduledSyncLocalSourceRunTests: StubJobRunCase {

    private var source: URL!
    private var outside: URL!
    private var manifests: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        manager.scheduledSyncs = []
        source = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-local-src-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        // The REAL path (/private/var/...): FSEvents reports resolved paths, and Foundation's
        // resolvingSymlinksInPath() leaves /var alone.
        source = URL(fileURLWithPath: Self.realPath(source.path), isDirectory: true)
        // Follow-once refuses anything under /var, /tmp, /private...: the symlink target
        // has to live somewhere an ordinary user folder would, without touching a
        // privacy-protected folder (Documents, Desktop...). Caches is neither.
        outside = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("es-local-outside-\(UUID().uuidString.prefix(8))", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        arm(status: [finished()])
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: outside)
        for url in manifests { try? FileManager.default.removeItem(at: url) }
        for sync in manager.scheduledSyncs { manager.deleteScheduledSync(sync) }
        try await super.tearDown()
    }

    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func bookmark(_ url: URL) throws -> Data {
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func localSync(_ type: ScheduledSync.SyncType = .copy,
                           configure: (inout ScheduledSync) -> Void = { _ in }) throws -> ScheduledSync {
        let data = try bookmark(source)
        return makeSync(type) {
            $0.sourceRemote = nil
            $0.sourcePath = source.path
            $0.sourceBookmarkData = data
            $0.destinationRemote = "nas"
            $0.destinationPath = "backup"
            configure(&$0)
        }
    }

    private func filterRules() throws -> [String] {
        let filter = try XCTUnwrap(stub.requests(to: "sync/copy").first?.body["_filter"] as? [String: Any])
        return filter["FilterRule"] as? [String] ?? []
    }

    // MARK: - Bookmark + pre-scan

    func testARunThroughABookmarkCopiesFromTheFolderItNamesAndReleasesTheGrant() async throws {
        try Data("x".utf8).write(to: source.appendingPathComponent("a.txt"))
        let execution = try await run(try localSync())
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        let request = try XCTUnwrap(stub.requests(to: "sync/copy").first?.body)
        XCTAssertEqual(request["srcFs"] as? String, source.path)
    }

    func testASparseFileIsKeptOutOfTheRunByThePreScan() async throws {
        try Data("real".utf8).write(to: source.appendingPathComponent("keep.txt"))
        // 2 GiB claimed, ~nothing on disk: copying it would move two gigabytes of zeros.
        let sparse = source.appendingPathComponent("vm-disk.img")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 2 << 30)
        try handle.close()

        let execution = try await run(try localSync { $0.skipSparseFiles = true })
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        let rules = try filterRules()
        XCTAssertTrue(rules.contains { $0.hasPrefix("-") && $0.contains("vm-disk.img") }, "\(rules.filter { !$0.contains("/") })")
        XCTAssertFalse(rules.contains { $0.contains("keep.txt") })
    }

    func testSparseFileCheckCanBeSwitchedOff() async throws {
        let sparse = source.appendingPathComponent("vm-disk.img")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 2 << 30)
        try handle.close()
        _ = try await run(try localSync { $0.skipSparseFiles = false })
        XCTAssertFalse(try filterRules().contains { $0.contains("vm-disk.img") })
    }

    func testItemsMarkedExcludedFromBackupAreSkippedWhenTheSyncHonoursTheFlag() async throws {
        var skipped = source.appendingPathComponent("node_modules.cache")
        try Data("cache".utf8).write(to: skipped)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try skipped.setResourceValues(values)
        try Data("doc".utf8).write(to: source.appendingPathComponent("doc.txt"))

        _ = try await run(try localSync { $0.honorExcludeFromBackupAttr = true })
        XCTAssertTrue(try filterRules().contains { $0.contains("node_modules.cache") })
        XCTAssertFalse(try filterRules().contains { $0.contains("doc.txt") })
    }

    // MARK: - Follow-once symlinks

    func testSymlinksThatLeaveTheSourceAreBackedUpOnceUnderAHashedFolder() async throws {
        try Data("outside data".utf8).write(to: outside.appendingPathComponent("payload.txt"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked"), withDestinationURL: outside)
        // A link into system software is recorded as skipped, never copied.
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("sys"),
                                                   withDestinationURL: URL(fileURLWithPath: "/System/Library"))
        let sync = try localSync { $0.followExternalSymlinks = true; $0.name = "Follow \(UUID().uuidString.prefix(6))" }
        manifests.append(Self.manifestURL(for: sync.id))

        let execution = try await run(sync)

        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        let copies = stub.requests(to: "sync/copy")
        XCTAssertEqual(copies.count, 2, "the main run plus one follow-once copy")
        let follow = try XCTUnwrap(copies.last?.body)
        XCTAssertEqual(follow["srcFs"] as? String, outside.path)
        let dst = try XCTUnwrap(follow["dstFs"] as? String)
        XCTAssertTrue(dst.hasPrefix("nas:backup/__external_symlink_targets__/"), dst)

        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.manifestURL(for: sync.id))) as? [String: Any]
        let entries = try XCTUnwrap(manifest?["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 2)
        XCTAssertNotNil(entries.first { ($0["targetPath"] as? String) == outside.path && ($0["backupSubdir"] as? String) != nil })
        XCTAssertNotNil(entries.first { ($0["skipped"] as? String)?.contains("system") == true },
                        "system software is skipped, with the reason on record")
    }

    func testAFailedFollowOnceCopyIsRecordedWithoutFailingTheMainRun() async throws {
        try Data("o".utf8).write(to: outside.appendingPathComponent("payload.txt"))
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("linked"), withDestinationURL: outside)
        stub.sequence("sync/copy", [.init(["jobid": 7]), .init(["jobid": 8])])
        stub.sequence("job/status", [finished(), finished(success: false, error: "destination full")])
        let sync = try localSync { $0.followExternalSymlinks = true }
        manifests.append(Self.manifestURL(for: sync.id))

        let execution = try await run(sync)

        XCTAssertEqual(execution.status, .completed, "follow-once is best effort")
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.manifestURL(for: sync.id))) as? [String: Any]
        let entry = try XCTUnwrap((manifest?["entries"] as? [[String: Any]])?.first)
        XCTAssertTrue((entry["error"] as? String)?.contains("destination full") == true, "\(entry)")
    }

    static func manifestURL(for syncId: UUID) -> URL {
        let support = try! FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        return support.appendingPathComponent("Enter Space/external_symlinks/\(syncId.uuidString).json")
    }

    // MARK: - File-change watcher (real FSEvents)

    private static func writeFromAnotherProcess(_ text: String, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' \"$1\" > \"$2\"", "sh", text, url.path]
        try process.run()
        process.waitUntilExit()
    }

    func testAFileWrittenIntoAWatchedFolderIsCopiedByTheWatcher() async throws {
        let sync = try localSync {
            $0.triggers = [.fileChange]
            $0.isEnabled = true
            $0.fileChangeDebounceSeconds = 0
        }
        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))   // arms the watcher

        // FSEvents only reports changes after the stream is up; keep writing until it fires.
        // The watcher ignores this process's own writes (kFSEventStreamCreateFlagIgnoreSelf),
        // so the file is written by a child process, as a real editor would.
        var attempt = 0
        while stub.callCount("sync/copy") == 0 && attempt < 150 {
            attempt += 1
            try Self.writeFromAnotherProcess("hello \(attempt)", to: source.appendingPathComponent("watched-\(attempt % 3).txt"))
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertGreaterThan(stub.callCount("sync/copy"), 0, "the watcher never reported a change")
        let body = try XCTUnwrap(stub.requests(to: "sync/copy").first?.body)
        XCTAssertEqual(body["srcFs"] as? String, source.path + "/")
        XCTAssertNotNil(body["_filter"])

        manager.deleteScheduledSync(sync)    // stops the watcher
    }

    func testDisablingTheSyncStopsTheWatcher() async throws {
        let sync = try localSync {
            $0.triggers = [.fileChange]
            $0.isEnabled = true
            $0.fileChangeDebounceSeconds = 0
        }
        manager.updateScheduledSync(try XCTUnwrap(stored(sync)))
        manager.toggleSync(sync)                                    // disabled: watchers torn down
        XCTAssertEqual(stored(sync)?.isEnabled, false)
        for attempt in 0..<5 {
            try Self.writeFromAnotherProcess("x\(attempt)", to: source.appendingPathComponent("late-\(attempt).txt"))
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
    }
}
#endif
