//
//  AppIntentsCatalogTests.swift
//  EnterSpaceTests
//
//  Hermetic coverage for the App Intents catalog:
//  - entity identifier round-trips (FolderEntity, GitBranchEntity) and
//    entity mapping (PinEntity, SettingEntity),
//  - parameter validation (rename names, share-link expiry, sync builder),
//  - the settings catalog's structural allowlist + secret pattern guard
//    (secrets can never be read or written from Shortcuts),
//  - pin intent round-trips against a mocked pin manager,
//  - file-operation intents against mocked file operations (no rclone,
//    no network, no Keychain),
//  - chaining: intents declare typed outputs (compile-time checked here).
//

import XCTest
import AppIntents
import UniformTypeIdentifiers
@testable import EnterSpace

/// The 26 SDK ships its own `AppIntents.FileEntity`; disambiguate to the
/// app's entity for the whole file.
private typealias FileEntity = EnterSpace.FileEntity

// MARK: - Mocks

@MainActor
private final class MockPinManager: OfflinePinIntentManaging {
    var pins: [OfflinePin] = []
    var lastPinError: String?
    var pinCalls: [(remote: String, path: String, wifiOnly: Bool)] = []
    var unpinCalls: [UUID] = []
    var syncCalls: [(pinId: UUID, manual: Bool)] = []
    var failNextPin = false

    func pin(remote: String, path: String, wifiOnly: Bool) -> OfflinePin? {
        pinCalls.append((remote, path, wifiOnly))
        if failNextPin {
            lastPinError = "mock pin failure"
            return nil
        }
        let pin = OfflinePin(remote: remote, path: path, wifiOnly: wifiOnly)
        pins.append(pin)
        return pin
    }

    func unpin(id: UUID) {
        unpinCalls.append(id)
        pins.removeAll { $0.id == id }
    }

    func syncNow(pinId: UUID, manual: Bool) async {
        syncCalls.append((pinId, manual))
        if let index = pins.firstIndex(where: { $0.id == pinId }) {
            pins[index].lastSyncStatus = .upToDate
            pins[index].fileCount = 3
            pins[index].lastSyncedDate = Date()
        }
    }
}

private final class MockFileOps: IntentFileOperating, @unchecked Sendable {
    var readyCalls = 0
    var copies: [(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String)] = []
    var moves: [(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String)] = []
    var deletes: [(remote: String, path: String)] = []
    var mkdirs: [(remote: String, path: String)] = []
    var uploads: [(remote: String, destinationPath: String)] = []
    var links: [(remote: String, path: String, expire: String?)] = []
    var writes: [(remote: String, path: String, text: String)] = []

    func ensureReady() async throws { readyCalls += 1 }
    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        copies.append((srcRemote, srcPath, dstRemote, dstPath))
    }
    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {
        moves.append((srcRemote, srcPath, dstRemote, dstPath))
    }
    func deleteFile(remote: String, path: String) async throws {
        deletes.append((remote, path))
    }
    func mkdir(remote: String, path: String) async throws {
        mkdirs.append((remote, path))
    }
    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws {
        uploads.append((remote, destinationPath))
    }
    func download(remote: String, path: String, to destination: URL) async throws {
        try Data("downloaded".utf8).write(to: destination)
    }
    func publicLink(remote: String, path: String, expire: String?) async throws -> String {
        links.append((remote, path, expire))
        return "https://example.com/share/abc"
    }
    func writeText(remote: String, path: String, text: String) async throws {
        writes.append((remote, path, text))
    }
    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) {
        (42, 1_234_567)
    }
    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? {
        (99, nil, false)
    }
}

// MARK: - Tests

@MainActor
final class AppIntentsCatalogTests: XCTestCase {

    private var mockPins: MockPinManager!
    private var mockOps: MockFileOps!
    private var savedPinManager: (any OfflinePinIntentManaging)!
    private var savedFileOps: (any IntentFileOperating)!

