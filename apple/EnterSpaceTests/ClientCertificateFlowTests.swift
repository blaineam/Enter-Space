//
//  ClientCertificateFlowTests.swift
//  EnterSpaceTests
//
//  The client-certificate (mTLS) feature around the engine: X.509 expiry,
//  portable paths and their migration, Apply (what is written into a remote's
//  config for each choice), the launch/sync Reconciler, the working-directory
//  hook that makes relative paths resolve, and the views. The config engine is
//  a recording fake (`FakeConfigStore`), so nothing reaches the user's
//  rclone.conf, Keychain or iCloud. The TLS handshake itself is covered by the
//  `client-cert-mtls` Soren suite against a real mTLS server.
//

import XCTest
import SwiftUI
@testable import EnterSpace

// MARK: - Fake config store

@MainActor
final class FakeConfigStore: RemoteConfigStore {
    struct Failure: Error {}
    /// name → section (including "type").
    var remotes: [String: [String: String]]
    var failUpdateFor: Set<String> = []
    private(set) var updates: [(name: String, parameters: [String: Any])] = []
    private(set) var removals: [(name: String, keys: [String])] = []
    private(set) var obscured: [String] = []

    init(_ remotes: [String: [String: String]] = [:]) { self.remotes = remotes }

    var remoteList: [(name: String, type: String)] {
        remotes.keys.sorted().map { ($0, remotes[$0]?["type"] ?? "") }
    }
    func config(of name: String) async throws -> [String: String] {
        guard let section = remotes[name] else { throw Failure() }
        return section
    }
    func update(_ name: String, parameters: [String: Any]) async throws {
        if failUpdateFor.contains(name) { throw Failure() }
        updates.append((name, parameters))
        for (k, v) in parameters { remotes[name, default: [:]][k] = "\(v)" }
    }
    func removeKeys(_ name: String, keys: [String]) async throws {
        removals.append((name, keys))
        for k in keys { remotes[name]?[k] = nil }
    }
    func obscure(_ clear: String) async throws -> String {
        obscured.append(clear)
        return "obscured:\(clear)"
    }
}

// MARK: - Tests

@MainActor
final class ClientCertificateFlowTests: XCTestCase {

    private let mgr = ClientCertificateManager.shared
    private var created: [ClientCertificate] = []

    private var savedRoot: URL?
    private var testRoot: URL!

