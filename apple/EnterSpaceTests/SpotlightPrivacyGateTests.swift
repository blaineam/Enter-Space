//
//  SpotlightPrivacyGateTests.swift
//  EnterSpaceTests
//
//  Tests for the engine-level Spotlight privacy gate
//  (SpotlightIndexPolicy.shouldIndex / shouldIndexSource):
//  - hidden content (dotfiles, hidden-dir ancestors, on-disk hidden flag)
//    is never indexed,
//  - encrypted remotes are default-OFF and require explicit per-remote
//    opt-in,
//  - private (hidden-list) remotes are never indexed,
//  - revoking an encrypted remote's opt-in purges its items,
//  - the one-shot privacy migration evicts pre-rule items.
//
//  The searchable index is mocked behind the SearchableIndexing protocol —
//  these tests NEVER touch the real on-device Spotlight index, and catalogs
//  are written to a per-test temp directory, never the app group.
//

import XCTest
import CoreSpotlight
@testable import EnterSpace

// MARK: - Mock index

/// In-memory stand-in for CSSearchableIndex. Records every operation and
/// resolves completions synchronously, so tests are deterministic, fast,
/// and never touch the real Spotlight index. Shared by all Spotlight test
/// suites in this module.
final class MockSearchableIndex: SearchableIndexing {
    var indexDelegate: CSSearchableIndexDelegate?

    private(set) var indexedItems: [CSSearchableItem] = []
    private(set) var deletedIdentifiers: [String] = []
    private(set) var deletedDomainIdentifiers: [String] = []
    private(set) var deleteAllCount = 0
    private(set) var lastClientState = Data()

    /// Items currently "in the index" (indexed minus deleted), by identifier.
    var liveItems: [CSSearchableItem] {
        indexedItems.filter { item in
            !deletedIdentifiers.contains(item.uniqueIdentifier)
                && !deletedDomainIdentifiers.contains(item.domainIdentifier ?? "")
        }
    }

    func item(withIdentifier id: String) -> CSSearchableItem? {
        indexedItems.last { $0.uniqueIdentifier == id }
    }

    func beginBatch() {}

    func indexSearchableItems(_ items: [CSSearchableItem], completionHandler: (@Sendable (Error?) -> Void)?) {
        indexedItems.append(contentsOf: items)
        completionHandler?(nil)
    }

    func endBatch(withClientState clientState: Data, completionHandler: (@Sendable (Error?) -> Void)?) {
        lastClientState = clientState
        completionHandler?(nil)
    }

    func deleteSearchableItems(withIdentifiers identifiers: [String], completionHandler: (@Sendable (Error?) -> Void)?) {
        deletedIdentifiers.append(contentsOf: identifiers)
        completionHandler?(nil)
    }

    func deleteSearchableItems(withDomainIdentifiers domainIdentifiers: [String], completionHandler: (@Sendable (Error?) -> Void)?) {
        deletedDomainIdentifiers.append(contentsOf: domainIdentifiers)
        completionHandler?(nil)
    }

    func deleteAllSearchableItems(completionHandler: (@Sendable (Error?) -> Void)?) {
        deleteAllCount += 1
        completionHandler?(nil)
    }

    func fetchLastClientState(completionHandler: @escaping @Sendable (Data?, Error?) -> Void) {
        completionHandler(lastClientState, nil)
    }
}

final class SpotlightPrivacyGateTests: XCTestCase {

    private var tempDir: URL!
    private var catalogDir: URL!

    // Private settings store — see SpotlightSettingsIsolation. This class
    // flips the master toggle off; on the shared App Group suite that was
    // visible to (and broke) SpotlightIndexingTests running in a parallel
    // process.
    private var settings: SpotlightSettingsIsolation!