    override func setUp() async throws {
        try await super.setUp()
        mockPins = MockPinManager()
        mockOps = MockFileOps()
        savedPinManager = IntentServices.pinManager
        savedFileOps = IntentServices.fileOps
        IntentServices.pinManager = mockPins
        IntentServices.fileOps = mockOps
    }

    override func tearDown() async throws {
        IntentServices.pinManager = savedPinManager
        IntentServices.fileOps = savedFileOps
        try await super.tearDown()
    }

    private func makeFile(remote: String = "Drive", path: String = "Docs/report.pdf") -> FileEntity {
        FileEntity(
            id: SpotlightIndexManager.identifier(remote: remote, path: path),
            name: (path as NSString).lastPathComponent,
            remote: remote,
            remoteDisplayName: remote,
            path: path,
            size: 123,
            modificationDate: nil,
            isLocallyIndexed: false
        )
    }

    // MARK: Entity identifier round-trips

    func testFolderEntityIdentifierRoundTrip() {
        let folder = FolderEntity(remote: "Drive", path: "/Photos/2026/")
        XCTAssertEqual(folder.path, "Photos/2026", "paths normalize to no leading/trailing slash")
        XCTAssertEqual(folder.name, "2026")
        let parsed = FolderEntity.parseIdentifier(folder.id)
        XCTAssertEqual(parsed?.remote, "Drive")
        XCTAssertEqual(parsed?.path, "Photos/2026")
        XCTAssertNil(FolderEntity.parseIdentifier("esfile|Drive|x"), "wrong prefix rejected")
        XCTAssertNil(FolderEntity.parseIdentifier("esfolder||x"), "empty remote rejected")
    }

    func testFolderEntityRootRoundTrip() {
        let root = FolderEntity(remote: "Box", path: "")
        XCTAssertEqual(root.path, "")
        XCTAssertEqual(root.name, "Box", "root folder takes the remote's name")
        let parsed = FolderEntity.parseIdentifier(root.id)
        XCTAssertEqual(parsed?.remote, "Box")
        XCTAssertEqual(parsed?.path, "")
    }

    func testFolderEntityFromLiteral() {
        let sources = [
            SpotlightSource(name: "dev123.Drive", displayName: "Drive", type: "drive", localPath: nil),
            SpotlightSource(name: "Box", displayName: "Box", type: "box", localPath: nil)
        ]
        let byDisplay = FolderEntity.fromLiteral("Drive:Documents/Reports", sources: sources)
        XCTAssertEqual(byDisplay?.remote, "dev123.Drive", "display name resolves to the real remote name")
        XCTAssertEqual(byDisplay?.path, "Documents/Reports")

        let byName = FolderEntity.fromLiteral("Box:", sources: sources)
        XCTAssertEqual(byName?.remote, "Box")
        XCTAssertEqual(byName?.path, "")

        XCTAssertNil(FolderEntity.fromLiteral("NoSuch:foo", sources: sources))
        XCTAssertNil(FolderEntity.fromLiteral("plain string", sources: sources))
    }

    func testGitBranchEntityIdentifierRoundTrip() {
        let entity = GitBranchEntity(repoPath: "/Users/me/repo", name: "feature/x")
        let parsed = GitBranchEntity.parse(entity.id)
        XCTAssertEqual(parsed?.repoPath, "/Users/me/repo")
        XCTAssertEqual(parsed?.branch, "feature/x")
        XCTAssertNil(GitBranchEntity.parse("no-separator"))
    }

    // MARK: Entity queries

    func testPinEntityQueryReflectsMockManager() async throws {
        let pin = mockPins.pin(remote: "Drive", path: "Photos", wifiOnly: true)!
        let query = PinEntityQuery()

        let byId = try await query.entities(for: [pin.id])
        XCTAssertEqual(byId.count, 1)
        XCTAssertEqual(byId.first?.remote, "Drive")
        XCTAssertEqual(byId.first?.path, "Photos")

        let byString = try await query.entities(matching: "photo")
        XCTAssertEqual(byString.count, 1)

        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested.map(\.id), [pin.id])

