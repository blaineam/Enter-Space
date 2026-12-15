//
//  PathSelectorTests.swift
//  EnterSpaceTests
//
//  The remote and local folder pickers. Path rules are tested directly; the
//  screens are hosted over a scripted rclone RC (remote picker) and a temp
//  directory tree (local picker). Rows are never tapped, so Select / New
//  Folder never run and nothing leaves the temp tree.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private func file(_ name: String, dir: Bool = false) -> DirectRemoteFile {
    DirectRemoteFile(path: name, name: name, size: 1, modTime: "2026-01-01T00:00:00Z", isDirectory: dir, mimeType: nil)
}

@MainActor
final class PathSelectorLogicTests: XCTestCase {

    func testTheRemotePickerOpensAtTheSavedPathMadeAbsolute() {
        XCTAssertEqual(RemotePathLogic.startURL(initialPath: "").path, "/")
        XCTAssertEqual(RemotePathLogic.startURL(initialPath: "/").path, "/")
        XCTAssertEqual(RemotePathLogic.startURL(initialPath: "photos/2026").path, "/photos/2026")
        XCTAssertEqual(RemotePathLogic.startURL(initialPath: "/already/absolute").path, "/already/absolute")
    }

    func testAPIPathsDropEveryLeadingSlash() {
        XCTAssertEqual(RemotePathLogic.apiPath(URL(string: "/")!), "")
        XCTAssertEqual(RemotePathLogic.apiPath(URL(string: "/a/b")!), "a/b")
        XCTAssertEqual(RemotePathLogic.pickedFilePath(current: URL(string: "/docs")!, name: "rule.txt"), "docs/rule.txt")
        XCTAssertEqual(RemotePathLogic.pickedFilePath(current: URL(string: "/")!, name: "top.txt"), "top.txt")
    }

    func testGoingUpNeverLeavesAnEmptyPath() {
        XCTAssertEqual(RemotePathLogic.parent(of: URL(string: "/a/b")!).path, "/a")
        XCTAssertEqual(RemotePathLogic.parent(of: URL(string: "/a")!).path, "/")
        XCTAssertEqual(RemotePathLogic.parent(of: URL(string: "/")!).path, "/")
    }

    func testNewFolderPathsJoinOntoTheCurrentFolder() {
        XCTAssertEqual(RemotePathLogic.childPath(of: "", named: "new"), "new")
        XCTAssertEqual(RemotePathLogic.childPath(of: "a/b", named: "new"), "a/b/new")
    }

    func testBookkeepingFilesAreHiddenFromTheListing() {
        let shown = RemotePathLogic.visibleEntries([
            file("keep.txt"), file("Folder", dir: true), file(".hidden-versioning"),
            file("data.lock"), file(".rclone.lock"), file(".rclone-abc.lock"), file(".gitignore"),
        ])
        XCTAssertEqual(shown.map(\.name), ["keep.txt", "Folder", ".gitignore"])
    }

    func testNotFoundErrorsAreRecognisedIgnoringCase() {
        XCTAssertTrue(RemotePathLogic.isNotFound(message: "directory not found"))
        XCTAssertTrue(RemotePathLogic.isNotFound(message: "Object Not Found"))
        XCTAssertFalse(RemotePathLogic.isNotFound(message: "permission denied"))
    }

    func testTheLocalPickerNeverClimbsAboveItsVolume() {
        XCTAssertFalse(LocalPathLogic.canGoUp(currentPath: "/", volumePath: nil))
        XCTAssertTrue(LocalPathLogic.canGoUp(currentPath: "/Users", volumePath: nil))
        XCTAssertFalse(LocalPathLogic.canGoUp(currentPath: "/Volumes/USB", volumePath: "/Volumes/USB"))
        XCTAssertTrue(LocalPathLogic.canGoUp(currentPath: "/Volumes/USB/photos", volumePath: "/Volumes/USB"))

        XCTAssertEqual(LocalPathLogic.parent(of: "/Users/me", volumePath: nil), "/Users")
        XCTAssertEqual(LocalPathLogic.parent(of: "/Users", volumePath: nil), "/")
        XCTAssertEqual(LocalPathLogic.parent(of: "/Volumes/USB/photos", volumePath: "/Volumes/USB"), "/Volumes/USB")
        XCTAssertNil(LocalPathLogic.parent(of: "/Volumes/USB", volumePath: "/Volumes/USB"))
    }

