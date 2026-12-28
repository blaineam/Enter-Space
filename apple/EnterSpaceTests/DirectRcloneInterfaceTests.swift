//
//  DirectRcloneInterfaceTests.swift
//  EnterSpaceTests
//
//  The in-process Go bridge path (`DirectRcloneInterface`) driven for real —
//  list, mkdir, delete, move, copy, upload/download, file info, backup
//  listings, versions and restores — against the hermetic harness's temp
//  remotes. Each test builds its OWN instance whose config, secrets and
//  scrypt cache come from `Sources`, so the shared instance's working copy
//  (the user's `<group>/rclone.conf`) and the keychain are never touched.
//
//  Ground truth is read from the backing directories on disk, never through
//  the path under test.
//

import XCTest
@testable import EnterSpace

final class DirectRcloneInterfaceTests: XCTestCase {

    private var harness: HermeticRclone { HermeticRclone.shared }
    private var direct: DirectRcloneInterface!
    private var instanceDir: URL!
    /// What the instance's `Sources.config` serves; tests may swap it.
    private let served = LockedString()
    private var servedConfig: String {
        get { served.value }
        set { served.value = newValue }
    }
    private var folder = ""
    private var stores: TestSharedStores?

    override func setUpWithError() throws {
        try super.setUpWithError()
        try harness.requireRunning()
        servedConfig = harness.configText
        direct = makeInstance()
        folder = harness.uniqueFolder(name)
    }

    override func tearDownWithError() throws {
        stores?.uninstall()
        stores = nil
        direct = nil
        if let instanceDir { try? FileManager.default.removeItem(at: instanceDir) }
        // Leave the Go library on the harness config for whoever runs next.
        harness.reloadConfig()
        try super.tearDownWithError()
    }

    private func makeInstance() -> DirectRcloneInterface {
        instanceDir = harness.root.appendingPathComponent("direct-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let sources = DirectRcloneInterface.Sources(
            config: { [served] in served.value },
            scryptCacheDirectory: instanceDir.appendingPathComponent("scrypt").path)
        return DirectRcloneInterface(configPath: instanceDir.appendingPathComponent("rclone.conf"),
                                     tempDirectory: instanceDir.appendingPathComponent("temp"),
                                     sources: sources)
    }

    private func list(_ remote: String, _ path: String, concurrent: Bool = false) async throws -> [DirectRemoteFile] {
        try await withCheckedThrowingContinuation { cont in
            if concurrent {
                direct.listFilesConcurrent(remote: remote, path: path) { cont.resume(with: $0) }
            } else {
                direct.listFiles(remote: remote, path: path) { cont.resume(with: $0) }
            }
        }
    }

    // MARK: - Listing

    func testListFilesReportsNamesKindsSizesAndPaths() async throws {
        try harness.writeLocal("\(folder)/a.txt", "alpha")
        try harness.writeLocal("\(folder)/sub/b.txt", "bravo!")

        let files = try await list("qa_local", folder)
        XCTAssertEqual(files.map(\.name).sorted(), ["a.txt", "sub"])
        let a = try XCTUnwrap(files.first { $0.name == "a.txt" })
        XCTAssertFalse(a.isDirectory)
        XCTAssertEqual(a.size, 5)
        XCTAssertEqual(a.path, "\(folder)/a.txt")
        XCTAssertFalse(a.modTime.isEmpty)
        XCTAssertTrue(try XCTUnwrap(files.first { $0.name == "sub" }).isDirectory)
    }

    func testListFilesAcceptsATrailingColonOnTheRemoteName() async throws {
        try harness.writeLocal("\(folder)/x.txt", "x")
        let files = try await list("qa_local:", folder)
        XCTAssertEqual(files.map(\.name), ["x.txt"])
    }

    func testListFilesAtTheRootUsesBareNamesAsPaths() async throws {
        try harness.writeLocal("\(folder)/x.txt", "x")
        let files = try await list("qa_local", "")
        let entry = try XCTUnwrap(files.first { $0.name == folder })
        XCTAssertEqual(entry.path, folder, "a root listing must not prefix a slash")
    }