        let missing = try await query.entities(for: [UUID()])
        XCTAssertTrue(missing.isEmpty)
    }

    func testSettingEntityQueryResolvesCatalog() async throws {
        let query = SettingEntityQuery()
        let all = try await query.suggestedEntities()
        XCTAssertEqual(all.count, EnterSpaceSettingsCatalog.all.count)

        let spotlight = try await query.entities(matching: "Spotlight")
        XCTAssertTrue(spotlight.contains { $0.id == "spotlight.indexingEnabled" })

        let byId = try await query.entities(for: ["offline.syncPaused"])
        XCTAssertEqual(byId.count, 1)
        XCTAssertEqual(byId.first?.displayName, "Offline Files: Pause Sync")
    }

    func testKnownFoldersIncludesPinsAndRemoteRoots() async throws {
        _ = mockPins.pin(remote: "Crypt1", path: "Vault/Inner", wifiOnly: true)
        let sources = [
            SpotlightSource(name: "Drive", displayName: "Drive", type: "drive", localPath: nil),
            SpotlightSource(name: "Hidden", displayName: "Hidden", type: "drive", localPath: nil, isPrivate: true)
        ]
        let folders = FolderEntityQuery.knownFolders(sources: sources)
        XCTAssertTrue(folders.contains { $0.id == FolderEntity.identifier(remote: "Drive", path: "") })
        XCTAssertTrue(folders.contains { $0.id == FolderEntity.identifier(remote: "Crypt1", path: "Vault/Inner") })
        XCTAssertFalse(
            folders.contains { $0.remote == "Hidden" },
            "private sources are not volunteered as suggestions")
    }

    // MARK: Settings catalog — secret blocking

    func testCatalogContainsNoSecretLookingKeys() {
        for definition in EnterSpaceSettingsCatalog.all {
            XCTAssertFalse(
                EnterSpaceSettingsCatalog.isSecretKey(definition.id),
                "catalog key \(definition.id) matches a secret pattern — settings catalog must never expose credential material")
        }
    }

    func testSecretPatternGuardCatchesCredentialKeys() {
        for bad in [
            "rclone.configPassword", "remote.oauthToken", "app.sharedSecret",
            "ssh.privateKey", "crypt.passphrase", "store.kekVersion",
            "auth.something", "apiCredentials"
        ] {
            XCTAssertTrue(EnterSpaceSettingsCatalog.isSecretKey(bad), "\(bad) should be blocked")
        }
    }

    func testGetSettingRefusesNonCatalogAndSecretKeys() async {
        let intent = GetSettingIntent()
        var entity = SettingEntity(from: EnterSpaceSettingsCatalog.all[0])
        entity.id = "rclone.configPassword" // forged identifier
        intent.setting = entity
        do {
            _ = try await intent.perform()
            XCTFail("forged secret key must not be readable")
        } catch { /* expected */ }
    }

    func testSetSettingRefusesNonCatalogKeys() async {
        let intent = SetSettingIntent()
        var entity = SettingEntity(from: EnterSpaceSettingsCatalog.all[0])
        entity.id = "totally.unknown"
        intent.setting = entity
        intent.value = "true"
        do {
            _ = try await intent.perform()
            XCTFail("unknown setting key must not be writable")
        } catch { /* expected */ }
    }

    func testNormalizeValidatesBooleans() throws {
        let definition = EnterSpaceSettingsCatalog.all[0]
        XCTAssertEqual(try EnterSpaceSettingsCatalog.normalize("YES", for: definition), .boolean(true))
        XCTAssertEqual(try EnterSpaceSettingsCatalog.normalize("0", for: definition), .boolean(false))
        XCTAssertEqual(try EnterSpaceSettingsCatalog.normalize(" on ", for: definition), .boolean(true))
        XCTAssertThrowsError(try EnterSpaceSettingsCatalog.normalize("maybe", for: definition))
    }

    // MARK: Pin intents round-trip (mocked manager)

    func testPinOfflineIntentRoundTrip() async throws {
        let intent = PinOfflineIntent()
        intent.folder = FolderEntity(remote: "Drive", path: "Photos/2026")
        intent.wifiOnly = false
        _ = try await intent.perform()

        XCTAssertEqual(mockPins.pinCalls.count, 1)
        XCTAssertEqual(mockPins.pinCalls.first?.remote, "Drive")
        XCTAssertEqual(mockPins.pinCalls.first?.path, "Photos/2026")
        XCTAssertEqual(mockPins.pinCalls.first?.wifiOnly, false)
        XCTAssertEqual(mockPins.pins.count, 1)
    }

    func testPinOfflineIntentSurfacesFailure() async {
        mockPins.failNextPin = true
        let intent = PinOfflineIntent()
        intent.folder = FolderEntity(remote: "Drive", path: "x")
        do {
            _ = try await intent.perform()
            XCTFail("pin failure must throw")
        } catch { /* expected */ }
    }

    func testUnpinOfflineIntentRoundTrip() async throws {
        let pin = mockPins.pin(remote: "Drive", path: "Photos", wifiOnly: true)!
        let intent = UnpinOfflineIntent()
        intent.pin = PinEntity(pin: pin)
        _ = try await intent.perform()
        XCTAssertEqual(mockPins.unpinCalls, [pin.id])
        XCTAssertTrue(mockPins.pins.isEmpty)
    }

    func testUnpinOfflineIntentRejectsStalePin() async {
        let intent = UnpinOfflineIntent()
        intent.pin = PinEntity(pin: OfflinePin(remote: "Drive", path: "gone"))
        do {
            _ = try await intent.perform()
            XCTFail("stale pin must throw")
        } catch { /* expected */ }
    }

    func testSyncPinNowIntentRoundTrip() async throws {
        let pin = mockPins.pin(remote: "Drive", path: "Photos", wifiOnly: true)!
        let intent = SyncPinNowIntent()
        intent.pin = PinEntity(pin: pin)
        _ = try await intent.perform()

        XCTAssertEqual(mockOps.readyCalls, 1, "sync ensures the backend is up first")
        XCTAssertEqual(mockPins.syncCalls.count, 1)
        XCTAssertEqual(mockPins.syncCalls.first?.pinId, pin.id)
        XCTAssertEqual(mockPins.syncCalls.first?.manual, true, "intent syncs are manual (run even on cellular)")
    }

    // MARK: File operation intents (mocked ops)

    func testCopyFileIntentRoutesThroughFileOps() async throws {
        let intent = CopyFileIntent()
        intent.file = makeFile(remote: "Drive", path: "Docs/report.pdf")
        intent.destination = FolderEntity(remote: "Box", path: "Backups")
        _ = try await intent.perform()

        XCTAssertEqual(mockOps.readyCalls, 1)
        XCTAssertEqual(mockOps.copies.count, 1)
        XCTAssertEqual(mockOps.copies.first?.srcRemote, "Drive")
        XCTAssertEqual(mockOps.copies.first?.srcPath, "Docs/report.pdf")
        XCTAssertEqual(mockOps.copies.first?.dstRemote, "Box")
        XCTAssertEqual(mockOps.copies.first?.dstPath, "Backups/report.pdf")
    }

    func testMoveFileIntentToRootKeepsBareName() async throws {
        let intent = MoveFileIntent()
        intent.file = makeFile(remote: "Drive", path: "Docs/report.pdf")
        intent.destination = FolderEntity(remote: "Drive", path: "")
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.moves.first?.dstPath, "report.pdf")
    }

    func testRenameFileIntentValidatesAndRenamesInPlace() async throws {
        let intent = RenameFileIntent()
        intent.file = makeFile(remote: "Drive", path: "Docs/report.pdf")
        intent.newName = "final.pdf"
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.moves.count, 1)
        XCTAssertEqual(mockOps.moves.first?.srcPath, "Docs/report.pdf")
        XCTAssertEqual(mockOps.moves.first?.dstPath, "Docs/final.pdf")
        XCTAssertEqual(mockOps.moves.first?.dstRemote, "Drive")

        let bad = RenameFileIntent()
        bad.file = makeFile()
        bad.newName = "a/b"
        do {
            _ = try await bad.perform()
            XCTFail("slash in name must be rejected")
        } catch { /* expected */ }
        XCTAssertEqual(mockOps.moves.count, 1, "no operation after validation failure")
    }

    func testDeleteFileIntentDeletesWithoutConfirmation() async throws {
        let intent = DeleteFileIntent()
        intent.file = makeFile(remote: "Drive", path: "old.txt")
        intent.confirm = false
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.deletes.count, 1)
        XCTAssertEqual(mockOps.deletes.first?.path, "old.txt")
    }

    func testCreateFolderIntentBuildsPath() async throws {
        let intent = CreateFolderIntent()
        intent.parent = FolderEntity(remote: "Drive", path: "Projects")
        intent.name = "New Idea"
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.mkdirs.first?.remote, "Drive")
        XCTAssertEqual(mockOps.mkdirs.first?.path, "Projects/New Idea")
    }

    func testUploadFileIntentUsesProvidedName() async throws {
        let intent = UploadFileIntent()
        intent.source = IntentFile(data: Data("hello".utf8), filename: "note.txt", type: .plainText)
        intent.destination = FolderEntity(remote: "Box", path: "Inbox")
        intent.fileName = "renamed.txt"
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.uploads.first?.remote, "Box")
        XCTAssertEqual(mockOps.uploads.first?.destinationPath, "Inbox/renamed.txt")
    }

    func testShareLinkIntentValidatesExpiry() async throws {
        let bad = ShareLinkIntent()
        bad.file = makeFile()
        bad.expiration = "tomorrow"
        do {
            _ = try await bad.perform()
            XCTFail("invalid expiry must be rejected")
        } catch { /* expected */ }
        XCTAssertTrue(mockOps.links.isEmpty)

        let good = ShareLinkIntent()
        good.file = makeFile(remote: "Drive", path: "pub/file.zip")
        good.expiration = "1d"
        _ = try await good.perform()
        XCTAssertEqual(mockOps.links.count, 1)
        XCTAssertEqual(mockOps.links.first?.expire, "1d")
        XCTAssertEqual(mockOps.links.first?.path, "pub/file.zip")
    }

    func testWriteFileContentIntentWritesText() async throws {
        let source = SpotlightSource(name: "Drive", displayName: "Drive", type: "drive", localPath: nil)
        let intent = WriteFileContentIntent()
        intent.remote = RemoteEntity(source: source)
        intent.path = "/notes/todo.md"
        intent.content = "- ship intents"
        _ = try await intent.perform()
        XCTAssertEqual(mockOps.writes.count, 1)
        XCTAssertEqual(mockOps.writes.first?.path, "notes/todo.md", "leading slash normalized away")
        XCTAssertEqual(mockOps.writes.first?.text, "- ship intents")
    }

    // MARK: Scheduled sync builder

    func testScheduledSyncBuilderBuildsAppIntentTriggeredSync() throws {
        let sync = try ScheduledSyncIntentBuilder.makeSync(
            name: "  Nightly Backup  ",
            type: .copy,
            sourceRemote: "Drive",
            sourcePath: "/Documents/",
            destinationRemote: "Box",
            destinationPath: "Backups/Documents"
        )
        XCTAssertEqual(sync.name, "Nightly Backup")
        XCTAssertEqual(sync.sourceRemote, "Drive")
        XCTAssertEqual(sync.sourcePath, "Documents")
        XCTAssertEqual(sync.destinationRemote, "Box")
        XCTAssertEqual(sync.destinationPath, "Backups/Documents")
        XCTAssertEqual(sync.syncType, .copy)
        XCTAssertEqual(sync.triggers, [.appIntent])
        XCTAssertTrue(sync.isEnabled)
    }

    func testScheduledSyncBuilderRejectsBadInput() {
        XCTAssertThrowsError(try ScheduledSyncIntentBuilder.makeSync(
            name: "   ", type: .sync,
            sourceRemote: "A", sourcePath: "x",
            destinationRemote: "B", destinationPath: "y"))
        XCTAssertThrowsError(try ScheduledSyncIntentBuilder.makeSync(
            name: "Same", type: .sync,
            sourceRemote: "A", sourcePath: "/x/",
            destinationRemote: "A", destinationPath: "x"),
            "identical source and destination must be rejected")
    }

    func testSyncTypeAppEnumMapsToModel() {
        XCTAssertEqual(SyncTypeAppEnum.copy.modelType, .copy)
        XCTAssertEqual(SyncTypeAppEnum.sync.modelType, .sync)
        XCTAssertEqual(SyncTypeAppEnum.move.modelType, .move)
        XCTAssertEqual(SyncTypeAppEnum.bisync.modelType, .bisync)
    }

    // MARK: Cold-source picker population
    //
    // Regression coverage for the empty-picker bug: App Intent entity queries
    // can run in a freshly-launched background process where the in-app
    // singletons aren't warm. These verify the queries read the user's REAL
    // data straight from persisted storage, independent of any deferred
    // in-app load Task. (The on-device Shortcuts pickers are ultimately
    // verified by the user; this asserts the data path each picker drives.)

    /// Seeds the App Group store the way an earlier app run would have, then
    /// removes it again so other tests see a clean store.
    private func withSeededScheduledSyncs(
        _ syncs: [ScheduledSync], _ body: () async throws -> Void
    ) async throws {
        let key = ScheduledSyncManager.storageKey
        let previous = UserDefaults.appGroup.data(forKey: key)
        defer {
            if let previous { UserDefaults.appGroup.set(previous, forKey: key) }
            else { UserDefaults.appGroup.removeObject(forKey: key) }
        }
        let encoded = try! JSONEncoder().encode(syncs)
        UserDefaults.appGroup.set(encoded, forKey: key)
        try await body()
    }

    private func makeSync(name: String, enabled: Bool = true) -> ScheduledSync {
        var sync = try! ScheduledSyncIntentBuilder.makeSync(
            name: name, type: .copy,
            sourceRemote: "Drive", sourcePath: "A",
            destinationRemote: "Box", destinationPath: "B")
        sync.isEnabled = enabled
        return sync
    }

    func testScheduledSyncLoadFromStorageIsColdSafe() async throws {
        let a = makeSync(name: "Nightly")
        let b = makeSync(name: "Weekly", enabled: false)
        try await withSeededScheduledSyncs([a, b]) {
            // Reads the persisted bytes directly — no manager load Task required.
            let loaded = ScheduledSyncManager.loadFromStorage()
            XCTAssertEqual(Set(loaded.map(\.id)), Set([a.id, b.id]),
                           "cold read returns the user's real persisted syncs")
        }
    }

    func testScheduledSyncQueryPopulatesFromSeededStore() async throws {
        let enabled = makeSync(name: "Nightly Backup")
        let disabled = makeSync(name: "Archive", enabled: false)
        try await withSeededScheduledSyncs([enabled, disabled]) {
            let query = ScheduledSyncQuery()

            // suggestedEntities drives the picker: only enabled syncs, and
            // it must NOT be empty given a warm store.
            let suggested = try await query.suggestedEntities()
            XCTAssertTrue(suggested.contains { $0.id == enabled.id },
                          "enabled sync appears in the Shortcuts picker")
            XCTAssertFalse(suggested.contains { $0.id == disabled.id },
                           "disabled syncs are not suggested")

            // entities(for:) must round-trip the stable id back to the entity.
            let resolved = try await query.entities(for: [enabled.id])
            XCTAssertEqual(resolved.map(\.id), [enabled.id])
            XCTAssertEqual(resolved.first?.name, "Nightly Backup")

            // entities(matching:) backs by-name search in the picker.
            let matched = try await query.entities(matching: "nightly")
            XCTAssertTrue(matched.contains { $0.id == enabled.id })
        }
    }

    func testScheduledSyncEntityIdRoundTrips() {
        let sync = makeSync(name: "Round Trip")
        let entity = ScheduledSyncEntity(sync: sync)
        XCTAssertEqual(entity.id, sync.id, "entity id == model id so entities(for:) resolves")
        XCTAssertEqual(entity.name, "Round Trip")
    }

    // MARK: Chaining — typed outputs (compile-time assertions)

    /// These helpers don't run; they exist so the build FAILS if an intent
    /// stops returning the entity type later intents consume.
    private func _chainSearchToCopy(_ r: SearchFilesIntent) async throws {
        let result: any IntentResult & ReturnsValue<[FileEntity]> & ProvidesDialog = try await r.perform()
        _ = result
    }

    private func _chainCopyOutput(_ r: CopyFileIntent) async throws {
        let result: any IntentResult & ReturnsValue<FileEntity> & ProvidesDialog = try await r.perform()
        _ = result
    }

    private func _chainPinOutput(_ r: PinOfflineIntent) async throws {
        let result: any IntentResult & ReturnsValue<PinEntity> & ProvidesDialog = try await r.perform()
        _ = result
    }

    private func _chainDownloadOutput(_ r: DownloadFileIntent) async throws {
        let result: any IntentResult & ReturnsValue<IntentFile> & ProvidesDialog = try await r.perform()
        _ = result
    }

    private func _chainGetFileOutput(_ r: GetFileIntent) async throws {
        let result: any IntentResult & ReturnsValue<FileEntity> & ProvidesDialog = try await r.perform()
        _ = result
    }

    func testChainingSignaturesCompile() {
        // The real assertions are the helpers above compiling; this test
        // exists so the section shows up in results.
        XCTAssertTrue(true)
    }

    // MARK: Doppel / Space summary entities

    func testDoppelSummaryEntityAggregatesGroups() {
        func file(_ name: String, size: Int64) -> DoppelFile {
            DoppelFile(path: "p/\(name)", name: name, size: size, modTime: nil,
                       extension: "jpg", mediaType: .image, keep: false)
        }
        let groups = [
            DoppelGroup(hash: "h1", hashType: "md5", size: 100,
                        members: [file("a.jpg", size: 100), file("b.jpg", size: 100), file("c.jpg", size: 100)],
                        matchType: .exact),
            DoppelGroup(hash: "h2", hashType: "md5", size: 50,
                        members: [file("d.jpg", size: 50), file("e.jpg", size: 50)],
                        matchType: .exact)
        ]
        let summary = DoppelSummaryEntity(remote: "Drive", path: "Photos", displayName: "Drive", groups: groups)
        XCTAssertEqual(summary.groupCount, 2)
        XCTAssertEqual(summary.duplicateFileCount, 3, "members beyond the first in each group")
        XCTAssertEqual(summary.wastedBytes, Int(groups[0].wastedBytes + groups[1].wastedBytes))
        XCTAssertTrue(summary.location.contains("Photos"))
    }

    func testSpaceReportEntityFormatsTotals() {
        let report = SpaceReportEntity(
            remote: "Drive", path: "", displayName: "Drive",
            fileCount: 10, totalBytes: 2048)
        XCTAssertEqual(report.location, "Drive")
        XCTAssertEqual(report.fileCount, 10)
        XCTAssertEqual(report.totalBytes, 2048)
        XCTAssertFalse(report.formattedSize.isEmpty)
    }
}
