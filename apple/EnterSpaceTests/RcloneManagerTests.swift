//
//  RcloneManagerTests.swift
//  EnterSpaceTests
//
//  `RcloneManager`'s read side against the hermetic harness's RC: loading
//  remotes and providers, remote config reads, obscuring, link-sharing
//  capability, public links and file loading. Never `setupServer()` (that
//  starts the production RC server) and never anything that persists through
//  `Rclone.updateConfig` (the keychain master and iCloud KVS) — those are
//  the write side and are out of reach of a hermetic test.
//

import XCTest
@testable import EnterSpace

@MainActor
final class RcloneManagerTests: XCTestCase {

    private var harness: HermeticRclone { HermeticRclone.shared }
    private var stores: TestSharedStores!
    private var manager: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        try harness.requireRC()
        harness.reloadConfig()
        Rclone.qaRcUrlOverride = harness.rcURL
        stores = TestSharedStores()
        manager = RcloneManager()
    }

    override func tearDown() async throws {
        manager = nil
        stores?.uninstall()
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    /// Wait for published state that a fire-and-forget RC call fills in.
    private func eventually(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    // MARK: - Loading

    func testLoadRemotesPublishesTheConfiguredRemotesAndLeavesTheSelectionAlone() async {
        SharedData.enabledRemotes = ["qa_local", "gone_remote"]
        manager.loadRemotes()
        let loaded = await eventually { self.manager.hasAttemptedRemotesLoad }
        XCTAssertTrue(loaded)
        // A serve's hidden combine remote (".enter-space-serve-…") may linger in the
        // process-wide harness config from ServeManager tests that ran earlier.
        let visibleNames = Set(manager.remotes.compactMap(\.name).filter { !$0.hasPrefix(".enter-space-serve-") })
        XCTAssertEqual(visibleNames, ["qa_exact", "qa_local", "qa_other", "qa_s3"])
        XCTAssertEqual(manager.remotes.first { $0.name == "qa_local" }?.type, "alias")
        XCTAssertEqual(manager.remotes.first { $0.name == "qa_local" }?.underlyingTarget, harness.localDir.path)
        XCTAssertEqual(SharedData.enabledRemotes, ["qa_local", "gone_remote"],
                       "a test host never rewrites the user's enabled selection")
    }

    func testLoadRemotesGivesUpAfterRetriesWhenTheServerIsDown() async throws {
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        manager.loadRemotes(retryCount: 3)
        let attempted = await eventually { self.manager.hasAttemptedRemotesLoad }
        XCTAssertTrue(attempted, "out of retries still counts as attempted, so banners stop waiting")
        XCTAssertTrue(manager.remotes.isEmpty)
    }

    func testLoadProvidersSplitsAddableFromEditOnly() async {
        manager.loadProviders()
        let loaded = await eventually { !self.manager.allProviders.isEmpty }
        XCTAssertTrue(loaded)
        // The Add list is the full list minus the excluded types, in order.
        XCTAssertEqual(manager.providers.map(\.prefix),
                       manager.allProviders.filter { !Provider.isExcludedProviderType($0.prefix) }.map(\.prefix))
        XCTAssertFalse(manager.providers.contains { Provider.isExcludedProviderType($0.prefix) })
        XCTAssertTrue(manager.providers.contains { $0.prefix == "s3" })
    }

    // MARK: - Display filtering

    func testDisplayRemotesHideInternalHiddenAndBookmarkAliasRemotes() throws {
        var visible = Remote(type: "s3"); visible.name = "Visible"
        var hidden = Remote(type: "s3"); hidden.name = "Hidden"
        var serve = Remote(type: "combine"); serve.name = ".enter-space-serve-123"
        var flash = Remote(type: "alias"); flash.name = "x.flash-previewer"
        var bookmark = Remote(type: "alias"); bookmark.name = "MyBookmark"
        var foreign = Remote(type: "alias"); foreign.name = "__device_00000000-0000-0000-0000-000000000000__Folder"
        let unnamed = Remote(type: "s3")
        manager.remotes = [visible, hidden, serve, flash, bookmark, foreign, unnamed]
        SharedData.hiddenRemoteNames = ["Hidden"]
        stores.kvs.set(try JSONEncoder().encode(["MyBookmark"]), forKey: "enter-space-bookmark-aliases")

        let shown = manager.displayRemotes.map { $0.name ?? "<unnamed>" }
        XCTAssertEqual(shown, ["Visible", "<unnamed>"])
        let all = manager.allDisplayRemotes.map { $0.name ?? "<unnamed>" }
        XCTAssertEqual(all, ["Visible", "Hidden", foreign.name!, "<unnamed>"],
                       "developer views keep hidden and device remotes, never internal ones")
    }

    // MARK: - Config reads

    func testGetRemoteConfigAndObscure() async throws {
        let config = try await manager.getRemoteConfig(name: "qa_local")
        XCTAssertEqual(config["type"], "alias")
        XCTAssertEqual(config["remote"], harness.localDir.path)
        let missing = try await manager.getRemoteConfig(name: "qa_absent")
        XCTAssertTrue(missing.isEmpty, "an unknown remote reads as an empty section")

        let obscured = try await manager.obscureString("hunter2")
        XCTAssertFalse(obscured.isEmpty)
        XCTAssertNotEqual(obscured, "hunter2")
        XCTAssertEqual(RcloneObscure.reveal(obscured), "hunter2", "rclone's own obscure round-trips")
    }

    func testCheckForInstallOrUpdateRecordsTheVersionAndBinary() {
        manager.checkForInstallOrUpdate()
        let recorded = stores.defaults.string(forKey: "lastAppVersion")
        XCTAssertNotNil(recorded)
        XCTAssertNotEqual(stores.defaults.double(forKey: "lastAppBinaryModDate"), 0)
    }

    // MARK: - Link sharing

    func testStaticLinkSharingTableAndCache() {
        var b2 = Remote(type: "B2"); b2.name = "Backups"
        var local = Remote(type: "alias"); local.name = "Folder"
        manager.remotes = [b2, local]
        XCTAssertTrue(manager.supportsLinkSharing(remoteName: "Backups"), "case-insensitive type match")
        XCTAssertFalse(manager.supportsLinkSharing(remoteName: "Folder"))
        XCTAssertFalse(manager.supportsLinkSharing(remoteName: "Unknown"))
        manager.remotes = []
        XCTAssertTrue(manager.supportsLinkSharing(remoteName: "Backups"), "answered from the cache")
        manager.clearLinkSharingCache()
        XCTAssertFalse(manager.supportsLinkSharing(remoteName: "Backups"))
    }

    func testLinkSharingAnswersFromTheStaticTableWhenTheBackendCannotBeAsked() async {
        // `getBackendFeatures` asks rclone's `backend/features`, which is not an
        // rclone RC method (and would look for a `LinkSharing` key where rclone's
        // flag is `PublicLink`), so EVERY remote ends in the static-table
        // fallback today. Pinned as-is; see the report on the unfinished
        // "ask the backend" half.
        let info = try? await harness.rc("operations/fsinfo", ["fs": "qa_exact:"])
        XCTAssertEqual((info?["Features"] as? [String: Any])?["PublicLink"] as? Bool, false,
                       "the backend itself has no public links…")
        var claimed = Remote(type: "s3"); claimed.name = "qa_exact"
        manager.remotes = [claimed]
        let answer = await manager.supportsLinkSharingAsync(remoteName: "qa_exact")
        XCTAssertTrue(answer, "…but the table says S3 has them, and the table is what answers")
        manager.remotes = []
        let cached = await manager.supportsLinkSharingAsync(remoteName: "qa_exact")
        XCTAssertTrue(cached, "the answer is cached per remote name")
    }

    func testLinkSharingFallsBackToTheTableForAnUnreachableBackend() async {
        var b2 = Remote(type: "b2"); b2.name = "qa_not_configured"
        manager.remotes = [b2]
        let answer = await manager.supportsLinkSharingAsync(remoteName: "qa_not_configured")
        XCTAssertTrue(answer)
    }

    func testPublicLinkOnABackendWithoutOneFails() async {
        do {
            _ = try await manager.generatePublicLink(remote: "qa_local", path: "/x.txt", expire: "1d", unlink: true)
            XCTFail("a local folder has no public links")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: - Files

    func testLoadFilesForARemoteAndForALocalFolder() async throws {
        let folder = harness.uniqueFolder(name)
        try harness.writeLocal("\(folder)/b.txt", "b")
        try harness.writeLocal("\(folder)/A.txt", "a")
        let remoteError = await withCheckedContinuation { cont in
            manager.loadFiles(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) { cont.resume(returning: $0) }
        }
        XCTAssertNil(remoteError)
        let filled = await eventually { self.manager.files["qa_local:/\(folder)"]?.count == 2 }
        XCTAssertTrue(filled)
        XCTAssertEqual(manager.files["qa_local:/\(folder)"]?.map(\.name), ["A.txt", "b.txt"], "sorted case-insensitively")

        let localDir = harness.localDir.appendingPathComponent(folder)
        let localError = await withCheckedContinuation { cont in
            manager.loadFiles(remote: nil, path: localDir) { cont.resume(returning: $0) }
        }
        XCTAssertNil(localError)
        let localFilled = await eventually { self.manager.files[localDir.path]?.count == 2 }
        XCTAssertTrue(localFilled)

        let missingError = await withCheckedContinuation { cont in
            manager.loadFiles(remote: nil, path: localDir.appendingPathComponent("nope")) { cont.resume(returning: $0) }
        }
        XCTAssertNotNil(missingError)
    }

    func testSearchFilesRecursiveDeliversOnMain() async throws {
        let folder = harness.uniqueFolder(name)
        try harness.writeLocal("\(folder)/deep/er/target-file.txt", "t")
        let (error, files) = await withCheckedContinuation { cont in
            manager.searchFilesRecursive(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)"), searchText: "TARGET") {
                XCTAssertTrue(Thread.isMainThread)
                cont.resume(returning: ($0, $1))
            }
        }
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.name), ["target-file.txt"])
    }
}

