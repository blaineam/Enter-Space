//
//  IntentEntitySupportTests.swift
//  EnterSpaceTests
//
//  The small pure pieces of the App Intents entity layer that the catalog
//  tests don't reach: storage-source entities (device-prefix scrub), ad-hoc
//  file entities built for intent outputs, and the intent error surface.
//

import XCTest
import AppIntents
@testable import EnterSpace

/// Folder tree in memory: parent path -> child folder paths.
private final class TreeOps: IntentFileOperating, @unchecked Sendable {
    var tree: [String: [String]] = [:]
    var statResult: (size: Int64, modTime: Date?, isDir: Bool)?
    var statThrows: Error?

    func ensureReady() async throws {}
    func copy(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {}
    func move(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String) async throws {}
    func deleteFile(remote: String, path: String) async throws {}
    func mkdir(remote: String, path: String) async throws {}
    func upload(remote: String, destinationPath: String, sourceFile: URL) async throws {}
    func download(remote: String, path: String, to destination: URL) async throws {}
    func publicLink(remote: String, path: String, expire: String?) async throws -> String { "" }
    func writeText(remote: String, path: String, text: String) async throws {}
    func sizeOf(remote: String, path: String) async throws -> (count: Int, bytes: Int64) { (0, 0) }
    func fileInfo(remote: String, path: String) async throws -> (size: Int64, modTime: Date?, isDir: Bool)? {
        if let statThrows { throw statThrows }
        return statResult
    }
    func listFolders(remote: String, path: String) async throws -> [String] {
        return tree[path] ?? []
    }
}

final class IntentEntitySupportTests: XCTestCase {

    private func source(_ name: String, display: String? = nil, type: String = "drive",
                        encrypted: Bool = false, priv: Bool = false) -> SpotlightSource {
        SpotlightSource(name: name, displayName: display ?? name, type: type, localPath: nil,
                        isEncrypted: encrypted, isPrivate: priv)
    }

    // MARK: RemoteEntity

    func testCleanDisplayNameStripsTheDevicePrefix() {
        XCTAssertEqual(RemoteEntity.cleanDisplayName("__device_ABC-123__B2"), "B2")
        XCTAssertEqual(RemoteEntity.cleanDisplayName("Plain"), "Plain")
        // Prefix without a closing marker is left alone rather than mangled.
        XCTAssertEqual(RemoteEntity.cleanDisplayName("__device_ABC"), "__device_ABC")
        XCTAssertEqual(RemoteEntity.cleanDisplayName(""), "")
    }

    func testRemoteEntityCarriesTheSourceIdentityAndFlags() {
        let entity = RemoteEntity(source: source("__device_U1__Vault", display: "__device_U1__Vault",
                                                 type: "crypt", encrypted: true, priv: true))
        XCTAssertEqual(entity.id, "__device_U1__Vault", "identity stays the raw rclone section name")
        XCTAssertEqual(entity.displayName, "Vault")
        XCTAssertEqual(entity.type, "crypt")
        XCTAssertTrue(entity.isEncrypted)
        XCTAssertTrue(entity.isPrivate)
        _ = entity.displayRepresentation
    }

    // MARK: FolderEntity

    func testFolderEntityNameFallsBackToTheRemoteAtTheRoot() {
        let root = FolderEntity(remote: "Drive", path: "/", remoteDisplayName: "My Drive")
        XCTAssertEqual(root.path, "")
        XCTAssertEqual(root.name, "Drive")
        XCTAssertEqual(root.remoteDisplayName, "My Drive")
        XCTAssertEqual(root.id, "esfolder|Drive|")
        let nested = FolderEntity(remote: "Drive", path: "/A/B/", remoteDisplayName: "My Drive")
        XCTAssertEqual(nested.path, "A/B")
        XCTAssertEqual(nested.name, "B")
        _ = nested.displayRepresentation
        _ = root.displayRepresentation
    }

    func testFolderLiteralMatchesBySectionOrDisplayNameAndRejectsUnknown() throws {
        let sources = [source("gdrive", display: "Work Drive")]
        let bySection = try XCTUnwrap(FolderEntity.fromLiteral("gdrive:Reports/2026", sources: sources))
        XCTAssertEqual(bySection.remote, "gdrive")
        XCTAssertEqual(bySection.path, "Reports/2026")
        XCTAssertEqual(bySection.remoteDisplayName, "Work Drive")
        let byDisplay = try XCTUnwrap(FolderEntity.fromLiteral("Work Drive:", sources: sources))
        XCTAssertEqual(byDisplay.remote, "gdrive")
        XCTAssertEqual(byDisplay.path, "")
        XCTAssertNil(FolderEntity.fromLiteral("nope:x", sources: sources))
        XCTAssertNil(FolderEntity.fromLiteral("no colon here", sources: sources))
    }

    // MARK: Folder picker listing

