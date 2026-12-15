//
//  RestoreConfirmationTests.swift
//  EnterSpaceTests
//
//  The restore confirmation sheets. The decisions (which service call each
//  mode and destination makes, the folder-restore plan from three listings,
//  the order a folder restore runs in and how it stops on a failure) are
//  checked against in-memory fakes; the two sheets are then hosted in every
//  state with fake data. No rclone, no remote, no backup is touched, and no
//  button is pressed.
//

import XCTest
import SwiftUI
@testable import EnterSpace

// MARK: - Fakes

private final class RecordingRestorer: FileRestoring {
    enum Call: Equatable {
        case inPlace(remote: String)
        case newLocation(remote: String, path: String, destRemote: String?)
        case local(remote: String, path: String)
    }
    var calls: [Call] = []
    var failure: Error?

    private func op(_ version: FileVersion, _ mode: RestoreOperation.RestoreMode) -> RestoreOperation {
        RestoreOperation(version: version, restoreMode: mode, status: .completed)
    }
    func restoreInPlace(version: FileVersion, remote: String) async throws -> RestoreOperation {
        calls.append(.inPlace(remote: remote))
        if let failure { throw failure }
        return op(version, .inPlace)
    }
    func restoreToNewLocation(version: FileVersion, remote: String, destinationPath: String,
                              destinationRemote: String?) async throws -> RestoreOperation {
        calls.append(.newLocation(remote: remote, path: destinationPath, destRemote: destinationRemote))
        if let failure { throw failure }
        return op(version, .toNewLocation)
    }
    func restoreToLocalPath(version: FileVersion, sourceRemote: String, localPath: String) async throws -> RestoreOperation {
        calls.append(.local(remote: sourceRemote, path: localPath))
        if let failure { throw failure }
        return op(version, .toNewLocation)
    }
}

private final class FakeFolderSource: FolderRestoreSource {
    /// versioning folder listing by path
    var versioning: [String: [(name: String, isDirectory: Bool)]] = [:]
    /// backup contents by snapshot path
    var contents: [String: [BackupContentItem]] = [:]
    /// live tree listing by directory path
    var live: [String: [BackupContentItem]] = [:]
    var contentsFailure: Error?
    var restoreFailureAt: Int?
    var deleteFailure: Error?
    private(set) var restored: [FileVersion] = []
    private(set) var deleted: [String] = []
    private(set) var listedCurrent: [String] = []

    func listVersioningFolder(remote: String, path: String) async -> [(name: String, isDirectory: Bool)] {
        versioning[path] ?? []
    }
    func listBackupContents(remote: String, snapshotPath: String) async throws -> [BackupContentItem] {
        if let contentsFailure { throw contentsFailure }
        return contents[snapshotPath] ?? []
    }
    func listCurrent(remote: String, path: String) async -> [BackupContentItem] {
        listedCurrent.append(path)
        return live[path] ?? []
    }
    func restore(version: FileVersion, remote: String) async throws {
        if restoreFailureAt == restored.count {
            throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "restore refused"])
        }
        restored.append(version)
    }
    func delete(remote: String, path: String) async throws {
        if let deleteFailure { throw deleteFailure }
        deleted.append(path)
    }
}

private func file(_ path: String, size: Int64 = 10, mod: String = "2026-01-01T00:00:00Z") -> BackupContentItem {
    BackupContentItem(path: path, name: (path as NSString).lastPathComponent, isDir: false, size: size, modTime: mod)
}
private func dir(_ path: String) -> BackupContentItem {
    BackupContentItem(path: path, name: (path as NSString).lastPathComponent, isDir: true, size: 0, modTime: "")
}