    func testListFilesConcurrentMatchesTheSerialLane() async throws {
        try harness.writeLocal("\(folder)/one.txt", "1")
        try harness.writeLocal("\(folder)/two.txt", "22")
        let serial = try await list("qa_local", folder).map(\.name).sorted()
        let concurrent = try await list("qa_local", folder, concurrent: true).map(\.name).sorted()
        XCTAssertEqual(serial, ["one.txt", "two.txt"])
        XCTAssertEqual(concurrent, serial)
    }

    func testOnStartFiresBeforeTheCompletion() async throws {
        try harness.writeLocal("\(folder)/a.txt", "a")
        let order = OrderRecorder()
        let done = expectation(description: "listed")
        direct.listFiles(remote: "qa_local", path: folder, onStart: { order.append("start") }) { _ in
            order.append("done")
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        XCTAssertEqual(order.values, ["start", "done"])
    }

    func testListingAnUnknownRemoteFails() async {
        do {
            _ = try await list("qa_nope", "")
            XCTFail("an unknown remote must not list as empty")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("qa_nope"), "\(error)")
        }
    }

    func testNoConfigurationIsAnErrorNotAnEmptyListing() async {
        servedConfig = ""
        do {
            _ = try await list("qa_local", "")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as NSError).code, -1)
            XCTAssertTrue(error.localizedDescription.contains("No rclone configuration"))
        }
    }

    func testEncryptedConfigWithoutItsPasswordSaysSo() async {
        servedConfig = "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nAAAA\n"
        do {
            _ = try await list("qa_local", "")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as NSError).code, -2)
            XCTAssertTrue(error.localizedDescription.contains("encrypted"), "\(error)")
        }
    }

    func testRealConfigChangeDropsTheLoadedConfigImmediately() async throws {
        try harness.writeLocal("\(folder)/a.txt", "a")
        _ = try await list("qa_local", folder)

        // Within the freshness window a changed source is NOT re-read…
        servedConfig = "[qa_elsewhere]\ntype = alias\nremote = \(harness.otherDir.path)\n"
        let stillCached = try await list("qa_local", folder)
        XCTAssertEqual(stillCached.map(\.name), ["a.txt"])

        // …until the sync layer announces a real change.
        NotificationCenter.default.post(name: Notification.Name("EnterSpaceRcloneConfigDidChange"), object: nil)
        do {
            _ = try await list("qa_local", folder)
            XCTFail("the reloaded config has no qa_local")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("qa_local"), "\(error)")
        }
    }

    func testFullLoadWritesTheWorkingCopyItServes() async throws {
        _ = try await list("qa_local", "")
        let onDisk = try String(contentsOf: instanceDir.appendingPathComponent("rclone.conf"), encoding: .utf8)
        XCTAssertEqual(onDisk, harness.configText)
        let perms = try FileManager.default.attributesOfItem(atPath: instanceDir.appendingPathComponent("rclone.conf").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(perms?.intValue, 0o600, "the plaintext working copy holds credentials")
    }

    // MARK: - Mutations

    func testCreateDirectoryStripsLeadingSlashes() async throws {
        let done = expectation(description: "mkdir")
        direct.createDirectory(remote: "qa_local", path: "//\(folder)/made") { result in
            if case .failure(let e) = result { XCTFail("\(e)") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.localDir.appendingPathComponent("\(folder)/made").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
    }

    func testCreateDirectoryConcurrent() async throws {
        let done = expectation(description: "mkdir")
        direct.createDirectoryConcurrent(remote: "qa_local", path: "/\(folder)/lane") { result in
            if case .failure(let e) = result { XCTFail("\(e)") }
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
        XCTAssertTrue(harness.localExists("\(folder)/lane"))
    }

    func testDeleteFileAndDirectory() async throws {
        try harness.writeLocal("\(folder)/gone.txt", "bye")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/emptydir"),
                                                withIntermediateDirectories: true)
        try await direct.delete(remote: "qa_local", path: "/\(folder)/gone.txt", isDirectory: false)
        try await direct.delete(remote: "qa_local", path: "\(folder)/emptydir", isDirectory: true)
        XCTAssertFalse(harness.localExists("\(folder)/gone.txt"))
        XCTAssertFalse(harness.localExists("\(folder)/emptydir"))
    }

    func testDeleteOfAMissingFileFails() async {
        do {
            try await direct.delete(remote: "qa_local", path: "\(folder)/never-was.txt", isDirectory: false)
            XCTFail("deleting nothing must not report success")
        } catch {}
    }

    func testDeleteConcurrent() async throws {
        try harness.writeLocal("\(folder)/c.txt", "c")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/d"),
                                                withIntermediateDirectories: true)
        try await direct.deleteConcurrent(remote: "qa_local", path: "\(folder)/c.txt", isDirectory: false)
        try await direct.deleteConcurrent(remote: "qa_local", path: "\(folder)/d", isDirectory: true)
        XCTAssertFalse(harness.localExists("\(folder)/c.txt"))
        XCTAssertFalse(harness.localExists("\(folder)/d"))
    }

    func testMoveServerSideBothLanes() async throws {
        try harness.writeLocal("\(folder)/a.txt", "a")
        try harness.writeLocal("\(folder)/b.txt", "b")
        try await direct.moveServerSide(remote: "qa_local", sourcePath: "/\(folder)/a.txt", targetPath: "\(folder)/moved/a.txt/")
        try await direct.moveServerSideConcurrent(remote: "qa_local", sourcePath: "\(folder)/b.txt", targetPath: "/\(folder)/moved/b.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/moved/a.txt"), "a")
        XCTAssertEqual(harness.readLocal("\(folder)/moved/b.txt"), "b")
        XCTAssertFalse(harness.localExists("\(folder)/a.txt"))
        XCTAssertFalse(harness.localExists("\(folder)/b.txt"))
    }

    func testMoveNormalizesDecomposedNamesForByteExactRemotes() async throws {
        try harness.requireRC()   // arranges and reads back through the RC
        // An object store matches names byte for byte; macOS hands out NFD.
        try await harness.put("qa_exact:", "\(folder)/Caf\u{E9}.txt", "nfc")
        try await direct.moveServerSide(remote: "qa_exact", sourcePath: "\(folder)/Cafe\u{301}.txt",
                                        targetPath: "\(folder)/out.txt")
        let names = try await harness.names("qa_exact:", folder)
        XCTAssertEqual(names, ["out.txt"])
    }

    func testMoveOfAMissingSourceFails() async {
        do {
            try await direct.moveServerSide(remote: "qa_local", sourcePath: "\(folder)/none", targetPath: "\(folder)/x")
            XCTFail("expected an error")
        } catch {}
        do {
            try await direct.moveServerSideConcurrent(remote: "qa_local", sourcePath: "\(folder)/none", targetPath: "\(folder)/x")
            XCTFail("expected an error")
        } catch {}
    }

    // MARK: - Copies

    func testUploadAndDownloadRoundTrip() async throws {
        let src = try harness.writeLocal("up-\(folder).txt", "payload", in: harness.scratchDir)
        try await direct.uploadFile(localPath: src.path, remote: "qa_local", remotePath: "\(folder)/up.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/up.txt"), "payload")

        let dest = harness.scratchDir.appendingPathComponent("\(folder)/nested/down.txt")
        try await direct.downloadFile(remote: "qa_local", remotePath: "\(folder)/up.txt", localPath: dest.path)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "payload",
                       "the parent directory is created for the download")
    }

    func testDownloadOfAMissingFileFails() async {
        do {
            try await direct.downloadFile(remote: "qa_local", remotePath: "\(folder)/missing.txt",
                                          localPath: harness.scratchDir.appendingPathComponent("\(folder)-m").path)
            XCTFail("expected an error")
        } catch {}
    }

    func testCopyBetweenRemotes() async throws {
        try harness.writeLocal("\(folder)/src.txt", "between")
        try await direct.copyBetweenRemotes(sourceRemote: "qa_local", sourcePath: "\(folder)/src.txt",
                                            destRemote: "qa_other", destPath: "\(folder)/dst.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/dst.txt", in: harness.otherDir), "between")
        XCTAssertEqual(harness.readLocal("\(folder)/src.txt"), "between", "a copy keeps the source")
    }

    func testCopyBetweenRemotesNormalizesDecomposedNames() async throws {
        try harness.requireRC()   // arranges the object through the RC
        // Restores pass paths built from local (NFD) names; the object the
        // remote holds is NFC. Every other remote:path in this type is NFC.
        try await harness.put("qa_exact:", "\(folder)/Re\u{301}sume\u{301}.txt".precomposedStringWithCanonicalMapping, "cv")
        try await direct.copyBetweenRemotes(sourceRemote: "qa_exact", sourcePath: "\(folder)/Re\u{301}sume\u{301}.txt",
                                            destRemote: "qa_local", destPath: "\(folder)/cv.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/cv.txt"), "cv")
    }

    func testCopyFileIgnoreChecksum() async throws {
        try harness.writeLocal("\(folder)/in.txt", "checksum-free")
        try await direct.copyFileIgnoreChecksum(srcFs: "qa_local:", srcRemote: "\(folder)/in.txt",
                                                dstFs: "qa_other:", dstRemote: "\(folder)/out.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/out.txt", in: harness.otherDir), "checksum-free")
    }

    func testCopyFileIgnoreChecksumReportsTheRPCError() async {
        do {
            try await direct.copyFileIgnoreChecksum(srcFs: "qa_local:", srcRemote: "\(folder)/absent.txt",
                                                    dstFs: "qa_other:", dstRemote: "\(folder)/out.txt")
            XCTFail("expected an error")
        } catch {
            XCTAssertNotEqual((error as NSError).code, 200)
            XCTAssertTrue(error.localizedDescription.contains("copyfile failed"), "\(error)")
        }
    }

    func testProgressVariantsOfUploadAndDownloadAreNotImplemented() async {
        let progress = Progress(totalUnitCount: 1)
        let down = expectation(description: "down")
        direct.downloadFile(remote: "qa_local", remotePath: "x", localPath: harness.scratchDir.appendingPathComponent("never"),
                            progress: progress) { result in
            if case .failure(let error) = result {
                XCTAssertTrue(error.localizedDescription.contains("not yet implemented"))
            } else { XCTFail("placeholder must not report success") }
            down.fulfill()
        }
        let up = expectation(description: "up")
        direct.uploadFile(remote: "qa_local", remotePath: "x", localFile: harness.scratchDir, progress: progress) { result in
            if case .success = result { XCTFail("placeholder must not report success") }
            up.fulfill()
        }
        await fulfillment(of: [down, up], timeout: 30)
    }

    // MARK: - File info

    func testGetFileInfoForPresentAndAbsentFiles() async throws {
        try harness.writeLocal("\(folder)/info.txt", "12345")
        let info = try await direct.getFileInfo(remote: "qa_local", path: "\(folder)/info.txt")
        XCTAssertEqual((info?["size"] as? NSNumber)?.int64Value, 5)
        let absent = try await direct.getFileInfo(remote: "qa_local", path: "\(folder)/nope.txt")
        XCTAssertNil(absent, "a missing file is nil, not an error")
    }

    func testGetFileInfoSyncReportsExistence() async throws {
        try harness.writeLocal("\(folder)/s.txt", "abc")
        _ = try await list("qa_local", "") // loads the config into the Go library
        let present = try direct.getFileInfoSync(remote: "qa_local", path: "/\(folder)/s.txt")
        XCTAssertEqual(present["exists"] as? Bool, true)
        let absent = try direct.getFileInfoSync(remote: "qa_local", path: "\(folder)/none.txt")
        XCTAssertEqual(absent["exists"] as? Bool, false)
    }

    // MARK: - Backup listings

    func testListBackupContentsWalksTheWholeTree() async throws {
        try harness.writeLocal("\(folder)/snap/a.txt", "a")
        try harness.writeLocal("\(folder)/snap/deep/b.txt", "bb")
        let items = try await direct.listBackupContents(remote: "qa_local", snapshotPath: "\(folder)/snap")
        let files = items.filter { !$0.isDir }.map(\.path).sorted()
        XCTAssertEqual(files, ["a.txt", "deep/b.txt"])
        XCTAssertEqual(items.first { $0.path == "deep/b.txt" }?.size, 2)
        XCTAssertEqual(items.first { $0.path == "deep/b.txt" }?.name, "b.txt")
    }

    func testListBackupContentsCheckedIsCompleteUnlessCapped() async throws {
        for i in 0..<4 { try harness.writeLocal("\(folder)/snap/f\(i).txt", "\(i)") }
        let full = try await direct.listBackupContentsChecked(remote: "qa_local", snapshotPath: "\(folder)/snap", maxEntries: 0)
        XCTAssertTrue(full.complete)
        XCTAssertEqual(full.items.filter { !$0.isDir }.count, 4)

        let capped = try await direct.listBackupContentsChecked(remote: "qa_local", snapshotPath: "\(folder)/snap", maxEntries: 2)
        XCTAssertFalse(capped.complete, "a capped walk must never claim to be the whole tree")
        XCTAssertLessThanOrEqual(capped.items.count, 2)
    }

    func testListBackupContentsCheckedFailsOnAnUnknownRemote() async {
        do {
            _ = try await direct.listBackupContentsChecked(remote: "qa_nope", snapshotPath: "x", maxEntries: 0)
            XCTFail("expected an error")
        } catch {}
    }

    func testGoQueueIsIdleBetweenOperations() async throws {
        try harness.writeLocal("\(folder)/snap/a.txt", "a")
        _ = try await direct.listBackupContents(remote: "qa_local", snapshotPath: "\(folder)/snap")
        XCTAssertNil(direct.goQueueOccupant, "the occupant is cleared when the walk ends")
        let occupant = DirectRcloneInterface.GoQueueOccupant(label: "r:p", startedAt: Date(timeIntervalSinceNow: -5))
        XCTAssertGreaterThanOrEqual(occupant.elapsed, 5)
    }

    // MARK: - Snapshots, versions, restore

    func testListBackupSnapshotsParsesTimestampedDirectoriesOnly() async throws {
        let base = "\(folder)/.docs-versioning"
        for dir in ["2026-05-20_14-08-00", "20260519T020000", "2026-05-17", "not-a-snapshot"] {
            try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(base)/\(dir)"),
                                                    withIntermediateDirectories: true)
        }
        try harness.writeLocal("\(base)/2026-01-01_00-00-00.txt", "a FILE named like a snapshot is not one")

        let snaps = try await direct.listBackupSnapshots(remote: "qa_local", backupBasePath: base,
                                                         dateFormat: "yyyy-MM-dd_HH-mm-ss")
        XCTAssertEqual(snaps.map { ($0.path as NSString).lastPathComponent }.sorted(),
                       ["2026-05-17", "2026-05-20_14-08-00", "20260519T020000"])
        let utc = TimeZone(identifier: "UTC")!
        var cal = Calendar(identifier: .gregorian); cal.timeZone = utc
        let first = try XCTUnwrap(snaps.first { $0.path.hasSuffix("2026-05-20_14-08-00") })
        XCTAssertEqual(cal.dateComponents([.year, .month, .day, .hour, .minute], from: first.timestamp),
                       DateComponents(year: 2026, month: 5, day: 20, hour: 14, minute: 8))
        XCTAssertEqual(first.source, .remoteVersioning(remoteName: "qa_local"))
    }

    func testListBackupSnapshotsOfAMissingDirectoryIsEmpty() async throws {
        let snaps = try await direct.listBackupSnapshots(remote: "qa_local", backupBasePath: "\(folder)/none",
                                                         dateFormat: "")
        XCTAssertEqual(snaps.count, 0)
    }

    func testCopyWithBackupKeepsThePreviousVersion() async throws {
        try harness.writeLocal("\(folder)/new.txt", "v2")
        try harness.writeLocal("\(folder)/live.txt", "v1")
        try await direct.copyWithBackup(remote: "qa_local", sourcePath: "\(folder)/new.txt",
                                        destinationPath: "\(folder)/live.txt", backupDir: "\(folder)/bk")
        XCTAssertEqual(harness.readLocal("\(folder)/live.txt"), "v2")
        let backedUp = try FileManager.default.subpathsOfDirectory(atPath: harness.localDir.appendingPathComponent("\(folder)/bk").path)
        XCTAssertTrue(backedUp.contains { $0.hasSuffix("live.txt") }, "\(backedUp)")
    }

    func testRestoreVersionPutsTheBackupBackAndSavesTheCurrentFile() async throws {
        try harness.writeLocal("\(folder)/.v/2026-01-01_00-00-00/doc.txt", "old")
        try harness.writeLocal("\(folder)/doc.txt", "current")
        try await direct.restoreVersion(remote: "qa_local", backupPath: "\(folder)/.v/2026-01-01_00-00-00/doc.txt",
                                        originalPath: "\(folder)/doc.txt", safetyBackupDir: "\(folder)/.safety")
        XCTAssertEqual(harness.readLocal("\(folder)/doc.txt"), "old")
        let safety = try FileManager.default.subpathsOfDirectory(atPath: harness.localDir.appendingPathComponent("\(folder)/.safety").path)
        XCTAssertTrue(safety.contains { $0.hasSuffix("doc.txt") }, "the overwritten file is kept: \(safety)")
    }

    func testRestoreVersionSyncUsesATimestampedSafetyDirectoryBesideTheFile() async throws {
        try harness.writeLocal("\(folder)/bk/doc.txt", "older")
        try harness.writeLocal("\(folder)/doc.txt", "newer")
        try direct.restoreVersionSync(remote: "qa_local", backupPath: "\(folder)/bk/doc.txt", originalPath: "\(folder)/doc.txt")
        XCTAssertEqual(harness.readLocal("\(folder)/doc.txt"), "older")
        XCTAssertTrue(harness.localExists("\(folder)/.restore-safety"))
    }

    func testDiscoverFileVersionsFindsEverySnapshotHoldingTheFileNewestFirst() async throws {
        stores = TestSharedStores()
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        let top = folder
        try harness.writeLocal("\(top)/.\(top)-versioning/2026-05-01_10-00-00/report.txt", "v1")
        try harness.writeLocal("\(top)/.\(top)-versioning/2026-05-02_10-00-00/report.txt", "v22")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(top)/.\(top)-versioning/2026-05-03_10-00-00"),
                                                withIntermediateDirectories: true)

        let versions = try direct.discoverFileVersionsSync(remote: "qa_local", filePath: "\(top)/report.txt")
        XCTAssertEqual(versions.map(\.size), [3, 2], "newest first; the snapshot without the file is skipped")
        XCTAssertEqual(versions.first?.backupPath, "\(top)/.\(top)-versioning/2026-05-02_10-00-00/report.txt")
        XCTAssertEqual(versions.first?.originalPath, "\(top)/report.txt")
    }

    func testDiscoverFileVersionsNeedsVersioningAndANestedPath() async throws {
        stores = TestSharedStores()
        XCTAssertEqual(try direct.discoverFileVersionsSync(remote: "qa_local", filePath: "\(folder)/a.txt").count, 0,
                       "versioning disabled → no versions")
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        XCTAssertEqual(try direct.discoverFileVersionsSync(remote: "qa_local", filePath: "rootfile.txt").count, 0,
                       "a root-level file cannot be versioned")
    }

    func testBackupBeforeModifyCopiesTheExistingFileIntoATimestampedSnapshot() async throws {
        stores = TestSharedStores()
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/notes/todo.txt", "before edit")

        let backedUp = try await direct.backupBeforeModify(remote: "qa_local", path: "\(folder)/notes/todo.txt")
        XCTAssertTrue(backedUp)
        let versionRoot = harness.localDir.appendingPathComponent("\(folder)/.\(folder)-versioning")
        let found = try FileManager.default.subpathsOfDirectory(atPath: versionRoot.path).filter { $0.hasSuffix("notes/todo.txt") }
        XCTAssertEqual(found.count, 1, "the file lands at <snapshot>/notes/todo.txt")
        XCTAssertEqual(try String(contentsOf: versionRoot.appendingPathComponent(found[0]), encoding: .utf8), "before edit")
    }

    func testBackupBeforeModifySkipsWhenThereIsNothingToKeep() async throws {
        stores = TestSharedStores()
        let off = try await direct.backupBeforeModify(remote: "qa_local", path: "\(folder)/a/b.txt")
        XCTAssertFalse(off, "versioning disabled")
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        let root = try await direct.backupBeforeModify(remote: "qa_local", path: "top.txt")
        XCTAssertFalse(root, "root-level files are not versioned")
        let missing = try await direct.backupBeforeModify(remote: "qa_local", path: "\(folder)/a/new.txt")
        XCTAssertFalse(missing, "a file that does not exist yet has no previous version")
    }

    // MARK: - Public links

    func testPublicLinkOnABackendWithoutLinkSharingFails() async {
        do {
            _ = try await direct.createPublicLink(remote: "qa_local", path: "/\(folder)/x.txt")
            XCTFail("a local folder cannot mint a public link")
        } catch {}
    }

    func testCheckSupportsPublicLinkFollowsTheRemoteType() {
        servedConfig = "[b]\ntype = b2\n\n[d]\ntype = Dropbox\n\n[l]\ntype = alias\nremote = /tmp\n\n[notype]\nfoo = bar\n"
        XCTAssertTrue(direct.checkSupportsPublicLink(remote: "b"))
        XCTAssertTrue(direct.checkSupportsPublicLink(remote: "d"), "type comparison is case-insensitive")
        XCTAssertFalse(direct.checkSupportsPublicLink(remote: "l"))
        XCTAssertFalse(direct.checkSupportsPublicLink(remote: "notype"))
        XCTAssertFalse(direct.checkSupportsPublicLink(remote: "absent"))
        servedConfig = ""
        XCTAssertFalse(direct.checkSupportsPublicLink(remote: "b"))
    }

    // MARK: - File Provider eligibility

    private let fpeConfig = """
    [plain]
    type = s3
    provider = AWS

    [filen]
    type = filen

    [proton]
    type = protondrive

    [crypt_over_proton]
    type = crypt
    remote = proton:vault

    [crypt_over_plain]
    type = crypt
    remote = plain:bucket/x

    [folder]
    type = alias
    remote = \"\"\"/Users/someone/Docs\"\"\"

    [alias_to_folder]
    type = alias
    remote = folder:sub

    [unioned]
    type = union
    upstreams = plain:a filen:b

    [combined]
    type = combine
    upstreams = docs=plain:docs pics=proton:pics

    [loop_a]
    type = alias
    remote = loop_b:x

    [loop_b]
    type = alias
    remote = loop_a:y
    """

    func testUnsupportedFPEReasonClassifiesTheWholeWrapChain() {
        servedConfig = fpeConfig
        XCTAssertNil(direct.unsupportedFPEReason("plain"))
        XCTAssertNil(direct.unsupportedFPEReason("filen"), "the extensions serve Filen")
        XCTAssertEqual(direct.unsupportedFPEReason("proton"), .providerType)
        XCTAssertEqual(direct.unsupportedFPEReason("crypt_over_proton"), .providerType)
        XCTAssertNil(direct.unsupportedFPEReason("crypt_over_plain"))
        // iOS serves folders on the device itself in Files; elsewhere they are refused.
        let folderReason: DirectRcloneInterface.UnsupportedFPEReason? = SharedData.fileProviderServesLocalFolders ? nil : .localPath
        XCTAssertEqual(direct.unsupportedFPEReason("folder"), folderReason)
        XCTAssertEqual(direct.unsupportedFPEReason("alias_to_folder"), folderReason)
        XCTAssertEqual(direct.unsupportedFPEReason("combined"), .providerType, "combine's dir=remote: form is followed")
        XCTAssertNil(direct.unsupportedFPEReason("loop_a"), "a cycle terminates")
        XCTAssertNil(direct.unsupportedFPEReason("absent"))
        XCTAssertNil(direct.unsupportedFPEReason("unioned"))
        XCTAssertTrue(direct.isFilenOrWrapsFilenRemote("crypt_over_proton"))
        XCTAssertTrue(direct.isUnsupportedFPERemote("proton"))
        XCTAssertFalse(direct.isUnsupportedFPERemote("plain"))
    }

    func testUnsupportedFPEReasonPassesEverythingWhenTheConfigIsEmpty() {
        servedConfig = ""
        XCTAssertNil(direct.unsupportedFPEReason("filen"))
    }

    func testLocalPathForAliasRemote() {
        servedConfig = """
        [quoted]
        type = alias
        remote = \"\"\"/Users/me/My \"Q\" Folder\"\"\"

        [home]
        type = alias
        remote = ~/Projects

        [remote_target]
        type = alias
        remote = other:path

        [not_alias]
        type = local

        [empty]
        type = alias
        remote =
        """
        XCTAssertEqual(direct.localPathForAliasRemote("quoted"), "/Users/me/My \"Q\" Folder",
                       "every layer of the triple quoting is stripped")
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #else
        let home = NSHomeDirectory()
        #endif
        XCTAssertEqual(direct.localPathForAliasRemote("home"), home + "/Projects")
        XCTAssertNil(direct.localPathForAliasRemote("remote_target"))
        XCTAssertNil(direct.localPathForAliasRemote("not_alias"))
        XCTAssertNil(direct.localPathForAliasRemote("empty"))
        XCTAssertNil(direct.localPathForAliasRemote("absent"))
    }

    // MARK: - The instance's own working copy

    func testAddRemoveAndListRemotesInTheWorkingCopy() async throws {
        try direct.saveConfig("[first]\ntype = local\n")
        XCTAssertEqual(try direct.getRemotes(), ["first"])

        let added = expectation(description: "add")
        direct.addRemote(name: "second", type: "alias", config: ["remote": "/tmp"]) { result in
            if case .failure(let e) = result { XCTFail("\(e)") }
            added.fulfill()
        }
        await fulfillment(of: [added], timeout: 30)
        XCTAssertEqual(try direct.getRemotes(), ["first", "second"])
        XCTAssertTrue(try direct.loadConfig().contains("remote = /tmp"))

        let removed = expectation(description: "remove")
        direct.removeRemote(name: "first") { result in
            if case .failure(let e) = result { XCTFail("\(e)") }
            removed.fulfill()
        }
        await fulfillment(of: [removed], timeout: 30)
        XCTAssertEqual(try direct.getRemotes(), ["second"])
        XCTAssertFalse(try direct.loadConfig().contains("type = local"), "the whole section goes, body included")
    }

    func testInitializeCreatesAnEmptyPrivateWorkingCopy() throws {
        let conf = instanceDir.appendingPathComponent("rclone.conf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: conf.path))
        XCTAssertEqual(try direct.loadConfig(), "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: conf.path))
        XCTAssertEqual(try direct.getRemotes(), [])
    }

    // MARK: - RemoteFile bridge

    func testLoadCompatibleConvertsToRemoteFiles() async throws {
        try harness.writeLocal("\(folder)/k.txt", "kk")
        let done = expectation(description: "load")
        direct.loadCompatible(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) { error, files in
            XCTAssertNil(error)
            XCTAssertEqual(files.map(\.name), ["k.txt"])
            XCTAssertEqual(files.first?.size, 2)
            XCTAssertEqual(files.first?.isDir, false)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
    }

    func testLoadCompatibleReportsFailures() async {
        let done = expectation(description: "load")
        direct.loadCompatible(remote: "qa_nope", path: nil) { error, files in
            XCTAssertNotNil(error)
            XCTAssertTrue(files.isEmpty)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 30)
    }

    func testConvertToRemoteFileMapsEveryField() {
        let file = direct.convertToRemoteFile(DirectRemoteFile(path: "a/b.mp4", name: "b.mp4", size: 9,
                                                               modTime: "2026-01-01T00:00:00Z", isDirectory: false,
                                                               mimeType: "video/mp4"))
        XCTAssertEqual(file.path, "a/b.mp4")
        XCTAssertEqual(file.mimeType, "video/mp4")
        XCTAssertEqual(file.modTime, "2026-01-01T00:00:00Z")
        let noMime = direct.convertToRemoteFile(DirectRemoteFile(path: "d", name: "d", size: 0, modTime: "",
                                                                 isDirectory: true, mimeType: nil))
        XCTAssertEqual(noMime.mimeType, "")
        XCTAssertTrue(noMime.isDir)
    }

    func testBackupContentItemDefaultsHashToNil() {
        let item = BackupContentItem(path: "p", name: "n", isDir: false, size: 1, modTime: "")
        XCTAssertNil(item.hash)
        XCTAssertNil(item.hashKind)
    }
}

/// A string the Go queue can read while the test thread rewrites it.
final class LockedString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var value: String {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

/// Thread-safe ordered log for callback-order assertions.
final class OrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    func append(_ s: String) { lock.lock(); log.append(s); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return log }
}

/// Where saved Filen sessions live, and that removing them takes only them.
final class SavedFilenSessionsTests: XCTestCase {
    func testTheyAreKeptBesideTheCryptKeys() {
        XCTAssertEqual(SavedFilenSessions.directory.lastPathComponent, "filen_sessions")
        XCTAssertEqual(SavedFilenSessions.directory.deletingLastPathComponent().standardizedFileURL.path,
                       URL(fileURLWithPath: scryptCacheDirectoryPath).standardizedFileURL.path)
    }

    func testRemovingThemLeavesTheirNeighbours() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("filen-\(UUID().uuidString)")
        let sessions = base.appendingPathComponent("filen_sessions")
        let crypt = base.appendingPathComponent("scrypt_cache")
        for folder in [sessions, crypt] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        SavedFilenSessions.removeAll(at: sessions)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: crypt.path))
    }
}
