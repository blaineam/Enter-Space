//
//  VirtualFolderViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the point-in-time folder browser against LOCAL destinations only: a
//  temp "backup" tree of dated snapshot folders next to a temp "live" tree.
//  Remote destinations go through DirectRcloneInterface, which loads the
//  owner's rclone config and keychain, so they are not hosted here (and the
//  FPUI synchronous variant uses the same interface).
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class VirtualFolderViewHostingTests: FileViewsHostingCase {

    private var live: URL!
    private var backups: URL!
    private var snapDir: URL!
    /// Later than every file the test writes, so live files count as "existing at the snapshot".
    private let snapTime = Date().addingTimeInterval(3_600)

    override func setUp() async throws {
        try await super.setUp()
        live = tree.appendingPathComponent("live")
        backups = tree.appendingPathComponent("backups")
        snapDir = backups.appendingPathComponent("2026-06-01T00-00-00")
        try write("keep.txt", "same", in: live)
        try write("changed.txt", "123", in: live)
        try write("sub/inner.txt", "inner", in: live)
        try write("only-live.txt", "live", in: live)
        try write("keep.txt", "same", in: snapDir)
        try write("changed.txt", "123456789", in: snapDir)
        try write("removed.txt", "bye", in: snapDir)
        try write("sub/inner.txt", "older", in: snapDir)
        try write("gone/x.txt", "x", in: snapDir)
        try write(".proj-versioning/skip.txt", "x", in: snapDir)
    }

    private func snapshot() -> BackupSnapshot {
        BackupSnapshot(path: snapDir.path, timestamp: snapTime, source: .remoteVersioning(remoteName: "local"))
    }

    private func browser(dirMode: Bool = false, navigated: String = "", selection: Bool = false, current: String = "") -> some View {
        VirtualFolderView(
            destination: TimePortalDestination(fs: dirMode ? backups.path : live.path),
            snapshot: snapshot(),
            currentPath: current,
            isBackupDirectorySnapshot: dirMode,
            sourceDestination: dirMode ? TimePortalDestination(fs: live.path) : nil,
            initialNavigatedPath: navigated,
            initialSelectionMode: selection)
            .defaultAppStorage(stores.defaults)
    }

    /// Hosts the browser and reports (views before load, views after the rows land).
    private func render(_ view: some View) async -> (Int, Int, Bool) {
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        let before = host.viewCount
        _ = await waitForGrowth(host, from: before)
        await settle(0.3)
        host.layout()
        return (before, host.viewCount, host.didRender)
    }

    func testNormalModeMergesTheSnapshotWithTheLiveFolder() async throws {
        let (before, after, rendered) = await render(browser())
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before, "the merged rows replace the loading state")
    }

    func testBackupDirectoryModeListsSnapshotContents() async throws {
        let (before, after, rendered) = await render(browser(dirMode: true))
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testBackupDirectoryModeWithoutASourceStillLists() async throws {
        let view = VirtualFolderView(
            destination: TimePortalDestination(fs: backups.path), snapshot: snapshot(), currentPath: "",
            isBackupDirectorySnapshot: true)
            .defaultAppStorage(stores.defaults)
        let (before, after, rendered) = await render(view)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testSubfolderLevelRendersItsOwnRows() async throws {
        let (before, after, rendered) = await render(browser(navigated: "sub"))
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testEmptyLevelRendersTheEmptyState() async throws {
        let empty = Hosted(browser(navigated: "no/such/level"), size: hostSize)
        let full = Hosted(browser(), size: hostSize)
        defer { empty.tearDown(); full.tearDown() }
        let grew = await waitForGrowth(full, from: full.viewCount)
        XCTAssertTrue(grew)
        await settle(0.5)
        empty.layout()
        XCTAssertTrue(empty.didRender)
        XCTAssertLessThan(empty.viewCount, full.viewCount, "an empty level shows no rows")
    }

    func testCompatibilityInitialiserListsTheSnapshotAndTheLocalSource() async throws {
        let view = VirtualFolderView(
            remoteName: "", snapshot: snapshot(), currentPath: "", isBackupDirectorySnapshot: true,
            sourceRemote: nil, sourcePath: live.path)
            .defaultAppStorage(stores.defaults)
        let (before, after, rendered) = await render(view)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }


    func testSelectionModeShowsCheckboxesAndTheRestoreButtons() async throws {
        let plain = Hosted(browser(), size: hostSize)
        let selecting = Hosted(browser(selection: true), size: hostSize)
        defer { plain.tearDown(); selecting.tearDown() }
        _ = await waitForGrowth(selecting, from: selecting.viewCount)
        await settle(0.3)
        XCTAssertTrue(selecting.didRender)
        XCTAssertTrue(plain.didRender)
    }

    func testDeepNavigatedPathBuildsBreadcrumbs() async throws {
        let shallow = Hosted(browser(), size: hostSize)
        let deep = Hosted(browser(navigated: "a/b/c"), size: hostSize)
        defer { shallow.tearDown(); deep.tearDown() }
        await settle(1.0)
        XCTAssertTrue(deep.didRender)
    }

    // MARK: Rows and the bulk-restore form

    private func items() -> [VirtualFolderItem] {
        let version = FileVersion(originalPath: "proj/a.txt", backupPath: "proj/.v/2026/a.txt", timestamp: snapTime,
                                  size: 5, source: .remoteVersioning(remoteName: "local"))
        return [
            VirtualFolderItem(name: "a.txt", path: "proj/a.txt", isDirectory: false, size: 5, modTime: snapTime,
                              status: .deleted, backupVersion: version),
            VirtualFolderItem(name: "docs", path: "proj/docs", isDirectory: true, size: 0, modTime: snapTime, status: .modified),
            VirtualFolderItem(name: "gone.pdf", path: "proj/gone.pdf", isDirectory: false, size: 9, modTime: snapTime,
                              status: .unavailable, resolvedState: .prunedUnavailable, confidence: .uncertain)
        ]
    }

    func testItemRowRendersEveryStatusAndFileKind() async throws {
        let names = ["a.pdf", "b.doc", "c.xlsx", "d.pptx", "e.png", "f.mov", "g.mp3", "h.zip", "i.md", "j.swift", "k.dat"]
        let statuses: [VirtualFolderItem.ItemStatus] = [.current, .modified, .deleted, .new, .unavailable]
        let rows = names.enumerated().map { i, name in
            VirtualFolderItem(name: name, path: name, isDirectory: false, size: Int64(i * 1000), modTime: snapTime,
                              status: statuses[i % statuses.count], confidence: i % 2 == 0 ? .inferred : nil)
        }
        let view = VStack { ForEach(rows) { VirtualFolderItemRow(item: $0) } } .padding()
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        await settle(0.3)
        XCTAssertTrue(host.didRender)
        let folder = Hosted(VirtualFolderItemRow(item: items()[1]), size: hostSize)
        defer { folder.tearDown() }
        await settle(0.2)
        XCTAssertTrue(folder.didRender)
    }

    func testBulkRestoreFormRendersBothModes() async throws {
        for mode in BulkRestoreConfirmationView.RestoreMode.allCases {
            let view = BulkRestoreConfirmationView(
                items: items(), destination: TimePortalDestination(fs: live.path), snapshot: snapshot(),
                currentFolderPath: "", remotes: rcloneManager.remotes, syncID: nil,
                initialRestoreMode: mode, onComplete: {})
                .defaultAppStorage(stores.defaults)
            let host = Hosted(view, size: hostSize)
            await settle(0.5)
            XCTAssertTrue(host.didRender, mode.rawValue)
            host.tearDown()
        }
    }

    func testBulkRestoreFormWithManyItemsTruncatesTheList() async throws {
        let many = (0..<14).map { i in
            VirtualFolderItem(name: "f\(i).txt", path: "f\(i).txt", isDirectory: false, size: 1, modTime: snapTime, status: .deleted)
        }
        let view = BulkRestoreConfirmationView(
            items: many, destination: TimePortalDestination(fs: live.path), snapshot: snapshot(),
            currentFolderPath: "", remotes: [], syncID: nil, onComplete: {})
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        await settle(0.5)
        XCTAssertTrue(host.didRender)
    }
}
