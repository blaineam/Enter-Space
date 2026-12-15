//
//  VirtualFolderLogicTests.swift
//  EnterSpaceTests
//
//  The point-in-time folder browser's pure half: path / breadcrumb maths, the
//  listing-to-rows mapping, the local lister, and every status decision of the
//  live-vs-snapshot merge (current / modified / deleted, folders, hidden
//  version stores, backup-directory snapshots, sub-levels). Plain values only.
//

import XCTest
@testable import EnterSpace

final class VirtualFolderLogicTests: XCTestCase {

    private typealias Item = VirtualFolderListItem
    private let snapTime = ISO8601DateFormatter().date(from: "2026-06-01T00:00:00Z")!
    private let before = "2026-05-01T00:00:00Z"
    private let after = "2026-07-01T00:00:00Z"

    private func snapshot(_ path: String = "proj/.proj-versioning/2026-06-01") -> BackupSnapshot {
        BackupSnapshot(path: path, timestamp: snapTime, source: .remoteVersioning(remoteName: "s3"))
    }

    private func context(rel: String = "", top: String = "proj", dirMode: Bool = false,
                         snap: BackupSnapshot? = nil) -> VirtualFolderLogic.Context {
        .init(relativePath: rel, topLevelFolder: top, isBackupDirectorySnapshot: dirMode, snapshot: snap ?? snapshot())
    }

    private func file(_ path: String, size: Int64 = 10, mod: String? = nil) -> Item {
        Item(path: path, name: (path as NSString).lastPathComponent, isDir: false, size: size, modTime: mod ?? before)
    }

    private func dir(_ name: String, mod: String? = nil) -> Item {
        Item(path: "", name: name, isDir: true, size: 0, modTime: mod ?? before)
    }