// MARK: - The write side, inside a config sandbox

/// `RcloneManager`'s remote create / edit / rename / delete flows end to end:
/// the harness's RC for the rclone half, and a `ConfigSandbox` (in-memory
/// keychain + KVS, temp working copies) for the persistence half.
@MainActor
final class RcloneManagerPersistenceTests: XCTestCase {

    private var harness: HermeticRclone { HermeticRclone.shared }
    private var box: ConfigSandbox!
    private var manager: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        try harness.requireRC()
        // Start from the pristine four-remote config: a serve's hidden
        // ".enter-space-serve-…" combine remote written to the temp conf by an
        // earlier test would otherwise be persisted along with these remotes.
        harness.resetConfigFile()
        box = try ConfigSandbox()
        Rclone.qaRcUrlOverride = harness.rcURL
        manager = RcloneManager()
    }

    override func tearDown() async throws {
        manager = nil
        Rclone.qaRcUrlOverride = nil
        box?.uninstall()
        harness.resetConfigFile()
        try await super.tearDown()
    }

    private var persisted: String { box.keychainConf ?? "" }
    private func names(_ text: String) -> [String] { Rclone.ConfigReconcile.sections(text).map(\.name).sorted() }

    func testCreateRemoteDirectPersistsTheNewRemoteBesideTheExistingOnes() async throws {
        try await manager.createRemoteDirect(name: "made", type: "alias", parameters: ["remote": "/tmp/made"])
        XCTAssertEqual(names(persisted), ["made", "qa_exact", "qa_local", "qa_other", "qa_s3"])
        XCTAssertTrue(persisted.filter { $0 != " " && $0 != "\"" }.contains("remote=/tmp/made"), persisted)
    }

    func testUpdateRemoteConfigDirectEditsOneRemote() async throws {
        try await manager.updateRemoteConfigDirect(name: "qa_other", parameters: ["description": "edited"])
        let section = Rclone.ConfigReconcile.sections(persisted).first { $0.name == "qa_other" }
        XCTAssertTrue(section?.body.filter { $0 != " " && $0 != "\"" }.contains("description=edited") == true, persisted)
        do {
            try await manager.updateRemoteConfigDirect(name: "qa_absent", parameters: ["x": "y"])
            XCTFail("an unknown remote cannot be edited")
        } catch {}
    }

    func testDeleteRemoteRemovesItEverywhereAndRecordsTheDeletion() async throws {
        try await manager.createRemoteDirect(name: "victim", type: "alias", parameters: ["remote": "/tmp/v"])
        _ = try await harness.rc("config/create", ["name": "victim", "type": "alias", "parameters": ["remote": "/tmp/v"]])
        var victim = Remote(type: "alias"); victim.name = "victim"
        let error = await withCheckedContinuation { cont in
            manager.deleteRemote(victim) { cont.resume(returning: $0) }
        }
        XCTAssertNil(error)
        XCTAssertFalse(names(persisted).contains("victim"))
        XCTAssertTrue(names(persisted).contains("qa_local"), "only the one remote goes")
        XCTAssertTrue(box.keychainTombstones?.contains("\"victim\"") == true, "the deletion is recorded, so no stale tier revives it")
    }

    func testDeleteRemoteWithoutANameFails() async {
        let error = await withCheckedContinuation { cont in
            manager.deleteRemote(Remote(type: "s3")) { cont.resume(returning: $0) }
        }
        XCTAssertNotNil(error)
    }

    func testRenameRewritesTheSectionAndEveryReferenceToIt() async throws {
        let start = """
        [NAS]
        type = alias
        remote = /tmp/nas

        [MyNAS]
        type = alias
        remote = /tmp/mynas

        [vault]
        type = alias
        remote = NAS:secret

        [both]
        type = union
        upstreams = MyNAS:a NAS:b

        """
        XCTAssertTrue(Rclone.getInstance().updateConfig(start, intent: .authored))
        SharedData.setFilesystemIntegrationMode(.both, for: "NAS")
        var nas = Remote(type: "alias"); nas.name = "NAS"
        var my = Remote(type: "alias"); my.name = "MyNAS"
        manager.remotes = [nas, my]

        try await manager.renameRemote(from: "NAS", to: " Home ")

        let sections = Dictionary(uniqueKeysWithValues: Rclone.ConfigReconcile.sections(persisted).map { ($0.name, $0.body) })
        XCTAssertEqual(Set(sections.keys), ["Home", "MyNAS", "vault", "both"])
        XCTAssertTrue(sections["vault"]?.contains("remote = Home:secret") == true, sections["vault"] ?? "")
        XCTAssertTrue(sections["both"]?.contains("upstreams = MyNAS:a Home:b") == true,
                      "only the renamed remote's references move, never a name that merely ends with it: \(sections["both"] ?? "")")
        XCTAssertTrue(sections["MyNAS"]?.contains("remote = /tmp/mynas") == true)
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "Home"), .both, "Finder integration follows the rename")
        XCTAssertNotNil(box.read(box.workingCopy))
    }

    func testRenameRefusesBadNames() async throws {
        XCTAssertTrue(Rclone.getInstance().updateConfig("[a]\ntype = local\n\n[b]\ntype = local\n", intent: .authored))
        var b = Remote(type: "local"); b.name = "b"
        manager.remotes = [b]
        for (from, to) in [("a", "  "), ("a", "b"), ("missing", "c")] {
            do {
                try await manager.renameRemote(from: from, to: to)
                XCTFail("\(from) → \(to) must be refused")
            } catch {}
        }
        XCTAssertEqual(names(persisted), ["a", "b"], "a refused rename changes nothing")
    }

    func testRenameWithNoStoredConfigFails() async {
        do {
            try await manager.renameRemote(from: "a", to: "b")
            XCTFail("nothing to rename")
        } catch {}
    }

    func testReloadConfigOnlyReloadsWhenSomethingChanged() {
        manager.reloadConfig()
        XCTAssertNil(box.keychainConf, "nothing synced anywhere: no write, no reload")
        box.kvs.set("[synced]\ntype = local\n", forKey: Rclone.kvsConfKey)
        box.kvs.set("3", forKey: Rclone.kvsConfGenKey)
        manager.reloadConfig()
        XCTAssertEqual(names(persisted), ["synced"])
        XCTAssertTrue(SharedData.shouldRefresh)
    }
}
