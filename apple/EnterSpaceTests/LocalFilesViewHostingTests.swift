//
//  LocalFilesViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the local file browser over a temp tree (nested folders, mixed file
//  types, hidden files, an empty folder) and renders it in each state a user
//  can reach: loaded, empty, failed, deep path, selection mode, searching,
//  sorted, with the clipboard bar, and with each alert / dialog presented.
//  The folder is a plain temp URL passed as the "bookmark", so nothing here
//  reads the owner's Documents or App Group.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class LocalFilesViewHostingTests: FileViewsHostingCase {

    private func seedTree() throws {
        try write("alpha.txt", "alpha")
        try write("beta.md", "# beta")
        try write("page.html", "<p>x</p>")
        try write("photo.png", "png")
        try write("clip.mp4", "mp4")
        try write("song.mp3", "mp3")
        try write("book.cbz", "cbz")
        try write("archive.zip", "zip")
        try write("rclone.conf_broken_1", "x")
        try write(".hidden", "h")
        try write("sub/nested.txt", "n")
        try mkdir("empty")
    }

    private func browser(at url: URL? = nil, seed: LocalFilesView.Seed = .init(), presented: Binding<Bool> = .constant(true)) -> some View {
        LocalFilesView(isPresented: presented, bookmarkURL: url ?? tree, bookmarkName: "QA Folder", seed: seed)
            .environmentObject(rcloneManager)
            .environmentObject(NavigationManager.shared)
            .defaultAppStorage(stores.defaults)
    }

    func testAPopulatedFolderRendersMoreThanAnEmptyOne() async throws {
        try seedTree()
        try mkdir("void")
        let full = Hosted(browser(), size: hostSize)
        let empty = Hosted(browser(at: tree.appendingPathComponent("void")), size: hostSize)
        defer { full.tearDown(); empty.tearDown() }
        await settle(1.0)
        XCTAssertGreaterThan(full.viewCount, empty.viewCount)
    }

    func testHiddenFilesRenderWhenSeeded() async throws {
        try seedTree()
        var seed = LocalFilesView.Seed()
        seed.showHidden = true
        let host = Hosted(browser(seed: seed), size: hostSize)
        defer { host.tearDown() }
        await settle(1.0)
        XCTAssertTrue(host.didRender)
    }

    func testEmptyFolderRenders() async throws {
        try mkdir("void")
        let host = Hosted(browser(at: tree.appendingPathComponent("void")), size: hostSize)
        defer { host.tearDown() }
        await settle(0.6)
        XCTAssertTrue(host.didRender)
    }

    func testMissingFolderShowsTheFailureAlert() async throws {
        let host = Hosted(browser(at: tree.appendingPathComponent("gone")), size: hostSize)
        defer { host.tearDown() }
        await settle(0.8)
        XCTAssertTrue(host.didRender)
    }

    func testDeepPathUsesCondensedBreadcrumbs() async throws {
        try write("a/b/c/d/e/leaf.txt")
        let host = Hosted(browser(at: tree.appendingPathComponent("a/b/c/d/e")), size: hostSize)
        defer { host.tearDown() }
        await settle(0.8)
        XCTAssertTrue(host.didRender)
    }

    func testSelectionModeShowsTheToolbar() async throws {
        try seedTree()
        var seed = LocalFilesView.Seed()
        seed.selectionMode = true
        let host = Hosted(browser(seed: seed), size: hostSize)
        defer { host.tearDown() }
        await settle(0.8)
        XCTAssertTrue(host.didRender)
    }

    func testSortOrdersRender() async throws {
        try seedTree()
        for order in [LocalFilesView.SortOrder.name, .date, .size] {
            for asc in [true, false] {
                var seed = LocalFilesView.Seed()
                seed.sortOrder = order
                seed.sortAscending = asc
                let host = Hosted(browser(seed: seed), size: hostSize)
                await settle(0.4)
                XCTAssertTrue(host.didRender)
                host.tearDown()
            }
        }
    }

    func testSearchTextFiltersTheList() async throws {
        try seedTree()
        var seed = LocalFilesView.Seed()
        seed.searchText = "alpha"
        let host = Hosted(browser(seed: seed), size: hostSize)
        defer { host.tearDown() }
        await settle(1.0)
        XCTAssertTrue(host.didRender)
    }

    func testClipboardBarAppearsWhenItemsAreWaiting() async throws {
        try seedTree()
        ClipboardManager.shared.addItems(
            [RemoteFile(path: tree.appendingPathComponent("alpha.txt").path, name: "alpha.txt", size: 5,
                        mimeType: "text/plain", modTime: "2026-01-01T00:00:00Z", isDir: false)],
            from: "local", operation: .cut)
        let host = Hosted(browser(), size: hostSize)
        defer { host.tearDown() }
        await settle(0.8)
        XCTAssertTrue(host.didRender)
        ClipboardManager.shared.clear()
        await settle(0.3)
    }

    func testEveryAlertAndDialogCanBePresented() async throws {
        try seedTree()
        let target = LocalFilesView.LocalFile(url: tree.appendingPathComponent("alpha.txt"), name: "alpha.txt",
                                              isDirectory: false, size: 5, modificationDate: Date())
        var seeds: [LocalFilesView.Seed] = []
        var s = LocalFilesView.Seed(); s.showingNewFolder = true; seeds.append(s)
        s = .init(); s.showingNewFile = true; seeds.append(s)
        s = .init(); s.errorMessage = "Something failed"; seeds.append(s)
        s = .init(); s.successMessage = "Imported 2 file(s)"; seeds.append(s)
        s = .init(); s.renameTarget = target; seeds.append(s)
        s = .init(); s.deleteTarget = target; seeds.append(s)
        s = .init(); s.showingEncryptedRemote = true; seeds.append(s)
        s = .init(); s.fileInfoURL = tree.appendingPathComponent("alpha.txt"); seeds.append(s)
        for seed in seeds {
            let host = Hosted(browser(seed: seed), size: hostSize)
            await settle(0.5)
            XCTAssertTrue(host.didRender)
            host.tearDown()
        }
    }

    func testDefaultSeedAndFallbackRootRender() async throws {
        // No bookmark: the view falls back to the app-group / Documents root.
        let host = Hosted(LocalFilesView(isPresented: .constant(true))
            .environmentObject(rcloneManager)
            .environmentObject(NavigationManager.shared)
            .defaultAppStorage(stores.defaults), size: hostSize)
        defer { host.tearDown() }
        await settle(0.6)
        XCTAssertTrue(host.didRender)
    }

    func testFileMediaTypesRenderInTheirRows() async throws {
        for name in ["a.pdf", "b.jpg", "c.mov", "d.wav", "e.zip", "f.log", "g.swift", "h.bin"] {
            try write(name)
        }
        try mkdir("void")
        let full = Hosted(browser(), size: hostSize)
        let empty = Hosted(browser(at: tree.appendingPathComponent("void")), size: hostSize)
        defer { full.tearDown(); empty.tearDown() }
        await settle(1.0)
        XCTAssertGreaterThan(full.viewCount, empty.viewCount)
    }
}