    private func merge(_ backup: [Item], _ current: [Item], _ ctx: VirtualFolderLogic.Context? = nil) -> [String: VirtualFolderItem] {
        let rows = VirtualFolderLogic.buildMergedView(backupContents: backup, currentContents: current, context: ctx ?? context())
        return Dictionary(rows.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Paths

    func testTopLevelFolderComesFromTheSnapshotPathUnlessBrowsingABackupDirectory() {
        XCTAssertEqual(VirtualFolderLogic.topLevelFolder(snapshotPath: "proj/.proj-versioning/x", isBackupDirectorySnapshot: false), "proj")
        XCTAssertEqual(VirtualFolderLogic.topLevelFolder(snapshotPath: "proj/x", isBackupDirectorySnapshot: true), "")
        XCTAssertEqual(VirtualFolderLogic.topLevelFolder(snapshotPath: "", isBackupDirectorySnapshot: false), "")
    }

    func testDisplayAndRelativePaths() {
        XCTAssertEqual(VirtualFolderLogic.displayPath(navigatedPath: "", currentPath: "//proj/docs"), "proj/docs")
        XCTAssertEqual(VirtualFolderLogic.displayPath(navigatedPath: "/proj/a", currentPath: "proj"), "proj/a")
        XCTAssertEqual(VirtualFolderLogic.relativePath(navigatedPath: "", currentPath: "proj/docs", topLevelFolder: "proj"), "docs")
        XCTAssertEqual(VirtualFolderLogic.relativePath(navigatedPath: "", currentPath: "proj", topLevelFolder: "proj"), "")
        XCTAssertEqual(VirtualFolderLogic.relativePath(navigatedPath: "proj/a/b", currentPath: "proj", topLevelFolder: "proj"), "a/b")
        XCTAssertEqual(VirtualFolderLogic.relativePath(navigatedPath: "", currentPath: "other/x", topLevelFolder: "proj"), "other/x")
        XCTAssertEqual(VirtualFolderLogic.relativePath(navigatedPath: "", currentPath: "", topLevelFolder: ""), "")
    }

    func testBreadcrumbComponentsAccumulateAndFlagTheLast() {
        let parts = VirtualFolderLogic.pathComponents(displayPath: "proj/a/b")
        XCTAssertEqual(parts.map(\.name), ["proj", "a", "b"])
        XCTAssertEqual(parts.map(\.path), ["proj", "proj/a", "proj/a/b"])
        XCTAssertEqual(parts.map(\.isLast), [false, false, true])
        XCTAssertTrue(VirtualFolderLogic.pathComponents(displayPath: "").isEmpty)
    }

    func testVersionStoreNames() {
        XCTAssertTrue(VirtualFolderLogic.isVersioningFolder(".proj-versioning"))
        XCTAssertFalse(VirtualFolderLogic.isVersioningFolder("proj-versioning"))
        XCTAssertFalse(VirtualFolderLogic.isVersioningFolder(".previous-versions"))
        XCTAssertTrue(VirtualFolderLogic.isVersionStoreDirectory(".previous-versions"))
        XCTAssertTrue(VirtualFolderLogic.isVersionStoreDirectory(".x-versioning"))
        XCTAssertFalse(VirtualFolderLogic.isVersionStoreDirectory("previous-versions"))
        XCTAssertFalse(VirtualFolderLogic.isVersionStoreDirectory(".hidden"))
    }

    // MARK: Listing -> rows

    func testLevelItemsMapFilesAndFoldersAndDropVersionStores() {
        let files = [
            DirectRemoteFile(path: "a.txt", name: "a.txt", size: 5, modTime: before, isDirectory: false, mimeType: nil),
            DirectRemoteFile(path: "docs", name: "docs", size: 0, modTime: before, isDirectory: true, mimeType: nil),
            DirectRemoteFile(path: ".previous-versions", name: ".previous-versions", size: 0, modTime: before, isDirectory: true, mimeType: nil),
            DirectRemoteFile(path: ".proj-versioning", name: ".proj-versioning", size: 0, modTime: before, isDirectory: true, mimeType: nil),
            // A FILE with a version-store name is content, not a store.
            DirectRemoteFile(path: ".previous-versions", name: ".previous-versions", size: 3, modTime: before, isDirectory: false, mimeType: nil)
        ]
        let items = VirtualFolderLogic.levelItems(from: files, relativePath: "sub")
        XCTAssertEqual(items.map(\.path), ["sub/a.txt", "sub/docs/", "sub/.previous-versions"])
        XCTAssertEqual(items.map(\.isDir), [false, true, false])
        XCTAssertEqual(items[0].size, 5)
        XCTAssertEqual(VirtualFolderLogic.levelItems(from: files, relativePath: "").first?.path, "a.txt")
    }

    func testLocalListingIncludesHiddenFilesAndFolders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vf-local-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try "hello".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "h".write(to: dir.appendingPathComponent(".dot"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = VirtualFolderLogic.listLocalDirectory(path: dir.path)
        let byName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0) })
        XCTAssertEqual(Set(byName.keys), ["a.txt", ".dot", "folder"])
        XCTAssertEqual(byName["a.txt"]?.size, 5)
        XCTAssertEqual(byName["folder"]?.isDir, true)
        XCTAssertNotNil(ISO8601DateFormatter().date(from: byName["a.txt"]!.modTime))
        XCTAssertTrue(VirtualFolderLogic.listLocalDirectory(path: dir.appendingPathComponent("missing").path).isEmpty)
    }

    // MARK: Merge: files

    func testFileMissingFromTheLiveFolderIsDeletedAndRestorable() {
        let rows = merge([file("a.txt")], [])
        let a = rows["a.txt"]
        XCTAssertEqual(a?.status, .deleted)
        XCTAssertEqual(a?.path, "proj/a.txt")
        XCTAssertEqual(a?.backupVersion?.backupPath, "proj/.proj-versioning/2026-06-01/a.txt")
        XCTAssertEqual(a?.backupVersion?.originalPath, "proj/a.txt")
        XCTAssertEqual(a?.isRecoverable, true)
    }

    func testSameSizeAndOlderLiveCopyIsCurrentButNewerOrDifferentIsModified() {
        let backup = [file("same.txt", size: 10), file("newer.txt", size: 10), file("bigger.txt", size: 10)]
        let current = [file("same.txt", size: 10, mod: before),
                       file("newer.txt", size: 10, mod: after),
                       file("bigger.txt", size: 99, mod: before)]
        let rows = merge(backup, current)
        XCTAssertEqual(rows["same.txt"]?.status, .current)
        XCTAssertEqual(rows["newer.txt"]?.status, .modified)
        XCTAssertEqual(rows["bigger.txt"]?.status, .modified)
    }

    func testBackupModTimeIsParsedAndFallsBackToTheSnapshotTime() {
        let rows = merge([file("good.txt", mod: before), file("bad.txt", mod: "yesterday-ish")], [])
        XCTAssertEqual(rows["good.txt"]?.modTime, ISO8601DateFormatter().date(from: before))
        XCTAssertEqual(rows["bad.txt"]?.modTime, snapTime)
    }

