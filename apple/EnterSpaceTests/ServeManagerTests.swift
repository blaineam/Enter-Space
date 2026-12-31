//
//  ServeManagerTests.swift
//  EnterSpaceTests
//
//  `ServeManager` starting and stopping REAL `rclone serve` servers through the
//  hermetic harness's RC, on loopback ephemeral ports, and the credential
//  gates in front of them — measured from the outside with a plain HTTP
//  client, the way a WebDAV/HTTP client would see the server.
//
//  Every test uses a `ServeManager(testingLoadSaved:)` instance, never
//  `.shared` (which reads the user's saved serves and their keychain secrets),
//  with settings in throwaway stores. No mount is ever requested, so the
//  privileged helper is never contacted. Configurations with credentials are
//  only ever started directly, never saved, so no secret reaches the keychain.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ServeManagerTests: XCTestCase {

    private var harness: HermeticRclone { HermeticRclone.shared }
    private var stores: TestSharedStores!
    private var manager: ServeManager!
    private var folder = ""

    override func setUp() async throws {
        try await super.setUp()
        try harness.requireRC()
        harness.reloadConfig()
        Rclone.qaRcUrlOverride = harness.rcURL
        stores = TestSharedStores()
        manager = ServeManager(testingLoadSaved: false)
        folder = harness.uniqueFolder(name)
    }

    override func tearDown() async throws {
        if let manager {
            for id in manager.instances.keys { await manager.stopServe(configId: id) }
        }
        manager = nil
        stores?.uninstall()
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func freePort() throws -> Int { Int(try XCTUnwrap(HermeticRclone.freeLoopbackPort())) }

    private func http(_ method: String, port: Int, path: String = "/", user: String? = nil, pass: String? = nil) async throws -> (Int, String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: 15)
        request.httpMethod = method
        if method == "PROPFIND" { request.setValue("1", forHTTPHeaderField: "Depth") }
        if let user, let pass {
            request.setValue("Basic \(Data("\(user):\(pass)".utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    private func isListening(_ port: Int) async -> Bool {
        (try? await http("GET", port: port)) != nil
    }

    // MARK: - Starting and stopping

    func testWebDAVServeWithAuthRejectsStrangersAndServesTheRemote() async throws {
        try harness.writeLocal("\(folder)/hello.txt", "served bytes")
        let port = try freePort()
        let config = ServeConfiguration(name: "QA WebDAV", serveType: .webdav, remoteSource: .single("qa_local"),
                                        remotePath: folder, port: port, useAuth: true,
                                        authUsername: "qa-user", authPassword: "qa-pass-\(UUID().uuidString.prefix(6))")
        await manager.startServe(config: config)

        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertTrue(instance.isRunning, instance.statusMessage)
        XCTAssertNotNil(instance.serverId)
        XCTAssertEqual(instance.actualPort, port)

        let (anonymous, _) = try await http("PROPFIND", port: port)
        XCTAssertEqual(anonymous, 401, "no credentials, no listing")
        let (wrong, _) = try await http("GET", port: port, path: "/hello.txt", user: "qa-user", pass: "wrong")
        XCTAssertEqual(wrong, 401)
        let (listed, body) = try await http("PROPFIND", port: port, user: config.authUsername, pass: config.authPassword)
        XCTAssertEqual(listed, 207)
        XCTAssertTrue(body.contains("hello.txt"))
        let (got, content) = try await http("GET", port: port, path: "/hello.txt", user: config.authUsername, pass: config.authPassword)
        XCTAssertEqual(got, 200)
        XCTAssertEqual(content, "served bytes")

        await manager.stopServe(configId: config.id)
        XCTAssertFalse(instance.isRunning)
        XCTAssertNil(instance.serverId)
        XCTAssertNil(instance.actualPort)
        let stillUp = await isListening(port)
        XCTAssertFalse(stillUp, "serve/stop closes the listener")
    }

    func testHTTPServeWithoutAuthOnAnAutoAssignedPort() async throws {
        try harness.writeLocal("\(folder)/open.txt", "public")
        let config = ServeConfiguration(serveType: .http, remoteSource: .single("qa_local"), remotePath: folder)
        XCTAssertEqual(config.name, "HTTP", "an unnamed configuration takes its type's name")
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertTrue(instance.isRunning, instance.statusMessage)
        let port = try XCTUnwrap(instance.actualPort)
        XCTAssertTrue((49200...50049).contains(port) || port == 58049)
        let (status, body) = try await http("GET", port: port, path: "/open.txt")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(body, "public")
    }

    func testStartingARunningServeAgainIsANoOp() async throws {
        let config = ServeConfiguration(serveType: .http, remoteSource: .single("qa_local"), port: try freePort())
        await manager.startServe(config: config)
        let first = manager.instances[config.id]?.serverId
        XCTAssertNotNil(first)
        await manager.startServe(config: config)
        XCTAssertEqual(manager.instances[config.id]?.serverId, first, "a second start would allocate a second server")
    }

    func testAServeThatCannotStartReportsIt() async throws {
        let config = ServeConfiguration(serveType: .http, remoteSource: .single("qa_nope"), port: try freePort())
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertFalse(instance.isRunning)
        XCTAssertFalse(instance.statusMessage.isEmpty)
    }

    func testStoppingAnUnknownServeIsHarmless() async {
        await manager.stopServe(configId: UUID())
        XCTAssertTrue(manager.instances.isEmpty)
    }

    // MARK: - Gates

    func testExposingAnUnauthenticatedServeIsRefusedBeforeAnythingStarts() async throws {
        let port = try freePort()
        let config = ServeConfiguration(serveType: .webdav, remoteSource: .single("qa_local"), port: port,
                                        useAuth: false, bindAllInterfaces: true)
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertFalse(instance.isRunning)
        XCTAssertNil(instance.serverId)
        let up = await isListening(port)
        XCTAssertFalse(up)
    }

    func testUnusableS3CredentialsAreRefused() async throws {
        let port = try freePort()
        let config = ServeConfiguration(serveType: .s3, remoteSource: .single("qa_local"), port: port,
                                        useAuth: true, authUsername: "ab", authPassword: "")
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertFalse(instance.isRunning)
        XCTAssertTrue(instance.statusMessage.contains("S3"), instance.statusMessage)
        let up = await isListening(port)
        XCTAssertFalse(up)
    }

    func testNFSIsPinnedToLoopbackEvenWhenAskedForAllInterfaces() {
        XCTAssertEqual(ServeBindPolicy.decide(serveType: .nfs, useAuth: false, bindAllInterfaces: true), .loopback)
        XCTAssertEqual(ServeBindPolicy.address(for: .loopback), "127.0.0.1")
        XCTAssertEqual(ServeBindPolicy.address(for: .allInterfaces), "0.0.0.0")
        XCTAssertNil(ServeBindPolicy.address(for: .refusedUnauthenticatedExposure))
        XCTAssertEqual(ServeBindPolicy.decide(serveType: .webdav, useAuth: true, bindAllInterfaces: true), .allInterfaces)
        XCTAssertEqual(ServeBindPolicy.decide(serveType: .s3, useAuth: true, bindAllInterfaces: true, credentialsUsable: false),
                       .refusedUnauthenticatedExposure)
        XCTAssertEqual(ServeBindPolicy.decide(serveType: .dlna, useAuth: true, bindAllInterfaces: true),
                       .refusedUnauthenticatedExposure, "asking for auth on a type without it is not auth")
    }

    func testServingByHandNeedsAPlan() async throws {
        let suite = "ServeManagerTests.free"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        FreeAccess.override(FreeAccess.Environment(defaults: defaults, kvs: InMemoryKVS(),
                                                   config: { "[qa_local]\ntype = local\n" },
                                                   now: { Date() }), isFree: true)
        defer {
            FreeAccess.override(nil)
            defaults.removePersistentDomain(forName: suite)
        }
        let port = try freePort()
        let config = ServeConfiguration(serveType: .http, remoteSource: .single("qa_local"), port: port)
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertFalse(instance.isRunning)
        XCTAssertFalse(instance.statusMessage.isEmpty)
        let up = await isListening(port)
        XCTAssertFalse(up)
    }

    // MARK: - Serving every enabled remote

    func testAllEnabledWithNothingEnabledDoesNotStart() async throws {
        SharedData.enabledRemotes = []
        let config = ServeConfiguration(serveType: .http, remoteSource: .allEnabled, port: try freePort())
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertFalse(instance.isRunning)
        XCTAssertFalse(instance.statusMessage.isEmpty)
    }

    func testAllEnabledServesACombineOfEnabledRemotesMinusHiddenOnes() async throws {
        try harness.writeLocal("\(folder)/in-local.txt", "l")
        SharedData.enabledRemotes = ["qa_local", "qa_other"]
        // Hidden but still in the enabled list (an older hide, or one made on
        // another device) — the serve must apply the same filter the root does.
        SharedData.hiddenRemoteNames = ["qa_other"]
        let config = ServeConfiguration(serveType: .http, remoteSource: .allEnabled, port: try freePort())
        await manager.startServe(config: config)
        let instance = try XCTUnwrap(manager.instances[config.id])
        XCTAssertTrue(instance.isRunning, instance.statusMessage)
        let port = try XCTUnwrap(instance.actualPort)

        let (rootStatus, root) = try await http("GET", port: port)
        XCTAssertEqual(rootStatus, 200)
        XCTAssertTrue(root.contains("qa_local"))
        XCTAssertFalse(root.contains("qa_other"), "hidden storage must not leak through the serve")
        let (fileStatus, file) = try await http("GET", port: port, path: "/qa_local/\(folder)/in-local.txt")
        XCTAssertEqual(fileStatus, 200)
        XCTAssertEqual(file, "l")

        let combine = ".enter-space-serve-\(config.id.uuidString)"
        let remotes = try await harness.rc("config/listremotes")["remotes"] as? [String] ?? []
        XCTAssertTrue(remotes.contains(combine))

        // Deleting the configuration stops it and removes its combine remote.
        manager.configurations = [config]
        manager.deleteConfiguration(config)
        XCTAssertTrue(manager.configurations.isEmpty)
        XCTAssertNil(manager.instances[config.id])
        let gone = await poll { (try? await self.harness.rc("config/listremotes")["remotes"] as? [String])?.contains(combine) == false }
        XCTAssertTrue(gone, "the combine remote is deleted with its configuration")
    }

    func testRestartAllEnabledServesRefreshesAStoppedManualServesCombine() async throws {
        SharedData.enabledRemotes = ["qa_local"]
        let config = ServeConfiguration(serveType: .http, remoteSource: .allEnabled, port: try freePort())
        manager.configurations = [config]
        await manager.restartAllEnabledServes()
        let combine = ".enter-space-serve-\(config.id.uuidString)"
        let remotes = try await harness.rc("config/listremotes")["remotes"] as? [String] ?? []
        XCTAssertTrue(remotes.contains(combine), "the next manual start serves the current enabled set")
        XCTAssertNotEqual(manager.instances[config.id]?.isRunning, true, "a manual serve is not started")
        _ = try? await harness.rc("config/delete", ["name": combine])
    }

    func testRestartAllEnabledServesRestartsARunningServe() async throws {
        SharedData.enabledRemotes = ["qa_local"]
        let config = ServeConfiguration(serveType: .http, remoteSource: .allEnabled, port: try freePort())
        manager.configurations = [config]
        await manager.startServe(config: config)
        let before = try XCTUnwrap(manager.instances[config.id]?.serverId)
        await manager.restartAllEnabledServes()
        let after = try XCTUnwrap(manager.instances[config.id]?.serverId)
        XCTAssertNotEqual(before, after, "a fresh server picks up the new enabled set")
        XCTAssertEqual(manager.instances[config.id]?.isRunning, true)
    }

    // MARK: - Persistence

    func testConfigurationsRoundTripWithoutTheSecret() throws {
        let config = ServeConfiguration(name: "Saved", serveType: .ftp, remoteSource: .single("qa_local"),
                                        remotePath: "a/b", port: 2121, useSSL: true, useAuth: false,
                                        authUsername: "u", startOnLaunch: true, useCustomHostname: true,
                                        customHostname: "nas.example", bindAllInterfaces: false)
        manager.addConfiguration(config)
        let json = try XCTUnwrap(stores.defaults.data(forKey: "serveConfigurations"))
        XCTAssertEqual(stores.kvs.data(forKey: "serveConfigurations"), json, "the iCloud backup holds the same bytes")

        let reloaded = ServeManager(testingLoadSaved: true)
        XCTAssertEqual(reloaded.configurations, [config])

        var edited = config
        edited.name = "Renamed"
        manager.updateConfiguration(edited)
        XCTAssertEqual(ServeManager(testingLoadSaved: true).configurations.first?.name, "Renamed")
        manager.updateConfiguration(ServeConfiguration(name: "never added"))
        XCTAssertEqual(manager.configurations.count, 1, "updating an unknown id adds nothing")
    }

    func testLoadFallsBackToTheICloudCopyAndAdoptsItLocally() throws {
        let config = ServeConfiguration(name: "From another Mac", serveType: .webdav, remoteSource: .allEnabled)
        stores.kvs.set(try JSONEncoder().encode([config]), forKey: "serveConfigurations")
        let loaded = ServeManager(testingLoadSaved: true)
        XCTAssertEqual(loaded.configurations, [config])
        XCTAssertNotNil(stores.defaults.data(forKey: "serveConfigurations"), "future loads are local-first")
    }

    func testNothingSavedLoadsNothing() {
        XCTAssertTrue(ServeManager(testingLoadSaved: true).configurations.isEmpty)
    }

    func testUpdatingARunningServeRestartsItOnTheNewSettings() async throws {
        let port = try freePort()
        let config = ServeConfiguration(name: "Live", serveType: .http, remoteSource: .single("qa_local"), port: port)
        manager.addConfiguration(config)
        await manager.startServe(config: config)
        let first = try XCTUnwrap(manager.instances[config.id]?.serverId)

        var edited = config
        edited.remotePath = folder
        try harness.writeLocal("\(folder)/after.txt", "new root")
        manager.updateConfiguration(edited)
        let restarted = await poll {
            let id = self.manager.instances[config.id]?.serverId
            return id != nil && id != first && self.manager.instances[config.id]?.isRunning == true
        }
        XCTAssertTrue(restarted)
        let (status, body) = try await http("GET", port: port, path: "/after.txt")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(body, "new root", "what the screen shows is what is being served")
    }

    // MARK: - Pure parts

    func testServeTypeTraits() {
        XCTAssertEqual(ServeType.allCases.count, 8)
        for type in ServeType.allCases {
            XCTAssertEqual(type.id, type.rawValue)
            XCTAssertFalse(type.displayName.isEmpty)
            XCTAssertFalse(type.icon.isEmpty)
        }
        XCTAssertEqual(ServeType.allCases.filter(\.isMountable), [.webdav, .ftp, .nfs])
        XCTAssertEqual(ServeType.allCases.filter(\.supportsSSL), [.webdav, .http, .restic, .s3])
        XCTAssertEqual(ServeType.allCases.filter(\.forceLoopbackOnly), [.nfs])
        XCTAssertEqual(ServeRemoteSource.allEnabled.displayName, "All Enabled Remotes")
        XCTAssertEqual(ServeRemoteSource.single("x").displayName, "x")
    }

    func testEffectiveHostname() {
        XCTAssertEqual(ServeConfiguration(name: "My  NAS (Home)!", customHostname: "").effectiveHostname, "my-nas-home")
        XCTAssertEqual(ServeConfiguration(name: "x", customHostname: "  files.example.org ").effectiveHostname, "files.example.org")
        XCTAssertEqual(ServeConfiguration(name: "!!!", customHostname: "").effectiveHostname, "enter-space")
    }

    func testSecretsNeverReachTheEncodedConfiguration() throws {
        let config = ServeConfiguration(name: "S", useAuth: true, authUsername: "user", authPassword: "TOPSECRET")
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        XCTAssertFalse(json.contains("TOPSECRET"))
        let decoded = try JSONDecoder().decode(ServeConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.authPassword, "")
        XCTAssertEqual(decoded.authUsername, "user")
        XCTAssertEqual(ServeManager.servePasswordKey(for: config.id), "enter-space-serve-pass-\(config.id.uuidString)")
    }

    #if os(macOS)
    func testCLISetupCommandPointsAtTheRCConfig() throws {
        let command = try XCTUnwrap(ServeManager.rcloneCLISetupCommand())
        XCTAssertTrue(command.hasPrefix("export RCLONE_CONFIG=\""))
        XCTAssertTrue(command.hasSuffix("Documents/rclone.conf\""))
    }
    #endif

    // MARK: -

    /// Await a condition that is reached through work this test kicked off on
    /// another task (no fixed sleeps: it yields to the main actor between
    /// checks and gives up after a bounded number of turns).
    private func poll(_ condition: @escaping @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }
}