    override func setUpWithError() throws {
        try super.setUpWithError()
        settings = SpotlightSettingsIsolation()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotlightPrivacyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Separate from tempDir: tempDir gets crawled and catalogs must not
        // show up as indexable files.
        catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotlightPrivacyCatalogs-\(UUID().uuidString)", isDirectory: true)

        // Known-clean baseline for every test.
        SpotlightSettings.indexingEnabled = true
        SpotlightSettings.disabledSources = []
        SpotlightSettings.enabledEncryptedSources = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try? FileManager.default.removeItem(at: catalogDir)
        settings.tearDown()
        settings = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private func plainSource(name: String = "PlainSource", localPath: String? = nil) -> SpotlightSource {
        SpotlightSource(name: name, displayName: name, type: "drive", localPath: localPath)
    }

    private func encryptedSource(name: String = "Vault", localPath: String? = nil) -> SpotlightSource {
        SpotlightSource(name: name, displayName: name, type: "crypt", localPath: localPath, isEncrypted: true)
    }

    private func writeTemp(_ relPath: String, _ contents: String = "x") throws -> URL {
        let url = tempDir.appendingPathComponent(relPath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Manager wired to a mock index and a temp catalog dir — fully
    /// hermetic, never touches the real Spotlight index or the app group.
    private func makeManager() -> (SpotlightIndexManager, MockSearchableIndex) {
        let mock = MockSearchableIndex()
        let manager = SpotlightIndexManager(
            indexName: "test-\(UUID().uuidString)",
            index: mock,
            catalogDirectory: catalogDir
        )
        return (manager, mock)
    }

    // MARK: - Hidden content (absolute, no toggle)

    func testDotfileIsNeverIndexed() {
        let source = plainSource()
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: ".env"))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "Documents/.DS_Store"))
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "Documents/notes.txt"))
        // Dots elsewhere in the name are fine.
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "archive.tar.gz"))
    }

    func testHiddenDirectoryAncestorBlocksIndexing() {
        let source = plainSource()
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: ".git/config"))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "project/.git/hooks/pre-commit"))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: ".config/deep/nested/file.txt"))
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "project/src/main.swift"))
    }

    func testOnDiskHiddenFlagBlocksIndexing() throws {
        // A file whose NAME is visible but whose hidden flag is set
        // (chflags hidden equivalent) must be rejected.
        let url = try writeTemp("flagged.txt")
        var values = URLResourceValues()
        values.isHidden = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)

        let source = plainSource(localPath: tempDir.path)
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(
            source: source, relativePath: "flagged.txt",
            localFileURL: url, localRootURL: tempDir))
    }

    func testOnDiskHiddenFlagOnAncestorDirectoryBlocksIndexing() throws {
        // Non-dot directory carrying the hidden flag: files inside it are
        // hidden content, recursively.
        let url = try writeTemp("Secret Stuff/inner.txt")
        var dirURL = tempDir.appendingPathComponent("Secret Stuff", isDirectory: true)
        var values = URLResourceValues()
        values.isHidden = true
        try dirURL.setResourceValues(values)

        let source = plainSource(localPath: tempDir.path)
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(
            source: source, relativePath: "Secret Stuff/inner.txt",
            localFileURL: url, localRootURL: tempDir))
    }

    func testLocalCrawlSkipsHiddenContent() async throws {
        _ = try writeTemp("visible.txt", "hello")
        _ = try writeTemp(".secret.txt", "dotfile")
        _ = try writeTemp(".hiddendir/inner.txt", "inside hidden dir")

        let (manager, mock) = makeManager()
        let source = plainSource(name: "UnitTestSource", localPath: tempDir.path)
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        let names = manager.catalogEntries().map(\.name)
        XCTAssertEqual(names, ["visible.txt"], "Hidden files must never reach the catalog")
        // Names-first crawls emit the visible file twice (names pass +
        // content upgrade) — what matters is that ONLY the visible file
        // ever reaches the index.
        XCTAssertEqual(
            Set(mock.indexedItems.compactMap { $0.attributeSet.displayName }),
            ["visible.txt"],
            "Hidden files must never reach the index"
        )
    }

    // MARK: - Encrypted remotes: default OFF, explicit opt-in

    func testEncryptedRemoteIsDefaultOff() {
        let source = encryptedSource()
        // Master toggle ON, source not in any disabled list — and still no.
        XCTAssertTrue(SpotlightSettings.indexingEnabled)
        XCTAssertTrue(SpotlightSettings.isSourceEnabled(source.name))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(source))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "photos/img.jpg"))
    }

    func testEncryptedRemoteOptInEnablesIndexing() {
        let source = encryptedSource()
        SpotlightSettings.setEncryptedSource(source.name, enabled: true)

        XCTAssertTrue(SpotlightIndexPolicy.shouldIndexSource(source))
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "photos/img.jpg"))
        // Hidden rules still apply even after opt-in.
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: ".hidden/img.jpg"))

        // Revoking the opt-in flips the gate back immediately.
        SpotlightSettings.setEncryptedSource(source.name, enabled: false)
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(source))
    }

    func testCrawlProducesNothingForNonOptedInEncryptedSource() async throws {
        _ = try writeTemp("doc.txt", "ciphertext-side content")

        let (manager, mock) = makeManager()
        let source = encryptedSource(name: "VaultNoOptIn", localPath: tempDir.path)
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        XCTAssertTrue(
            manager.catalogEntries().isEmpty,
            "Encrypted source without opt-in must produce no items — no names, no metadata"
        )
        XCTAssertTrue(mock.indexedItems.isEmpty, "Nothing may be sent to the index for a non-opted-in encrypted source")
    }

    func testTogglingEncryptedOptInOffPurgesItsItems() async throws {
        _ = try writeTemp("doc.txt", "indexable content")

        let (manager, mock) = makeManager()
        let source = encryptedSource(name: "VaultOptIn", localPath: tempDir.path)

        // Opted in: items flow.
        SpotlightSettings.setEncryptedSource(source.name, enabled: true)
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)
        XCTAssertEqual(manager.catalogEntries().count, 1)
        XCTAssertEqual(Set(mock.indexedItems.map(\.uniqueIdentifier)).count, 1)

        // Opt-in revoked: the purge pass must evict everything.
        SpotlightSettings.setEncryptedSource(source.name, enabled: false)
        let purged = manager.purgeBlockedSources(sources: [source])
        XCTAssertEqual(purged, [source.name])
        XCTAssertTrue(manager.catalogEntries().isEmpty, "Toggling an encrypted remote off must purge its items")
        XCTAssertTrue(
            mock.deletedDomainIdentifiers.contains(SpotlightIndexManager.domainIdentifier(for: source.name)),
            "The purge must delete the remote's entire index domain"
        )
        XCTAssertTrue(mock.liveItems.isEmpty, "No items from the remote may survive the purge")
    }

    // MARK: - One-shot privacy migration

    func testPrivacyMigrationPurgesPreRuleItems() throws {
        // Simulate the index state an earlier build left behind: an
        // encrypted remote's items (indexed before the default-off rule)
        // and a dotfile from a still-allowed plain source.
        let (manager, mock) = makeManager()
        let encrypted = encryptedSource(name: "OldVault")
        let plain = plainSource(name: "Docs")

        let encryptedID = SpotlightIndexManager.identifier(remote: encrypted.name, path: "photo.jpg")
        let hiddenID = SpotlightIndexManager.identifier(remote: plain.name, path: ".secrets/key.pem")
        let keptID = SpotlightIndexManager.identifier(remote: plain.name, path: "notes.txt")
        manager.seedCatalogEntriesForTesting([
            encryptedID: .init(remote: encrypted.name, path: "photo.jpg", name: "photo.jpg", size: 1, modTime: 1, contentIndexed: false),
            hiddenID: .init(remote: plain.name, path: ".secrets/key.pem", name: "key.pem", size: 1, modTime: 1, contentIndexed: false),
            keptID: .init(remote: plain.name, path: "notes.txt", name: "notes.txt", size: 1, modTime: 1, contentIndexed: true),
        ])

        // Isolated defaults suite so the real migration flag is untouched.
        let suiteName = "spotlight-migration-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        manager.runPrivacyMigrationIfNeeded(sources: [encrypted, plain], defaults: defaults)

        let remaining = manager.catalogEntries()
        XCTAssertEqual(remaining.map(\.name), ["notes.txt"], "Only the visible plain-source item may survive")
        XCTAssertTrue(
            mock.deletedDomainIdentifiers.contains(SpotlightIndexManager.domainIdentifier(for: encrypted.name)),
            "Encrypted remote's whole domain must be evicted"
        )
        XCTAssertTrue(mock.deletedIdentifiers.contains(hiddenID), "Previously indexed hidden items must be evicted")
        XCTAssertFalse(mock.deletedIdentifiers.contains(keptID))

        // Second run is a no-op (one-shot flag).
        let deletionsAfterFirstRun = mock.deletedIdentifiers.count + mock.deletedDomainIdentifiers.count
        manager.runPrivacyMigrationIfNeeded(sources: [encrypted, plain], defaults: defaults)
        XCTAssertEqual(
            mock.deletedIdentifiers.count + mock.deletedDomainIdentifiers.count,
            deletionsAfterFirstRun,
            "Migration must run exactly once"
        )
    }

    // MARK: - Private sources

    func testPrivateSourceIsNeverIndexed() {
        let source = SpotlightSource(
            name: "PrivateRemote", displayName: "PrivateRemote",
            type: "drive", localPath: nil, isPrivate: true
        )
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(source))
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: "anything.txt"))
    }

    // MARK: - Encrypted detection from rclone.conf

    func testEncryptedDetectionThroughWrapperChains() {
        let conf = """
        [Cloud]
        type = drive
        token = x

        [Vault]
        type = crypt
        remote = Cloud:enc
        password = xxx

        [VaultAlias]
        type = alias
        remote = Vault:photos

        [VaultChunks]
        type = chunker
        remote = Vault:big

        [Everything]
        type = union
        upstreams = Cloud: Vault:

        [Combined]
        type = combine
        upstreams = plain=Cloud:docs secret=Vault:docs

        [PlainAlias]
        type = alias
        remote = Cloud:docs

        [SelfLoop]
        type = alias
        remote = SelfLoop:
        """
        let sections = SpotlightIndexManager.parseConfString(conf)

        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("Vault", in: sections))
        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("VaultAlias", in: sections), "alias → crypt is encrypted")
        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("VaultChunks", in: sections), "chunker → crypt is encrypted")
        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("Everything", in: sections), "union containing a crypt upstream is encrypted")
        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("Combined", in: sections), "combine containing a crypt upstream is encrypted")

        XCTAssertFalse(SpotlightIndexPolicy.isEncryptedSource("Cloud", in: sections))
        XCTAssertFalse(SpotlightIndexPolicy.isEncryptedSource("PlainAlias", in: sections))
        XCTAssertFalse(SpotlightIndexPolicy.isEncryptedSource("SelfLoop", in: sections), "cycles must terminate, not loop")
        XCTAssertFalse(SpotlightIndexPolicy.isEncryptedSource("Nonexistent", in: sections))
    }

    // MARK: - Master toggle still wins

    func testMasterToggleOffBlocksEverything() {
        SpotlightSettings.indexingEnabled = false
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(plainSource()))

        let optedIn = encryptedSource()
        SpotlightSettings.setEncryptedSource(optedIn.name, enabled: true)
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndexSource(optedIn), "Opt-in must not override the master toggle")
    }
}
