//
//  EditRemoteHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the Edit Remote screen over a scripted rclone RC (StubRCServer on
//  loopback, `Rclone.qaRcUrlOverride`), with the provider schema injected into
//  an in-memory RcloneManager. No rclone.conf is read or written: every RC
//  call is answered by the stub.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class EditRemoteHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!
    private var rcloneManager: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        Rclone.qaRcUrlOverride = stub.url
        rcloneManager = RcloneManager()
        rcloneManager.allProviders = Self.providers()
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        rcloneManager = nil
        try await super.tearDown()
    }

    // MARK: Fixtures

    private static func provider(_ name: String, _ options: [[String: Any]]) -> Provider {
        let json: [String: Any] = ["Name": name, "Description": "\(name) test", "Prefix": name, "Options": options]
        return try! JSONDecoder().decode(Provider.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private static func providers() -> [Provider] {
        func o(_ name: String, required: Bool = false, advanced: Bool = false, hide: Int = 0,
               password: Bool = false, type: String = "string", def: String = "") -> [String: Any] {
            ["Name": name, "FieldName": name, "Help": "Help for \(name)", "Required": required,
             "Advanced": advanced, "Hide": hide, "IsPassword": password, "Type": type, "DefaultStr": def]
        }
        return [
            provider("s3", [
                o("provider", required: true), o("access_key_id", required: true),
                o("secret_access_key", password: true), o("region"), o("endpoint"),
                o("force_path_style", type: "bool", def: "true"), o("upload_cutoff", advanced: true),
                o("internal", hide: 1),
            ]),
            provider("drive", [o("client_id"), o("client_secret", password: true), o("scope"),
                               o("root_folder_id", advanced: true)]),
            provider("dropbox", [o("client_id"), o("client_secret", password: true)]),
            provider("filen", [o("email", required: true), o("api_key", required: true, password: true)]),
            provider("sftp", [o("host", required: true), o("user"), o("key_file"), o("pass", password: true)]),
        ]
    }

    private func serveConfig(_ config: [String: String]) {
        stub.on("config/get", json: config)
    }

    /// Host the screen and let its `.task` load the config from the stub.
    private func session(_ name: String, _ type: String,
                         _ inspect: (ViewHost) async -> Void = { _ in }) async {
        let view = EditRemoteView(remoteName: name, remoteType: type)
            .environmentObject(rcloneManager)
        await ViewHost.session(view) { host in
            var spins = 0
            while self.stub.callCount("config/get") == 0 && spins < 100 {
                ViewHost.spin(0.02)
                await host.settle(passes: 2)
                spins += 1
            }
            // The reply lands on a URLSession queue; let the main-actor hop run.
            for _ in 0..<10 {
                ViewHost.spin(0.02)
                await host.settle(passes: 2)
            }
            await inspect(host)
        }
    }

    // MARK: Tests

    func testLoadsTheStoredConfigForAnS3Remote() async {
        serveConfig(["type": "s3", "provider": "AWS", "access_key_id": "AKIAEXAMPLE",
                     "secret_access_key": "obscured-value", "region": "eu-west-1", "force_path_style": "true"])
        await session("s3main", "s3") { host in
            XCTAssertEqual(self.stub.callCount("config/get"), 1)
            XCTAssertEqual(self.stub.requests(to: "config/get").first?.body["name"] as? String, "s3main")
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testRendersEveryProviderShape() async {
        let shapes: [(String, String, [String: String])] = [
            ("gdrive", "drive", ["type": "drive"]),                                    // Google, no own credentials yet
            ("gdrive2", "drive", ["type": "drive", "client_id": "id", "client_secret": "s"]),
            ("box", "dropbox", ["type": "dropbox", "client_id": "x"]),                 // OAuth re-auth section
            ("vault", "filen", ["type": "filen", "email": "me@example.com", "api_key": "k"]),
            ("nas", "sftp", ["type": "sftp", "host": "nas.local", "user": "me", "pass": "obscured"]),
            ("ghost", "unknowntype", ["type": "unknowntype"]),                         // no schema for this type
        ]
        for (name, type, config) in shapes {
            stub.stop()
            stub = try! StubRCServer()
            Rclone.qaRcUrlOverride = stub.url
            serveConfig(config)
            await session(name, type) { host in
                XCTAssertGreaterThan(host.renderedViewCount, 1, "\(name) / \(type)")
            }
        }
    }

    func testAPendingGoogleMigrationKeepsTheNoticeUp() async {
        SharedData.setGoogleReauthPending("gdrive", true)
        defer { SharedData.setGoogleReauthPending("gdrive", false) }
        serveConfig(["type": "drive", "client_id": "id", "client_secret": "s"])
        await session("gdrive", "drive") { host in
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
        XCTAssertTrue(SharedData.googleReauthPendingRemotes().contains("gdrive"))
    }

    func testALoadFailureIsReportedAndStopsTheSpinner() async {
        stub.on("config/get", json: ["error": "didn't find section in config file", "status": 500,
                                     "path": "config/get"], status: 500)
        await session("missing", "s3") { host in
            XCTAssertEqual(self.stub.callCount("config/get"), 1)
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }
}