@MainActor
final class RestoreConfirmationTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    private func version(_ path: String = "Documents/report.pdf", backup: String = ".backups/2026/Documents/report.pdf",
                         source: BackupSource = .remoteVersioning(remoteName: "B2")) -> FileVersion {
        FileVersion(originalPath: path, backupPath: backup, timestamp: t0, size: 524_288, source: source)
    }

    // MARK: Routing

    func testInPlaceCallsRestoreInPlace() async throws {
        let r = RecordingRestorer()
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .inPlace,
                                                    destinationType: .local, customDestination: "x", using: r)
        XCTAssertEqual(r.calls, [.inPlace(remote: "B2")])
    }

    func testNewLocationRoutesByDestinationType() async throws {
        let r = RecordingRestorer()
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .toNewLocation,
                                                    destinationType: .local, customDestination: "/tmp/out.pdf", using: r)
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .toNewLocation,
                                                    destinationType: .externalVolume(path: "/Volumes/Ark"),
                                                    customDestination: "out.pdf", using: r)
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .toNewLocation,
                                                    destinationType: .externalVolume(path: "/Volumes/Ark/"),
                                                    customDestination: "out.pdf", using: r)
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .toNewLocation,
                                                    destinationType: .remote(name: "pcloud"),
                                                    customDestination: "Docs/out.pdf", using: r)
        XCTAssertEqual(r.calls, [
            .local(remote: "B2", path: "/tmp/out.pdf"),
            .local(remote: "B2", path: "/Volumes/Ark/out.pdf"),
            .local(remote: "B2", path: "/Volumes/Ark/out.pdf"),
            .newLocation(remote: "B2", path: "Docs/out.pdf", destRemote: "pcloud"),
        ])
    }

    func testEntireFolderModeDoesNothingForASingleFile() async throws {
        let r = RecordingRestorer()
        try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .entireFolder,
                                                    destinationType: .local, customDestination: "", using: r)
        XCTAssertTrue(r.calls.isEmpty)
    }

    func testAServiceFailurePropagatesWithItsMessage() async {
        let r = RecordingRestorer()
        r.failure = NSError(domain: "t", code: 2, userInfo: [NSLocalizedDescriptionKey: "remote is read-only"])
        do {
            try await RestoreConfirmationAction.perform(version: version(), remoteName: "B2", mode: .inPlace,
                                                        destinationType: .local, customDestination: "", using: r)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "remote is read-only")
        }
    }

    func testDefaultCopyNameKeepsTheExtensionAndFolder() {
        XCTAssertEqual(RestoreConfirmationAction.defaultCopyName(fileName: "report.pdf", parentPath: "Documents"),
                       "Documents/report_restored.pdf")
        XCTAssertEqual(RestoreConfirmationAction.defaultCopyName(fileName: "report.pdf", parentPath: ""), "report_restored.pdf")
        XCTAssertEqual(RestoreConfirmationAction.defaultCopyName(fileName: "Makefile", parentPath: "src"), "src/Makefile_restored")
        XCTAssertEqual(RestoreConfirmationAction.defaultCopyName(fileName: "archive.tar.gz", parentPath: ""), "archive.tar_restored.gz")
        XCTAssertEqual(RestoreConfirmationAction.externalVolumePath(volume: "/Volumes/A", relative: "x"), "/Volumes/A/x")
    }

    // MARK: Folder plan (pure)

    func testVersioningBaseFindsTheVersioningFolder() {
        let a = FolderRestorePlanner.versioningBase(forSnapshotPath: "lestone/.lestone-versioning/2026-01-18_21-07-57")
        XCTAssertEqual(a.topLevelFolder, "lestone")
        XCTAssertEqual(a.versioningBasePath, "lestone/.lestone-versioning")
        let b = FolderRestorePlanner.versioningBase(forSnapshotPath: ".docs-versioning/2026-01-18_21-07-57")
        XCTAssertEqual(b.topLevelFolder, ".docs-versioning")
        XCTAssertEqual(b.versioningBasePath, ".docs-versioning/.docs-versioning")
        let c = FolderRestorePlanner.versioningBase(forSnapshotPath: "plain/folder")
        XCTAssertEqual(c.versioningBasePath, "plain/", "no versioning component found")
        let d = FolderRestorePlanner.versioningBase(forSnapshotPath: "")
        XCTAssertEqual(d.topLevelFolder, "")
        XCTAssertEqual(d.versioningBasePath, "")
        XCTAssertTrue(FolderRestorePlanner.isVersioningFolderName(".x-versioning"))
        XCTAssertFalse(FolderRestorePlanner.isVersioningFolderName("x-versioning"))
        XCTAssertFalse(FolderRestorePlanner.isVersioningFolderName(".hidden"))
    }

    func testSnapshotsAreRecognizedByTheirDateNameNotByDirectoryFlag() {
        let listing: [(name: String, isDirectory: Bool)] = [
            ("2026-01-18_21-07-57", true), ("2026-02-01_00-00-00", false), ("notes.txt", false), ("latest", true)]
        let snaps = FolderRestorePlanner.snapshots(inListing: listing, versioningPath: "top/.top-versioning", remote: "B2")
        XCTAssertEqual(snaps.map(\.path), ["top/.top-versioning/2026-01-18_21-07-57", "top/.top-versioning/2026-02-01_00-00-00"])
        XCTAssertEqual(snaps.first?.source, .remoteVersioning(remoteName: "B2"))
    }

    private func snapshot(_ path: String = "top/.top-versioning/2026-03-01_10-00-00",
                          at date: Date? = nil) -> BackupSnapshot {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let d = date ?? f.date(from: (path as NSString).lastPathComponent) ?? t0
        return BackupSnapshot(path: path, timestamp: d, source: .remoteVersioning(remoteName: "B2"))
    }

    func testPlanRestoresModifiedAndDeletedAndDeletesNewerFiles() {
        let snap = snapshot(at: Date(timeIntervalSince1970: 1_000))
        let selected = ["same.txt": file("same.txt", size: 5), "edited.txt": file("edited.txt", size: 7),
                        "gone.txt": file("gone.txt", size: 9), "sub/deep.txt": file("sub/deep.txt", size: 3)]
        let later = ["edited-later.txt": (snapshotPath: "top/.top-versioning/2026-04-01_00-00-00", fileInfo: file("edited-later.txt", size: 11)),
                     "same.txt": (snapshotPath: "top/.top-versioning/2026-04-01_00-00-00", fileInfo: file("same.txt", size: 99)),
                     "later-gone.txt": (snapshotPath: "top/.top-versioning/2026-04-01_00-00-00", fileInfo: file("later-gone.txt", size: 2))]
        let current = ["same.txt": file("same.txt", size: 5),
                       "edited.txt": file("edited.txt", size: 8),
                       "sub/deep.txt": file("sub/deep.txt", size: 3),
                       "edited-later.txt": file("edited-later.txt", size: 12),
                       "new-after.txt": file("new-after.txt", mod: "2026-06-01T00:00:00Z"),
                       "old-untracked.txt": file("old-untracked.txt", mod: "1970-01-01T00:00:10Z"),
                       "badtime.txt": file("badtime.txt", mod: "yesterday")]
        let plan = FolderRestorePlanner.plan(snapshot: snap, topLevelFolder: "top", selected: selected, later: later, current: current)

        XCTAssertEqual(plan.restore.map(\.originalPath),
                       ["top/edited-later.txt", "top/edited.txt", "top/gone.txt", "top/later-gone.txt"], "sorted")
        let byName = Dictionary(uniqueKeysWithValues: plan.restore.map { ($0.name, $0) })
        XCTAssertEqual(byName["edited.txt"]?.isDeleted, false)
        XCTAssertEqual(byName["edited.txt"]?.backupPath, "top/.top-versioning/2026-03-01_10-00-00/edited.txt")
        XCTAssertEqual(byName["edited.txt"]?.size, 7)
        XCTAssertEqual(byName["gone.txt"]?.isDeleted, true)
        XCTAssertEqual(byName["edited-later.txt"]?.backupPath, "top/.top-versioning/2026-04-01_00-00-00/edited-later.txt",
                       "restored from the earliest later snapshot that has it")
        XCTAssertEqual(byName["later-gone.txt"]?.isDeleted, true)
        XCTAssertNil(byName["same.txt"], "unchanged, and the later copy is ignored when the selected one exists")
        XCTAssertEqual(plan.delete, ["top/new-after.txt"], "only files modified after the snapshot are deleted")
    }

    func testPlanWithoutATopLevelFolderUsesBarePaths() {
        let snap = snapshot("v/2026-03-01_10-00-00", at: Date(timeIntervalSince1970: 0))
        let plan = FolderRestorePlanner.plan(snapshot: snap, topLevelFolder: "",
                                             selected: ["a.txt": file("a.txt")], later: [:],
                                             current: ["b.txt": file("b.txt", mod: "2030-01-01T00:00:00Z")])
        XCTAssertEqual(plan.restore.map(\.originalPath), ["a.txt"])
        XCTAssertEqual(plan.delete, ["b.txt"])
    }

    func testAnEmptyPlanMeansTheFolderIsAlreadyThere() {
        let snap = snapshot()
        let same = ["a.txt": file("a.txt", size: 4)]
        let plan = FolderRestorePlanner.plan(snapshot: snap, topLevelFolder: "top", selected: same, later: [:], current: same)
        XCTAssertTrue(plan.restore.isEmpty)
        XCTAssertTrue(plan.delete.isEmpty)
    }

    // MARK: Folder model

    private let snapPath = "top/.top-versioning/2026-03-01_10-00-00"
    private let laterPath = "top/.top-versioning/2026-04-01_00-00-00"

    private func source() -> FakeFolderSource {
        let s = FakeFolderSource()
        s.versioning["top/.top-versioning"] = [("2026-03-01_10-00-00", true), ("2026-04-01_00-00-00", true),
                                               ("2026-01-01_00-00-00", true), ("README", false)]
        s.contents[snapPath] = [file("a.txt", size: 5), file("b.txt", size: 6), dir("sub")]
        s.contents[laterPath] = [file("c.txt", size: 7), file("a.txt", size: 50)]
        s.live["top"] = [file("a.txt", size: 5), dir("sub"), dir(".top-versioning"),
                         BackupContentItem(path: "new.txt", name: "new.txt", isDir: false, size: 1, modTime: "2099-01-01T00:00:00Z")]
        s.live["top/sub"] = [file("x.txt", size: 2, mod: "2000-01-01T00:00:00Z")]
        return s
    }

    private func model(_ source: FakeFolderSource, snapshotPath: String? = nil) -> FolderRestoreModel {
        FolderRestoreModel(snapshot: snapshot(snapshotPath ?? snapPath), remoteName: "B2", source: source)
    }

    func testLoadBuildsThePlanFromAllThreeListings() async {
        let src = source()
        let m = model(src)
        XCTAssertTrue(m.isLoading)
        await m.loadRestorePlan()
        XCTAssertFalse(m.isLoading)
        XCTAssertNil(m.loadError)
        XCTAssertEqual(m.filesToRestore.map(\.originalPath), ["top/b.txt", "top/c.txt"])
        XCTAssertEqual(m.filesToRestore.map(\.isDeleted), [true, true])
        XCTAssertEqual(m.filesToDelete, ["top/new.txt"])
        XCTAssertEqual(m.totalCount, 3)
        XCTAssertEqual(src.listedCurrent.sorted(), ["top", "top/sub"], "the versioning folder is never walked")
    }

    func testLoadFailsWhenTheSnapshotIsNotInTheVersioningFolder() async {
        let src = source()
        let m = model(src, snapshotPath: "top/.top-versioning/2025-12-31_00-00-00")
        await m.loadRestorePlan()
        XCTAssertEqual(m.loadError, "Selected snapshot not found")
        XCTAssertFalse(m.isLoading)
        XCTAssertTrue(m.filesToRestore.isEmpty)
    }

    func testLoadSurfacesAListingFailure() async {
        let src = source()
        src.contentsFailure = NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "listing denied"])
        let m = model(src)
        await m.loadRestorePlan()
        XCTAssertEqual(m.loadError, "listing denied")
        XCTAssertFalse(m.isLoading)
    }

    func testLatestSnapshotNeedsNoLaterListings() async {
        let src = source()
        let m = model(src, snapshotPath: laterPath)
        await m.loadRestorePlan()
        XCTAssertNil(m.loadError)
        XCTAssertEqual(m.filesToRestore.map(\.originalPath), ["top/a.txt", "top/c.txt"], "a.txt differs in size, c.txt is gone")
    }

    func testADirectoryListedTwiceIsWalkedOnce() async {
        let src = source()
        src.live["top"] = (src.live["top"] ?? []) + [dir("sub")]
        let m = model(src)
        await m.loadRestorePlan()
        XCTAssertEqual(src.listedCurrent.filter { $0 == "top/sub" }.count, 1)
    }

    func testRunRestoresInOrderThenDeletes() async {
        let src = source()
        let m = model(src)
        await m.loadRestorePlan()
        await m.performFolderRestore()
        XCTAssertTrue(m.restoreComplete)
        XCTAssertNil(m.restoreError)
        XCTAssertFalse(m.isRestoring)
        XCTAssertEqual(m.restoredCount, 2)
        XCTAssertEqual(m.deletedCount, 1)
        XCTAssertEqual(src.restored.map(\.originalPath), ["top/b.txt", "top/c.txt"])
        XCTAssertEqual(src.restored.first?.backupPath, "\(snapPath)/b.txt")
        XCTAssertEqual(src.deleted, ["top/new.txt"])
        XCTAssertEqual(m.currentOperation, "Deleting new.txt...")
    }

    func testARestoreFailureStopsBeforeAnyDeletion() async {
        let src = source()
        src.restoreFailureAt = 1
        let m = model(src)
        await m.loadRestorePlan()
        await m.performFolderRestore()
        XCTAssertFalse(m.restoreComplete)
        XCTAssertEqual(m.restoreError, "restore refused")
        XCTAssertEqual(m.restoredCount, 1)
        XCTAssertTrue(src.deleted.isEmpty, "nothing is deleted after a failed restore")
        XCTAssertFalse(m.isRestoring)
    }

    func testADeleteFailureIsReported() async {
        let src = source()
        src.deleteFailure = NSError(domain: "t", code: 3, userInfo: [NSLocalizedDescriptionKey: "cannot delete"])
        let m = model(src)
        await m.loadRestorePlan()
        await m.performFolderRestore()
        XCTAssertEqual(m.restoreError, "cannot delete")
        XCTAssertFalse(m.restoreComplete)
        XCTAssertEqual(m.restoredCount, 2)
        XCTAssertEqual(m.deletedCount, 0)
    }

    // MARK: Hosted sheets

    private func render<V: View>(_ view: V, file: StaticString = #filePath, line: UInt = #line) {
        let h = hosted(view, size: CGSize(width: 520, height: 720))
        XCTAssertTrue(h.didRender, file: file, line: line)
        h.tearDown()
    }

    private func scheduledVersion() -> FileVersion {
        version(backup: ".backups/2026-03-01_10-00-00/Documents/report.pdf",
                source: .scheduledSync(syncId: UUID(), syncName: "Docs", restoreBasePath: "/Users/qa/Documents",
                                       restoreRemote: nil, backupRelativeToDestination: ".backups"))
    }

    func testSingleFileSheetRendersEveryModeAndState() {
        let remotes = [Remote(name: "B2", type: "b2", underlyingTarget: nil)]
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: true, remotes: remotes))
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: false, remotes: remotes))
        render(RestoreConfirmationView(version: scheduledVersion(), remoteName: "B2", currentFileExists: true))
        render(RestoreConfirmationView(version: version("top.txt", backup: ".b/top.txt"), remoteName: "B2",
                                       currentFileExists: true, remotes: remotes, initialMode: .toNewLocation))
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: true,
                                       initialMode: .entireFolder))
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: true,
                                       initialError: "remote is read-only"))
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: true,
                                       initialComplete: true))
        render(RestoreConfirmationView(version: version(), remoteName: "B2", currentFileExists: true,
                                       initialRestoring: true))
    }

    private func folderSheet(_ src: FakeFolderSource, snapshotPath: String? = nil) -> FolderRestoreConfirmationView {
        FolderRestoreConfirmationView(snapshot: snapshot(snapshotPath ?? snapPath), remoteName: "B2",
                                      folderPath: "top", currentItems: [], source: src)
    }

    func testFolderSheetRendersLoadingPlanEmptyAndErrorStates() async {
        // Loaded plan with modified, deleted and to-delete rows.
        let src = source()
        src.contents[snapPath] = [file("a.txt", size: 5), file("b.txt", size: 6), file("e.txt", size: 3)]
        src.live["top"] = [file("a.txt", size: 5), file("e.txt", size: 4),
                           BackupContentItem(path: "new.txt", name: "new.txt", isDir: false, size: 1, modTime: "2099-01-01T00:00:00Z")]
        src.live["top/sub"] = []
        await ViewHost.session(folderSheet(src), size: CGSize(width: 520, height: 720)) { host in
            await host.settle(passes: 20)
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
        // Nothing to do.
        let same = FakeFolderSource()
        same.versioning["top/.top-versioning"] = [("2026-03-01_10-00-00", true)]
        same.contents[snapPath] = [file("a.txt", size: 5)]
        same.live["top"] = [file("a.txt", size: 5)]
        await ViewHost.session(folderSheet(same)) { host in await host.settle(passes: 20) }
        // Error.
        let bad = source()
        bad.contentsFailure = NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "listing denied"])
        await ViewHost.session(folderSheet(bad)) { host in await host.settle(passes: 20) }
    }

    func testFolderSheetShowsProgressAndCompletionFromTheModel() async {
        let src = source()
        let m = model(src)
        await m.loadRestorePlan()
        await m.performFolderRestore()
        let done = FolderRestoreConfirmationView(snapshot: snapshot(), remoteName: "B2", folderPath: "top",
                                                 currentItems: [], model: m)
        await ViewHost.session(done) { host in await host.settle(passes: 20) }

        let failed = model(source())
        await failed.loadRestorePlan()
        failed.restoreError = "restore refused"
        failed.isRestoring = true
        failed.currentOperation = "Restoring b.txt..."
        failed.restoredCount = 1
        let busy = FolderRestoreConfirmationView(snapshot: snapshot(), remoteName: "B2", folderPath: "top",
                                                 currentItems: [], model: failed)
        await ViewHost.session(busy) { host in await host.settle(passes: 20) }
    }
}