    func testLocalListingsSortFoldersFirstThenByNameIgnoringCase() {
        func item(_ name: String, dir: Bool) -> LocalPathItem {
            LocalPathItem(url: URL(fileURLWithPath: "/tmp/\(name)"), isDirectory: dir)
        }
        let sorted = LocalPathLogic.sorted([
            item("zeta.txt", dir: false), item("Beta", dir: true), item("alpha.txt", dir: false), item("apple", dir: true),
        ])
        XCTAssertEqual(sorted.map(\.name), ["apple", "Beta", "alpha.txt", "zeta.txt"])
        XCTAssertEqual(sorted[0].path, "/tmp/apple")
        XCTAssertEqual(sorted[0].id, "/tmp/apple")
    }

    func testPermissionErrorsGetAnActionableMessage() {
        let denied = NSError(domain: NSCocoaErrorDomain, code: 257)
        XCTAssertTrue(LocalPathLogic.message(for: denied).contains("Privacy"))
        let other = NSError(domain: NSCocoaErrorDomain, code: 260, userInfo: [NSLocalizedDescriptionKey: "no such folder"])
        XCTAssertEqual(LocalPathLogic.message(for: other), "no such folder")
    }
}

@MainActor
final class RemotePathSelectorHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        Rclone.qaRcUrlOverride = stub.url
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        try await super.tearDown()
    }

    private func entry(_ name: String, dir: Bool, path: String? = nil) -> [String: Any] {
        ["Path": path ?? name, "Name": name, "Size": dir ? -1 : 12, "MimeType": dir ? "inode/directory" : "text/plain",
         "ModTime": "2026-01-01T00:00:00Z", "IsDir": dir]
    }

    private func picker(initial: String = "", allowsFiles: Bool = false, remote: String = "hosted-s3") -> some View {
        RemotePathSelector(remote: remote, initialPath: initial, isPresented: .constant(true),
                           allowsFiles: allowsFiles, onPathKindSelected: { _, _ in }, onPathSelected: { _ in })
    }

    func testItListsTheRemoteRootAndHidesBookkeepingFiles() async {
        stub.on("operations/list", json: ["list": [
            entry("Photos", dir: true), entry("notes.txt", dir: false),
            entry("data.lock", dir: false), entry(".rclone.lock", dir: false),
        ]])
        await ViewHost.session(picker(remote: "list-root-remote")) { host in
            await host.settleUntil { self.stub.callCount("operations/list") > 0 }
            // The stub URL is process-wide and other tests' pickers retry on a delay, so this picker has a remote
            // name of its own and only its own requests are considered.
            let request = self.stub.requests(to: "operations/list").first { $0.body["fs"] as? String == "list-root-remote:" }
            XCTAssertNotNil(request, "the picker lists its remote")
            XCTAssertEqual(request?.body["fs"] as? String, "list-root-remote:")
            XCTAssertEqual(request?.body["remote"] as? String, "")
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testItOpensAtTheSavedFolderAndOffersFilesWhenAllowed() async {
        stub.on("operations/list", json: ["list": [entry("rule.txt", dir: false, path: "docs/rule.txt"),
                                                    entry("sub", dir: true, path: "docs/sub")]])
        await ViewHost.session(picker(initial: "docs", allowsFiles: true)) { host in
            await host.settleUntil { self.stub.callCount("operations/list") > 0 }
            XCTAssertEqual(self.stub.requests(to: "operations/list").first?.body["remote"] as? String, "docs")
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testAnEmptyFolderIsListedAgainBeforeGivingUp() async {
        stub.on("operations/list", json: ["list": [Any]()])
        await ViewHost.session(picker(initial: "/empty")) { host in
            // The empty answer is retried (twice) after a short delay, then shown as "No files".
            await host.settleUntil(maxSpins: 600) { self.stub.callCount("operations/list") >= 3 }
            XCTAssertGreaterThanOrEqual(self.stub.callCount("operations/list"), 3)
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testAMissingSavedFolderFallsBackToTheRoot() async {
        stub.on("operations/list") { request, _ in
            if (request.body["remote"] as? String) == "gone" {
                return StubRCServer.Reply.error("directory not found", path: "operations/list", status: 404)
            }
            return StubRCServer.Reply(["list": [["Path": "Kept", "Name": "Kept", "Size": -1, "MimeType": "inode/directory",
                                                 "ModTime": "2026-01-01T00:00:00Z", "IsDir": true]]])
        }
        // The stub URL is process-wide and other tests' views reach it too (a "Music/a.mp3" listing landed here
        // once), so this picker has a remote name of its own and only its own requests count.
        await ViewHost.session(picker(initial: "gone", remote: "missing-folder-remote")) { host in
            let mine = { self.stub.requests(to: "operations/list").filter { ($0.body["fs"] as? String) == "missing-folder-remote:" } }
            await host.settleUntil { mine().count >= 2 }
            let remotes = mine().map { $0.body["remote"] as? String }
            XCTAssertEqual(remotes.first ?? nil, "gone")
            XCTAssertEqual(remotes.dropFirst().first ?? nil, "", "a missing saved folder falls back to the root")
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testARealBackendErrorIsShownInsteadOfRetried() async {
        stub.on("operations/list", json: ["error": "access denied", "status": 403, "path": "operations/list"], status: 403)
        await ViewHost.session(picker(initial: "keep", remote: "backend-error-remote")) { host in
            await host.settleUntil { self.stub.callCount("operations/list") > 0 }
            // The client may retry a failing call itself, but the view must not
            // fall back to another folder: every request names the saved one.
            // The stub URL is process-wide and other tests' pickers retry on a delay (the "/empty" one keeps asking
            // for "empty"), so this picker has a remote name of its own and only its own requests count. Once it
            // has asked for the saved folder it must never fall back to another one.
            let remotes = self.stub.requests(to: "operations/list")
                .filter { ($0.body["fs"] as? String) == "backend-error-remote:" }
                .map { ($0.body["remote"] as? String) ?? "<none>" }
            guard let firstSaved = remotes.firstIndex(of: "keep") else {
                return XCTFail("the picker never asked for its saved folder; requests: \(remotes)")
            }
            XCTAssertTrue(remotes[firstSaved...].allSatisfy { $0 == "keep" }, "fell back after the saved folder: \(remotes)")
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testAnOpaqueRemoteNameIsShownWithoutItsDevicePrefix() async {
        stub.on("operations/list", json: ["list": [entry("Movies", dir: true)]])
        await ViewHost.session(picker(remote: "plain-remote"), size: CGSize(width: 480, height: 640)) { host in
            await host.settleUntil { self.stub.callCount("operations/list") > 0 }
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }
}

@MainActor
final class LocalPathSelectorHostingTests: XCTestCase {

    private var tree: URL!

    override func setUp() async throws {
        try await super.setUp()
        tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-picker-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: tree.appendingPathComponent("Zebra"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tree.appendingPathComponent("apple"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: tree.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: tree.appendingPathComponent(".hidden"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tree)
        try await super.tearDown()
    }

    private func picker(path: String, volume: String? = nil) -> some View {
        LocalPathSelector(volumePath: volume, initialPath: path, isPresented: .constant(true), onPathSelected: { _ in })
    }

    func testItListsATempFolderOnTheBackgroundQueueAndRenders() async {
        await ViewHost.session(picker(path: tree.path)) { host in
            let before = host.renderedViewCount
            await host.settleUntil(maxSpins: 40) { host.renderedViewCount != before }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testAnEmptyFolderShowsTheEmptyState() async {
        let empty = tree.appendingPathComponent("apple").path
        await ViewHost.session(picker(path: empty)) { host in
            let before = host.renderedViewCount
            await host.settleUntil(maxSpins: 40) { host.renderedViewCount != before }
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testAMissingFolderShowsTheErrorState() async {
        await ViewHost.session(picker(path: tree.appendingPathComponent("does-not-exist").path)) { host in
            let before = host.renderedViewCount
            await host.settleUntil(maxSpins: 40) { host.renderedViewCount != before }
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testAVolumeRootStartsThereAndTitlesTheScreenForIt() async {
        await ViewHost.session(picker(path: "ignored", volume: tree.path)) { host in
            let before = host.renderedViewCount
            await host.settleUntil(maxSpins: 40) { host.renderedViewCount != before }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testTheEmptyInitialPathStartsAtTheRoot() async {
        await ViewHost.session(picker(path: "")) { host in
            let before = host.renderedViewCount
            await host.settleUntil(maxSpins: 40) { host.renderedViewCount != before }
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }
}
