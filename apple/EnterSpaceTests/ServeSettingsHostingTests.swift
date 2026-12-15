//
//  ServeSettingsHostingTests.swift
//  EnterSpaceTests
//
//  The serve settings screen and the serve editor: hosted in an off-screen
//  window across every serve type, SSL / auth / bind combination, remote
//  source, certificate state and (macOS) mount-helper state, plus the pure
//  editor rules extracted into `ServeEditorLogic`.
//
//  Hermetic: every manager is a `ServeManager(testingLoadSaved: false)` that
//  owns no saved serves (never `.shared`), the mount helper is answered by an
//  in-process responder (the real helper is never probed or launched), and
//  SharedData points at a throwaway defaults suite. Nothing is saved, so no
//  secret reaches the keychain.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class ServeSettingsHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rcloneManager: RcloneManager!
    private var manager: ServeManager!
    private var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        manager = ServeManager(testingLoadSaved: false)
        rcloneManager = RcloneManager()
        rcloneManager.remotes = [Self.remote("s3main", type: "s3"),
                                 Self.remote("pcloud", type: "pcloud")]
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("serve-settings-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        #if os(macOS)
        ServeManager.testingHelperResponder = { _ in nil }
        #endif
    }

    override func tearDown() async throws {
        #if os(macOS)
        ServeManager.testingHelperResponder = nil
        #endif
        Rclone.qaRcUrlOverride = nil
        try? FileManager.default.removeItem(at: tempDir)
        stores?.uninstall()
        manager = nil
        rcloneManager = nil
        try await super.tearDown()
    }

    private static func remote(_ name: String, type: String) -> Remote {
        var r = try! JSONDecoder().decode(Remote.self, from: Data("{\"type\":\"\(type)\"}".utf8))
        r.name = name
        return r
    }

    private func editor(_ config: ServeConfiguration, isNew: Bool = true,
                        saved: @escaping (ServeConfiguration) -> Void = { _ in }) -> some View {
        ServeConfigEditorView(config: config, isNew: isNew, onSave: saved, onCancel: {},
                              availableRemotes: rcloneManager.displayRemotes,
                              helperManager: manager)
            .environmentObject(rcloneManager)
    }

    private func section(openSSL: Bool = true) -> some View {
        ServeSettingsSectionContent(
            serveManager: manager,
            webUsername: .constant("operator"), webPassword: .constant("s3cret"),
            updateWebCredentials: { _ in }, openWebGUI: {},
            openSSLCertificateWindow: openSSL ? {} : nil)
            .environmentObject(rcloneManager)
    }

    private func installCertificate() throws {
        let cert = tempDir.appendingPathComponent("cert.pem")
        let key = tempDir.appendingPathComponent("key.pem")
        try Data("cert".utf8).write(to: cert)
        try Data("key".utf8).write(to: key)
        SharedData.sslCertificatePath = cert.path
        SharedData.sslKeyPath = key.path
    }

    // MARK: - Editor rules

    func testPortFieldAcceptsOnlyValidPorts() {
        XCTAssertEqual(ServeEditorLogic.portUpdate(for: "8080"), .set(8080))
        XCTAssertEqual(ServeEditorLogic.portUpdate(for: "65535"), .set(65535))
        XCTAssertEqual(ServeEditorLogic.portUpdate(for: "1"), .set(1))
        XCTAssertEqual(ServeEditorLogic.portUpdate(for: ""), .clear, "an empty field means auto")
        for bad in ["0", "65536", "-1", "80a", "9999999999", " 80"] {
            XCTAssertEqual(ServeEditorLogic.portUpdate(for: bad), .keep, "\(bad) keeps the previous port")
        }
    }

    func testSubtitleSummarisesTheServe() {
        var config = ServeConfiguration(name: "Share", serveType: .webdav)
        XCTAssertEqual(ServeEditorLogic.subtitle(for: config), "WebDAV | All Enabled Remotes | auto port")
        config.port = 8080
        config.startOnLaunch = true
        config.remoteSource = .single("pcloud")
        config.serveType = .s3
        XCTAssertEqual(ServeEditorLogic.subtitle(for: config), "S3 | pcloud | port 8080 | auto-start")
    }

    func testCertificateHostnamePrefersCustomThenLanAddressThenLocalhost() {
        var config = ServeConfiguration(name: "My NAS", serveType: .http)
        XCTAssertEqual(ServeEditorLogic.certificateHostname(for: config, localIP: "192.168.1.9"), "localhost",
                       "loopback-only serves certify localhost whatever the LAN address is")
        config.bindAllInterfaces = true
        XCTAssertEqual(ServeEditorLogic.certificateHostname(for: config, localIP: "192.168.1.9"), "192.168.1.9")
        XCTAssertEqual(ServeEditorLogic.certificateHostname(for: config, localIP: nil), "localhost")
        config.useCustomHostname = true
        XCTAssertEqual(ServeEditorLogic.certificateHostname(for: config, localIP: "192.168.1.9"), "my-nas",
                       "a custom hostname derives from the name when left blank")
        config.customHostname = "files.example.com"
        XCTAssertEqual(ServeEditorLogic.certificateHostname(for: config, localIP: "192.168.1.9"), "files.example.com")
    }

    func testSaveIsBlockedByEmptyNameBadS3PairOrBusyHostname() {
        var config = ServeConfiguration(name: "Share", serveType: .webdav)
        XCTAssertFalse(ServeEditorLogic.isSaveDisabled(config, hostnameBusy: false))
        XCTAssertTrue(ServeEditorLogic.isSaveDisabled(config, hostnameBusy: true))
        config.name = "   "
        XCTAssertTrue(ServeEditorLogic.isSaveDisabled(config, hostnameBusy: false))

        var s3 = ServeConfiguration(name: "Bucket", serveType: .s3, useAuth: true)
        XCTAssertTrue(ServeEditorLogic.isSaveDisabled(s3, hostnameBusy: false), "empty S3 pair")
        let pair = S3ServeCredentials.generatePair()
        s3.authUsername = pair.accessKeyID
        s3.authPassword = pair.secretAccessKey
        XCTAssertFalse(ServeEditorLogic.isSaveDisabled(s3, hostnameBusy: false), "a generated pair is valid")
        s3.authPassword = "short"
        XCTAssertTrue(ServeEditorLogic.isSaveDisabled(s3, hostnameBusy: false), "a weak secret is refused")
        s3.useAuth = false
        XCTAssertFalse(ServeEditorLogic.isSaveDisabled(s3, hostnameBusy: false), "no auth, no pair to check")
        // Username/password serves have no key-pair rule.
        let dav = ServeConfiguration(name: "Dav", serveType: .webdav, useAuth: true)
        XCTAssertFalse(ServeEditorLogic.isSaveDisabled(dav, hostnameBusy: false))
    }

    func testFinalizedFillsBlankNameAndScopesRemotePath() {
        var config = ServeConfiguration(name: " ", serveType: .sftp)
        config.remotePath = "stale"
        let all = ServeEditorLogic.finalized(config, remotePath: "ignored")
        XCTAssertEqual(all.name, "SFTP")
        XCTAssertEqual(all.remotePath, "", "an all-remotes serve has no sub-path")

        config.name = "Photos"
        config.remoteSource = .single("pcloud")
        let single = ServeEditorLogic.finalized(config, remotePath: "Albums/2026")
        XCTAssertEqual(single.name, "Photos")
        XCTAssertEqual(single.remotePath, "Albums/2026")
        XCTAssertEqual(single.remoteSource, .single("pcloud"))
    }

    // MARK: - Editor hosting

    func testEditorRendersEveryServeTypeInEveryOptionCombination() async {
        for type in ServeType.allCases {
            for useSSL in [false, true] {
                for useAuth in [false, true] {
                    for bindAll in [false, true] {
                        var config = ServeConfiguration(name: "\(type.displayName) serve", serveType: type)
                        config.useSSL = useSSL
                        config.useAuth = useAuth
                        config.bindAllInterfaces = bindAll
                        config.port = 8123
                        if type.authVocabulary == .s3AccessKeys, useAuth {
                            let pair = S3ServeCredentials.generatePair()
                            config.authUsername = pair.accessKeyID
                            config.authPassword = pair.secretAccessKey
                        } else if useAuth {
                            config.authUsername = "user"
                            config.authPassword = "pass"
                        }
                        await ViewHost.session(editor(config)) { host in
                            XCTAssertGreaterThan(host.renderedViewCount, 1,
                                                 "\(type) ssl=\(useSSL) auth=\(useAuth) bind=\(bindAll)")
                        }
                    }
                }
            }
        }
    }

    func testEditorRendersS3ProblemsAndExistingConfigs() async {
        var weakPair = ServeConfiguration(name: "Weak", serveType: .s3, useAuth: true)
        weakPair.authUsername = "AKIA"
        weakPair.authPassword = "x"
        await ViewHost.session(editor(weakPair, isNew: false)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }

        var single = ServeConfiguration(name: "One", serveType: .webdav, remoteSource: .single("pcloud"), remotePath: "Docs")
        single.port = 9000
        await ViewHost.session(editor(single, isNew: false)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }

        // A single-remote serve whose remote list is empty.
        let emptyEditor = ServeConfigEditorView(
            config: single, isNew: false, onSave: { _ in }, onCancel: {},
            availableRemotes: [], helperManager: manager).environmentObject(rcloneManager)
        await ViewHost.session(emptyEditor) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
    }

    func testEditorRendersWithAnInstalledCertificate() async throws {
        try installCertificate()
        var config = ServeConfiguration(name: "Secure", serveType: .http)
        config.useSSL = true
        await ViewHost.session(editor(config)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
        SharedData.sslCertificatePath = nil
        SharedData.sslKeyPath = nil
        await ViewHost.session(editor(config)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
    }

    // MARK: - Section hosting

    func testSectionRendersEmptyAndPopulatedLists() async {
        await ViewHost.session(section()) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
        await ViewHost.session(section(openSSL: false)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }

        var running = ServeConfiguration(name: "Running", serveType: .webdav, remoteSource: .single("pcloud"), port: 8090)
        running.startOnLaunch = true
        let stopped = ServeConfiguration(name: "Stopped", serveType: .s3)
        let mounted = ServeConfiguration(name: "Mounted", serveType: .nfs, mountWithHelper: true)
        manager.configurations = [running, stopped, mounted]
        let live = ServeInstance(config: running)
        live.isRunning = true
        live.statusMessage = "Serving on port 8090"
        manager.instances[running.id] = live
        let mount = ServeInstance(config: mounted)
        mount.isMounted = true
        mount.mountPath = "/tmp/enter-space-test-mount"
        manager.instances[mounted.id] = mount
        await ViewHost.session(section()) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
    }

    #if os(macOS)
    // MARK: - Mount helper states (macOS)

    private func respondAsHelper(installed: Bool, features: [String], hostnameInstalled: Bool = false) {
        ServeManager.testingHelperResponder = { request in
            guard installed else { return nil }
            switch request["action"] as? String {
            case "ping": return ["ok": true, "features": features]
            case "hostname-status": return ["installed": hostnameInstalled]
            case "setup-hostname", "remove-hostname": return ["ok": true]
            default: return ["ok": false]
            }
        }
    }

    func testHelperProbesAnswerFromTheInProcessResponder() async {
        respondAsHelper(installed: true, features: ["nfs", "fskit"], hostnameInstalled: true)
        let available = await manager.isHelperAvailable()
        let nfs = await manager.helperSupports(feature: "nfs")
        let other = await manager.helperSupports(feature: "teleport")
        let host = await manager.isHostnameInstalled(hostname: "files")
        XCTAssertTrue(available)
        XCTAssertTrue(nfs)
        XCTAssertFalse(other)
        XCTAssertTrue(host)

        respondAsHelper(installed: false, features: [])
        let missing = await manager.isHelperAvailable()
        XCTAssertFalse(missing, "no helper answering, and none may be launched")
    }

    func testEditorShowsMountHelperStates() async {
        let states: [(installed: Bool, features: [String], hostname: Bool)] = [
            (false, [], false),             // helper not installed
            (true, [], false),              // old helper without NFS
            (true, ["nfs"], false),         // current helper, hostname missing
            (true, ["nfs"], true),          // current helper, hostname active
        ]
        for state in states {
            respondAsHelper(installed: state.installed, features: state.features, hostnameInstalled: state.hostname)
            for type in [ServeType.nfs, .webdav, .ftp] {
                for custom in [false, true] {
                    var config = ServeConfiguration(name: "Volume", serveType: type, mountWithHelper: true)
                    config.useCustomHostname = custom
                    config.customHostname = custom ? "volume" : ""
                    await ViewHost.session(editor(config)) { host in
                        XCTAssertGreaterThan(host.renderedViewCount, 1)
                    }
                }
            }
        }
        var fqdn = ServeConfiguration(name: "Volume", serveType: .webdav, mountWithHelper: true)
        fqdn.useCustomHostname = true
        fqdn.customHostname = "files.example.com"
        respondAsHelper(installed: true, features: ["nfs"])
        await ViewHost.session(editor(fqdn)) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
    }

    func testSectionShowsTheMissingHelperNotice() async {
        respondAsHelper(installed: false, features: [])
        let mounted = ServeConfiguration(name: "Mounted", serveType: .webdav, mountWithHelper: true)
        manager.configurations = [mounted]
        await ViewHost.session(section()) { XCTAssertGreaterThan($0.renderedViewCount, 1) }
    }
    #endif
}