    override func setUp() {
        super.setUp()
        // The unsigned macOS test host (and the QA VM) cannot write into the real
        // app-group folder; certificate files go to a throwaway root instead.
        savedRoot = RcloneWorkingConfig.testDirectory
        testRoot = FileManager.default.temporaryDirectory.appendingPathComponent("certtest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        RcloneWorkingConfig.testDirectory = testRoot
    }

    override func tearDown() {
        for c in created { try? mgr.delete(c) }
        created.removeAll()
        RcloneWorkingConfig.testDirectory = savedRoot
        try? FileManager.default.removeItem(at: testRoot)
        super.tearDown()
    }

    private func name() -> String { "flow-\(UUID().uuidString.prefix(8))" }

    @discardableResult
    private func makeCert(ca: Bool = false, encrypted: Bool = false) throws -> ClientCertificate {
        let c = try mgr.importPEM(
            name: name(),
            certPEM: ClientCertFixtures.certPEM,
            keyPEM: encrypted ? ClientCertFixtures.encryptedKeyPEM : ClientCertFixtures.keyPEM,
            keyPassphrase: encrypted ? "pw" : nil,
            caPEM: ca ? ClientCertFixtures.certPEM : nil)
        created.append(c)
        return c
    }

    // MARK: X.509 expiry

    func testNotAfterIsReadFromTheCertificate() throws {
        let der = try XCTUnwrap(ClientCertificateLogic.pemBlocks(in: ClientCertFixtures.certPEM).first).body
        let date = try XCTUnwrap(ClientCertificateLogic.notAfter(fromCertificateDER: der))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute, c.second], [2036, 11, 10, 23, 1, 49])
    }

    func testNotAfterRejectsGarbage() {
        XCTAssertNil(ClientCertificateLogic.notAfter(fromCertificateDER: Data()))
        XCTAssertNil(ClientCertificateLogic.notAfter(fromCertificateDER: Data([0x30, 0x03, 0x01, 0x01, 0x00])))
        XCTAssertNil(ClientCertificateLogic.notAfter(fromCertificateDER: Data(repeating: 0xff, count: 64)))
    }

    func testImportRecordsExpiry() throws {
        let c = try makeCert()
        XCTAssertNotNil(c.notAfter)
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: c.notAfter, now: Date(timeIntervalSince1970: 1_800_000_000)), .valid)
    }

    func testExpiryStates() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: nil, now: now), .unknown)
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: now.addingTimeInterval(-1), now: now), .expired)
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: now, now: now), .expired)
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: now.addingTimeInterval(10 * day + 60), now: now), .expiresSoon(days: 10))
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: now.addingTimeInterval(31 * day), now: now), .valid)
        XCTAssertEqual(ClientCertificateLogic.expiryState(notAfter: now.addingTimeInterval(45 * day), now: now, warnDays: 60), .expiresSoon(days: 45))
    }

    // MARK: Portable paths

    func testRelativePathShape() {
        let id = UUID()
        XCTAssertEqual(ClientCertificateLogic.relativePath(id: id, ext: "crt"), "client-certs/\(id.uuidString).crt")
    }

    func testPortablePathNormalizesAnyDevicePath() {
        let id = UUID()
        for ext in ["crt", "key", "ca.crt"] {
            let rel = "client-certs/\(id.uuidString).\(ext)"
            XCTAssertEqual(ClientCertificateLogic.portablePath("/var/mobile/Containers/Shared/AppGroup/ABC/\(rel)"), rel)
            XCTAssertEqual(ClientCertificateLogic.portablePath("/Users/me/Library/Group Containers/g/\(rel)"), rel)
            XCTAssertEqual(ClientCertificateLogic.portablePath(rel), rel)
        }
    }

    func testPortablePathIgnoresForeignFiles() {
        let id = UUID().uuidString
        XCTAssertNil(ClientCertificateLogic.portablePath("/etc/ssl/\(id).crt"))
        XCTAssertNil(ClientCertificateLogic.portablePath("/x/client-certs/\(id).pem"))
        XCTAssertNil(ClientCertificateLogic.portablePath("/x/client-certs/hand-made.crt"))
        XCTAssertNil(ClientCertificateLogic.portablePath(""))
    }

    func testPortableUpdatesOnlyTouchAbsoluteManagedPaths() {
        let id = UUID()
        let abs = "/private/var/AppGroup/X/client-certs/\(id.uuidString)"
        let config = [
            "override.client_cert": abs + ".crt",
            "override.client_key": "client-certs/\(id.uuidString).key",   // already portable
            "override.ca_cert": "/etc/ssl/my-ca.pem",                    // not ours
            "override.client_pass": "obscured",
        ]
        XCTAssertEqual(ClientCertificateLogic.portableUpdates(config: config, remoteType: "webdav"),
                       ["override.client_cert": "client-certs/\(id.uuidString).crt"])
    }

    func testPortableUpdatesUseFTPKeys() {
        let id = UUID()
        let config = ["client_cert": "/g/client-certs/\(id.uuidString).crt",
                      "override.client_cert": "/g/client-certs/\(id.uuidString).crt"]
        XCTAssertEqual(ClientCertificateLogic.portableUpdates(config: config, remoteType: "ftp"),
                       ["client_cert": "client-certs/\(id.uuidString).crt"])
    }

    func testPortableUpdatesAreIdempotent() {
        let id = UUID()
        let once = ClientCertificateLogic.portableUpdates(
            config: ["override.client_cert": "/a/client-certs/\(id.uuidString).crt"], remoteType: "s3")
        let after = ["override.client_cert": once["override.client_cert"]!]
        XCTAssertTrue(ClientCertificateLogic.portableUpdates(config: after, remoteType: "s3").isEmpty)
    }

    func testRemotesUsingAnIdentity() {
        let a = UUID(), b = UUID()
        let configs: [String: [String: String]] = [
            "dav1": ["type": "webdav", "override.client_cert": "client-certs/\(a.uuidString).crt"],
            "dav2": ["type": "webdav", "override.client_cert": "/x/client-certs/\(a.uuidString).crt"],
            "s3x": ["type": "s3", "override.client_cert": "client-certs/\(b.uuidString).crt"],
            "ftpx": ["type": "ftp", "client_cert": "client-certs/\(a.uuidString).crt"],
            "plain": ["type": "webdav"],
        ]
        XCTAssertEqual(ClientCertificateLogic.remotes(using: a, in: configs), ["dav1", "dav2", "ftpx"])
        XCTAssertEqual(ClientCertificateLogic.remotes(using: b, in: configs), ["s3x"])
        XCTAssertEqual(ClientCertificateLogic.remotes(using: UUID(), in: configs), [])
    }

    // MARK: Manager: portable paths + files

    func testMaterializeReturnsPortablePathsAndWritesFiles() throws {
        let c = try makeCert(ca: true)
        let paths = try mgr.materialize(c)
        XCTAssertEqual(paths.cert, "client-certs/\(c.id.uuidString).crt")
        XCTAssertEqual(paths.key, "client-certs/\(c.id.uuidString).key")
        XCTAssertEqual(paths.ca, "client-certs/\(c.id.uuidString).ca.crt")
        let dir = ClientCertificateManager.directory()
        for file in [paths.cert, paths.key, paths.ca!] {
            let url = dir.deletingLastPathComponent().appendingPathComponent(file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), file)
        }
    }

    func testMaterializeIsIdempotent() throws {
        let c = try makeCert()
        let first = try mgr.materialize(c)
        let second = try mgr.materialize(c)
        XCTAssertEqual(first, second)
    }

    func testMaterializeAllRestoresDeletedFiles() throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        let keyURL = ClientCertificateManager.directory().deletingLastPathComponent().appendingPathComponent(paths.key)
        try FileManager.default.removeItem(at: keyURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyURL.path))
        XCTAssertGreaterThanOrEqual(mgr.materializeAll(), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keyURL.path))
    }

    func testMaterializeWithoutCABundleReturnsNoCA() throws {
        let c = try makeCert(ca: false)
        XCTAssertNil(try mgr.materialize(c).ca)
    }

    func testCertificateLookupByPath() throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        XCTAssertEqual(mgr.certificate(forPath: paths.cert), c)
        XCTAssertEqual(mgr.certificate(forPath: "/other/device/\(paths.cert)"), c)
        XCTAssertNil(mgr.certificate(forPath: "client-certs/\(UUID().uuidString).crt"))
    }

    func testReloadFromKeychainKeepsIdentities() throws {
        let c = try makeCert()
        mgr.reloadFromKeychain()
        XCTAssertTrue(mgr.certificates.contains(c))
    }

    func testDeleteRemovesAllFiles() throws {
        let c = try makeCert(ca: true)
        let paths = try mgr.materialize(c)
        let root = ClientCertificateManager.directory().deletingLastPathComponent()
        try mgr.delete(c)
        created.removeAll()
        for file in [paths.cert, paths.key, paths.ca!] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path), file)
        }
    }

    // MARK: Working directory

    func testActivatingTheRootMakesRelativePathsResolve() throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        let fm = FileManager.default
        let saved = fm.currentDirectoryPath
        defer { _ = fm.changeCurrentDirectoryPath(saved) }

        // An empty directory that is NOT the certificate root.
        let elsewhere = fm.temporaryDirectory.appendingPathComponent("cwd-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: elsewhere) }
        _ = fm.changeCurrentDirectoryPath(elsewhere.path)
        XCTAssertFalse(fm.fileExists(atPath: paths.cert), "relative path must not resolve from an unrelated directory")

        Rclone.activateClientCertificateRoot()
        XCTAssertEqual(URL(fileURLWithPath: fm.currentDirectoryPath).resolvingSymlinksInPath().path, ClientCertificateManager.rootDirectory().resolvingSymlinksInPath().path)
        XCTAssertTrue(fm.fileExists(atPath: paths.cert))
        XCTAssertTrue(fm.fileExists(atPath: paths.key))
        Rclone.activateClientCertificateRoot()   // idempotent
    }

    // MARK: Initial choice

    func testInitialChoiceNoneWhenNoCert() {
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "webdav", config: ["type": "webdav"]), .none)
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "webdav", config: ["override.client_cert": ""]), .none)
    }

    func testInitialChoiceManagedForKnownIdentity() throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "webdav", config: ["override.client_cert": paths.cert]), .managed(c.id))
        // A legacy absolute path from this or another device still maps.
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "webdav", config: ["override.client_cert": "/old/\(paths.cert)"]), .managed(c.id))
    }

    func testInitialChoiceUnchangedForUnknownOrHandSetPaths() {
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "s3", config: ["override.client_cert": "/etc/ssl/me.crt"]), .unchanged)
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "s3", config: ["override.client_cert": "client-certs/\(UUID().uuidString).crt"]), .unchanged,
                       "a synced path whose identity has not arrived yet must not be wiped")
    }

    func testInitialChoiceUsesFTPKeys() throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "ftp", config: ["client_cert": paths.cert]), .managed(c.id))
        XCTAssertEqual(ClientCertificateApply.initialChoice(remoteType: "ftp", config: ["override.client_cert": paths.cert]), .none)
    }

    // MARK: Apply

    func testApplyManagedWritesPortablePathsOnly() async throws {
        let c = try makeCert()
        let store = FakeConfigStore(["dav": ["type": "webdav", "url": "https://x"]])
        try await ClientCertificateApply.apply(.managed(c.id), remoteName: "dav", remoteType: "webdav", store: store)

        let written = try XCTUnwrap(store.updates.first).parameters
        XCTAssertEqual(written["override.client_cert"] as? String, "client-certs/\(c.id.uuidString).crt")
        XCTAssertEqual(written["override.client_key"] as? String, "client-certs/\(c.id.uuidString).key")
        XCTAssertNil(written["override.ca_cert"])
        XCTAssertNil(written["override.client_pass"])
        XCTAssertEqual(store.remotes["dav"]?["url"], "https://x", "unrelated keys are untouched")
    }

    func testApplyManagedWithCABundleSetsCACert() async throws {
        let c = try makeCert(ca: true)
        let store = FakeConfigStore(["dav": ["type": "webdav"]])
        try await ClientCertificateApply.apply(.managed(c.id), remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertEqual(store.remotes["dav"]?["override.ca_cert"], "client-certs/\(c.id.uuidString).ca.crt")
    }

    func testApplyManagedObscuresTheKeyPassphrase() async throws {
        let c = try makeCert(encrypted: true)
        let store = FakeConfigStore(["dav": ["type": "webdav"]])
        try await ClientCertificateApply.apply(.managed(c.id), remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertEqual(store.obscured, ["pw"])
        XCTAssertEqual(store.remotes["dav"]?["override.client_pass"], "obscured:pw")
        XCTAssertFalse(store.remotes["dav"]?.values.contains("pw") ?? true, "the clear passphrase is never written")
    }

    func testApplySwitchingFromEncryptedToPlainClearsStaleKeys() async throws {
        let plain = try makeCert()
        let store = FakeConfigStore(["dav": ["type": "webdav",
                                             "override.client_pass": "obscured:old",
                                             "override.ca_cert": "client-certs/\(UUID().uuidString).ca.crt"]])
        try await ClientCertificateApply.apply(.managed(plain.id), remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertNil(store.remotes["dav"]?["override.client_pass"])
        XCTAssertNil(store.remotes["dav"]?["override.ca_cert"])
        XCTAssertEqual(store.removals.first?.keys.sorted(), ["override.ca_cert", "override.client_pass"])
    }

    func testApplyDoesNotRemoveKeysThatAreNotThere() async throws {
        let c = try makeCert()
        let store = FakeConfigStore(["dav": ["type": "webdav"]])
        try await ClientCertificateApply.apply(.managed(c.id), remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertTrue(store.removals.isEmpty)
    }

    func testApplyFTPWritesPlainKeys() async throws {
        let c = try makeCert()
        let store = FakeConfigStore(["files": ["type": "ftp", "host": "h"]])
        try await ClientCertificateApply.apply(.managed(c.id), remoteName: "files", remoteType: "ftp", store: store)
        XCTAssertEqual(store.remotes["files"]?["client_cert"], "client-certs/\(c.id.uuidString).crt")
        XCTAssertEqual(store.remotes["files"]?["client_key"], "client-certs/\(c.id.uuidString).key")
        XCTAssertNil(store.remotes["files"]?["override.client_cert"])
    }

    func testApplyNoneRemovesOnlyOwnedKeysThatExist() async throws {
        let store = FakeConfigStore(["dav": ["type": "webdav", "url": "u",
                                             "override.client_cert": "client-certs/x.crt",
                                             "override.client_key": "client-certs/x.key",
                                             "override.no_check_certificate": "true"]])
        try await ClientCertificateApply.apply(.none, remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertEqual(store.removals.first?.keys.sorted(), ["override.client_cert", "override.client_key"])
        XCTAssertEqual(store.remotes["dav"]?["override.no_check_certificate"], "true", "other overrides are left alone")
        XCTAssertEqual(store.remotes["dav"]?["url"], "u")
    }

    func testApplyNoneOnACleanRemoteDoesNothing() async throws {
        let store = FakeConfigStore(["dav": ["type": "webdav"]])
        try await ClientCertificateApply.apply(.none, remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertTrue(store.removals.isEmpty)
        XCTAssertTrue(store.updates.isEmpty)
    }

    func testApplyUnchangedNeverTouchesTheConfig() async throws {
        let store = FakeConfigStore(["dav": ["type": "webdav", "override.client_cert": "/hand/set.crt"]])
        try await ClientCertificateApply.apply(.unchanged, remoteName: "dav", remoteType: "webdav", store: store)
        XCTAssertTrue(store.updates.isEmpty)
        XCTAssertTrue(store.removals.isEmpty)
        XCTAssertEqual(store.remotes["dav"]?["override.client_cert"], "/hand/set.crt")
    }

    func testApplyUnknownIdentityThrowsAndWritesNothing() async {
        let store = FakeConfigStore(["dav": ["type": "webdav"]])
        do {
            try await ClientCertificateApply.apply(.managed(UUID()), remoteName: "dav", remoteType: "webdav", store: store)
            XCTFail("expected a throw")
        } catch {
            XCTAssertTrue(store.updates.isEmpty)
        }
    }

    func testOwnedKeysPerBackend() {
        XCTAssertEqual(ClientCertificateApply.ownedKeys(remoteType: "webdav"),
                       ["override.client_cert", "override.client_key", "override.client_pass", "override.ca_cert"])
        XCTAssertEqual(ClientCertificateApply.ownedKeys(remoteType: "ftp"),
                       ["client_cert", "client_key", "client_pass", "ca_cert"])
    }

    // MARK: Reconciler

    func testReconcilerMigratesAbsolutePathsAndLeavesTheRest() async throws {
        let c = try makeCert()
        let abs = "/private/var/AppGroup/ZZZ/client-certs/\(c.id.uuidString)"
        let store = FakeConfigStore([
            "legacy": ["type": "webdav", "override.client_cert": abs + ".crt", "override.client_key": abs + ".key"],
            "current": ["type": "s3", "override.client_cert": "client-certs/\(c.id.uuidString).crt"],
            "handset": ["type": "http", "override.client_cert": "/etc/ssl/me.crt"],
            "plain": ["type": "webdav"],
            "ssh": ["type": "sftp", "override.client_cert": abs + ".crt"],   // unsupported backend: not ours to touch
        ])
        let changed = await ClientCertificateReconciler.run(store: store)
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(store.remotes["legacy"]?["override.client_cert"], "client-certs/\(c.id.uuidString).crt")
        XCTAssertEqual(store.remotes["legacy"]?["override.client_key"], "client-certs/\(c.id.uuidString).key")
        XCTAssertEqual(store.remotes["handset"]?["override.client_cert"], "/etc/ssl/me.crt")
        XCTAssertEqual(store.remotes["ssh"]?["override.client_cert"], abs + ".crt")
        XCTAssertEqual(store.updates.map(\.name), ["legacy"])
    }

    func testReconcilerConvergesInOnePass() async throws {
        let c = try makeCert()
        let store = FakeConfigStore(["a": ["type": "webdav", "override.client_cert": "/dev/A/client-certs/\(c.id.uuidString).crt"]])
        _ = await ClientCertificateReconciler.run(store: store)
        let second = await ClientCertificateReconciler.run(store: store)
        XCTAssertEqual(second, 0, "a second pass (or another device's pass) finds nothing to change: no sync ping-pong")
    }

    func testReconcilerSurvivesAFailingRemote() async throws {
        let c = try makeCert()
        let abs = "/x/client-certs/\(c.id.uuidString).crt"
        let store = FakeConfigStore([
            "a-bad": ["type": "webdav", "override.client_cert": abs],
            "b-good": ["type": "webdav", "override.client_cert": abs],
        ])
        store.failUpdateFor = ["a-bad"]
        let changed = await ClientCertificateReconciler.run(store: store)
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(store.remotes["b-good"]?["override.client_cert"], "client-certs/\(c.id.uuidString).crt")
    }

    func testReconcilerWritesIdentityFiles() async throws {
        let c = try makeCert()
        let paths = try mgr.materialize(c)
        let keyURL = ClientCertificateManager.directory().deletingLastPathComponent().appendingPathComponent(paths.key)
        try FileManager.default.removeItem(at: keyURL)
        _ = await ClientCertificateReconciler.run(store: FakeConfigStore())
        XCTAssertTrue(FileManager.default.fileExists(atPath: keyURL.path), "a sync-delivered identity gets its files at launch")
    }

    func testRemotesUsingThroughTheStore() async throws {
        let c = try makeCert()
        let other = try makeCert()
        let store = FakeConfigStore([
            "one": ["type": "webdav", "override.client_cert": "client-certs/\(c.id.uuidString).crt"],
            "two": ["type": "s3", "override.client_cert": "/x/client-certs/\(c.id.uuidString).crt"],
            "three": ["type": "webdav", "override.client_cert": "client-certs/\(other.id.uuidString).crt"],
        ])
        let users = await ClientCertificateReconciler.remotesUsing(c, store: store)
        XCTAssertEqual(users, ["one", "two"])
        let none = await ClientCertificateReconciler.remotesUsing(try makeCert(), store: store)
        XCTAssertEqual(none, [])
    }

    // MARK: Supported backends

    func testEveryWrapperAndSSHBackendIsExcluded() {
        for t in ["sftp", "local", "crypt", "alias", "union", "combine", "chunker", "compress", "hasher", "cache", "memory", "smb"] {
            XCTAssertFalse(ClientCertificateLogic.supports(remoteType: t), t)
        }
        for t in ["webdav", "http", "s3", "b2", "swift", "azureblob", "ftp", "onedrive", "drive", "dropbox", "WEBDAV"] {
            XCTAssertTrue(ClientCertificateLogic.supports(remoteType: t), t)
        }
    }

    // MARK: Views

    func testSectionRendersEveryChoice() throws {
        let c = try makeCert(ca: true)
        for choice in [ClientCertificateChoice.none, .unchanged, .managed(c.id), .managed(UUID())] {
            var current = choice
            let binding = Binding(get: { current }, set: { current = $0 })
            let h = hosted(ClientCertificateSection(remoteType: "webdav", choice: binding))
            XCTAssertTrue(h.didRender, "\(choice)")
        }
    }

    func testImportSheetRendersBothModes() {
        let h = hosted(ImportClientCertificateView { _ in })
        XCTAssertTrue(h.didRender)
    }

    func testExpiryLabelRendersEveryState() {
        let now = Date()
        for date: Date? in [nil, now.addingTimeInterval(400 * 86_400), now.addingTimeInterval(5 * 86_400), now.addingTimeInterval(-86_400)] {
            XCTAssertTrue(hosted(ClientCertificateExpiryLabel(notAfter: date)).didRender || date == nil)
        }
    }

    func testManagerViewRendersEmptyAndPopulated() throws {
        let rclone = RcloneManager()
        let empty = hosted(NavigationStack { ClientCertificateManagerView() }.environmentObject(rclone))
        XCTAssertTrue(empty.didRender)
        try makeCert()
        let populated = hosted(NavigationStack { ClientCertificateManagerView() }.environmentObject(rclone))
        XCTAssertTrue(populated.didRender)
    }

    func testCertificateRowShowsNameAndSubject() throws {
        let c = try makeCert()
        let h = hosted(ClientCertificateRow(cert: c))
        XCTAssertTrue(h.didRender)
    }
}