    func testVersionStoresAndDuplicateNamesAreSkipped() {
        let backup = [file(".proj-versioning/x.txt"), file("dup.txt", size: 1), file("dup.txt", size: 2)]
        let current = [dir(".proj-versioning"), file("only-live.txt", mod: before)]
        let rows = VirtualFolderLogic.buildMergedView(backupContents: backup, currentContents: current, context: context())
        XCTAssertEqual(rows.filter { $0.name == "dup.txt" }.count, 1)
        XCTAssertEqual(rows.filter { $0.name == "dup.txt" }.first?.size, 1)
        XCTAssertFalse(rows.contains { $0.name.contains("versioning") })
        XCTAssertTrue(rows.contains { $0.name == "only-live.txt" })
    }

    // MARK: Merge: folders and live-only rows

    func testFolderStatusFollowsLiveExistenceAndBackupContent() {
        let backup = [file("gone/x.txt"), file("changed/y.txt")]
        let current = [dir("changed"), dir("quiet")]
        let rows = merge(backup, current)
        XCTAssertEqual(rows["gone"]?.status, .deleted)
        XCTAssertEqual(rows["gone"]?.isDirectory, true)
        XCTAssertEqual(rows["gone"]?.path, "proj/gone")
        XCTAssertNil(rows["gone"]?.backupVersion)
        XCTAssertEqual(rows["changed"]?.status, .modified)
        // A live folder with nothing in the backup is carried as unchanged.
        XCTAssertEqual(rows["quiet"]?.status, .current)
        XCTAssertEqual(rows["quiet"]?.isDirectory, true)
        XCTAssertEqual(rows["gone"]?.isRecoverable, true)
    }

    func testLiveOnlyFilesAppearUnlessTheyPostDateTheSnapshot() {
        let rows = merge([], [file("old.txt", size: 7, mod: before), file("fresh.txt", mod: after), file("undated.txt", mod: "??")])
        XCTAssertEqual(rows["old.txt"]?.status, .current)
        XCTAssertEqual(rows["old.txt"]?.size, 7)
        XCTAssertNil(rows["old.txt"]?.backupVersion)
        XCTAssertNil(rows["fresh.txt"])
        XCTAssertEqual(rows["undated.txt"]?.modTime, snapTime)
    }

    func testSubLevelsOnlyConsiderTheirOwnPrefix() {
        let backup = [file("docs/a.txt"), file("other/b.txt"), file("docs/deep/c.txt")]
        let rows = merge(backup, [], context(rel: "docs"))
        XCTAssertEqual(Set(rows.keys), ["a.txt", "deep"])
        XCTAssertEqual(rows["a.txt"]?.path, "proj/docs/a.txt")
        XCTAssertEqual(rows["deep"]?.path, "proj/docs/deep")
        let live = merge([], [file("z.txt", mod: before)], context(rel: "docs"))
        XCTAssertEqual(live["z.txt"]?.path, "proj/docs/z.txt")
    }

    func testLiveRowPathWithoutATopLevelFolder() {
        let ctx = context(top: "")
        XCTAssertEqual(merge([], [file("a.txt", mod: before)], ctx)["a.txt"]?.path, "a.txt")
        XCTAssertEqual(merge([], [file("a.txt", mod: before)], context(rel: "sub", top: ""))["a.txt"]?.path, "sub/a.txt")
        XCTAssertEqual(merge([file("a.txt")], [], ctx)["a.txt"]?.path, "a.txt")
    }

    // MARK: Merge: backup-directory snapshots

    func testBackupDirectorySnapshotsMarkEverythingModifiedWithRelativePaths() {
        let snap = snapshot("previous-versions/2026-06-01")
        let rows = merge([file("a.txt"), file("sub/b.txt")], [], context(top: "", dirMode: true, snap: snap))
        XCTAssertEqual(rows["a.txt"]?.status, .modified)
        XCTAssertEqual(rows["a.txt"]?.path, "a.txt")
        XCTAssertEqual(rows["a.txt"]?.backupVersion?.backupPath, "previous-versions/2026-06-01/a.txt")
        XCTAssertEqual(rows["sub"]?.status, .modified)
        XCTAssertEqual(rows["sub"]?.path, "sub")
        let nested = merge([file("sub/inner/c.txt")], [], context(rel: "sub", top: "", dirMode: true, snap: snap))
        XCTAssertEqual(nested["inner"]?.path, "sub/inner")
    }
}