    func testChildFolderPathsAppendTheNameOnceUnderTheParent() {
        // rclone reports Path from the fs root; only the name must be appended.
        let entries: [(name: String, isDir: Bool)] = [("fromShortcut", true), ("a.txt", false), ("Other", true)]
        XCTAssertEqual(
            LiveIntentFileOperations.childFolderPaths(parent: "PhoneSSS", entries: entries),
            ["fromShortcut", "Other"].sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { "PhoneSSS/\($0)" })
        XCTAssertEqual(
            LiveIntentFileOperations.childFolderPaths(parent: "", entries: entries),
            ["fromShortcut", "Other"].sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    func testWalkFindsNestedFoldersWithoutDuplicatingParents() async {
        let ops = TreeOps()
        ops.tree = ["": ["PhoneSSS"], "PhoneSSS": ["PhoneSSS/fromShortcut"],
                    "PhoneSSS/fromShortcut": ["PhoneSSS/fromShortcut/2026"]]
        let found = await FolderEntityQuery.walk(remote: "r", maxDepth: 4, cap: 100, ops: ops)
        XCTAssertEqual(found, ["PhoneSSS", "PhoneSSS/fromShortcut", "PhoneSSS/fromShortcut/2026"])
    }

    func testWalkHonoursDepthAndCap() async {
        let ops = TreeOps()
        ops.tree = ["": ["a", "b", "c"], "a": ["a/x"], "b": ["b/y"], "c": ["c/z"]]
        let shallow = await FolderEntityQuery.walk(remote: "r", maxDepth: 1, cap: 100, ops: ops)
        XCTAssertEqual(shallow, ["a", "b", "c"])
        let capped = await FolderEntityQuery.walk(remote: "r", maxDepth: 4, cap: 4, ops: ops)
        XCTAssertEqual(capped.count, 4)
    }

    // MARK: Typed Remote:path validation

    func testTypedFolderThatExistsIsAccepted() async throws {
        let ops = TreeOps()
        ops.statResult = (0, nil, true)
        let folder = FolderEntity(remote: "gdrive", path: "PhoneSSS/fromShortcut", remoteDisplayName: "Drive")
        try await FolderEntityQuery.requireExists(folder, using: ops)
    }

    func testTypedFolderThatIsMissingOrAFileThrowsNotFound() async {
        let ops = TreeOps()
        let folder = FolderEntity(remote: "gdrive", path: "Nope", remoteDisplayName: "Drive")
        ops.statResult = nil
        do { try await FolderEntityQuery.requireExists(folder, using: ops); XCTFail("expected throw") }
        catch { XCTAssertTrue("\(error)".contains("EnterSpaceIntentError") || error is EnterSpaceIntentError) }
        ops.statResult = (10, nil, false)
        do { try await FolderEntityQuery.requireExists(folder, using: ops); XCTFail("expected throw") }
        catch { XCTAssertTrue(error is EnterSpaceIntentError) }
    }

    func testTypedRootAndUnreachableRemoteAreNotRejected() async throws {
        let ops = TreeOps()
        ops.statResult = nil
        try await FolderEntityQuery.requireExists(FolderEntity(remote: "r", path: ""), using: ops)
        ops.statThrows = URLError(.notConnectedToInternet)
        try await FolderEntityQuery.requireExists(FolderEntity(remote: "r", path: "A/B"), using: ops)
    }

    func testFolderParseKeepsPipesInsideThePath() throws {
        let parsed = try XCTUnwrap(FolderEntity.parseIdentifier("esfolder|R|a|b|c"))
        XCTAssertEqual(parsed.remote, "R")
        XCTAssertEqual(parsed.path, "a|b|c")
        XCTAssertNil(FolderEntity.parseIdentifier("esfolder||path"))
        XCTAssertNil(FolderEntity.parseIdentifier("esfolder|only"))
    }

    // MARK: Ad-hoc FileEntity

    func testAdHocFileEntityUsesTheCatalogIdentifierAndSourceName() {
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let entity = FileEntity.adHoc(remote: "gdrive", path: "Docs/plan.md", size: 321,
                                      modificationDate: when,
                                      sources: [source("gdrive", display: "Work Drive")])
        XCTAssertEqual(entity.id, SpotlightIndexManager.identifier(remote: "gdrive", path: "Docs/plan.md"))
        XCTAssertEqual(entity.name, "plan.md")
        XCTAssertEqual(entity.remoteDisplayName, "Work Drive")
        XCTAssertEqual(entity.path, "Docs/plan.md")
        XCTAssertEqual(entity.size, 321)
        XCTAssertEqual(entity.modificationDate, when)
        XCTAssertFalse(entity.isLocallyIndexed)
    }

    func testAdHocFileEntityWithoutAKnownSourceFallsBackToTheRemoteName() {
        let entity = FileEntity.adHoc(remote: "mystery", path: "x.bin", size: 0,
                                      modificationDate: nil, sources: [])
        XCTAssertEqual(entity.remoteDisplayName, "mystery")
        XCTAssertNil(entity.modificationDate)
    }

    // MARK: Error

    func testIntentErrorCarriesItsMessage() {
        let error = EnterSpaceIntentError.message("Remote offline")
        _ = error.localizedStringResource
        if case .message(let text) = error { XCTAssertEqual(text, "Remote offline") } else { XCTFail() }
    }
}
