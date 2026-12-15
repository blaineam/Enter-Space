//
//  RemoteOptionsHostingTests.swift
//  EnterSpaceTests
//
//  The "Configure <remote>" options screen shown when adding a remote, hosted
//  with every section open over provider schemas built in memory, plus the
//  Edit Remote screen with its Advanced section open. Next / Save are never
//  tapped, so no OAuth session or config write can start.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private struct OptionsHarness: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let provider: String
    let options: [ProviderOptions]

    var body: some View {
        RemoteOptionsView(chosenName: name, providerName: provider, allOptions: options,
                          dismiss: dismiss, expandAllSections: true)
    }
}

@MainActor
final class RemoteOptionsViewTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rclone: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        rclone = RcloneManager()
    }

    override func tearDown() async throws {
        stores?.uninstall()
        rclone = nil
        try await super.tearDown()
    }

    private func screen(_ name: String, _ provider: String, _ options: [ProviderOptions]) -> some View {
        OptionsHarness(name: name, provider: provider, options: options).environmentObject(rclone)
    }

    private var s3Options: [ProviderOptions] {
        [
            makeProviderOption("provider", required: true,
                               examples: [["Value": "AWS", "Help": "Amazon S3"], ["Value": "Minio", "Help": "Minio"]],
                               exclusive: true),
            makeProviderOption("access_key_id", required: true),
            makeProviderOption("secret_access_key", password: true),
            makeProviderOption("region", def: "us-east-1"),
            makeProviderOption("force_path_style", type: "bool", def: "true"),
            makeProviderOption("upload_cutoff", advanced: true, def: "200Mi"),
            makeProviderOption("disable_checksum", advanced: true, type: "bool"),
            makeProviderOption("internal_only", hide: 1),
            // The same option twice: the required one wins and it shows once.
            makeProviderOption("region", required: true),
        ]
    }

    func testEverySectionAndOptionKindRenders() async {
        await ViewHost.session(screen("my-s3", "s3", s3Options), size: CGSize(width: 700, height: 2000)) { host in
            await host.settleUntil(maxSpins: 20) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 10)
        }
    }

    func testGoogleDriveForcesItsCredentialFieldsIntoTheRequiredSection() async {
        let options = [makeProviderOption("client_id", advanced: true), makeProviderOption("client_secret", password: true),
                       makeProviderOption("scope"), makeProviderOption("root_folder_id", advanced: true)]
        await ViewHost.session(screen("my-drive", "drive", options), size: CGSize(width: 700, height: 1600)) { host in
            await host.settleUntil(maxSpins: 20) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 8)
        }
    }

    func testFilenShowsItsApiKeyHelp() async {
        let options = [makeProviderOption("email", required: true), makeProviderOption("api_key", required: true, password: true)]
        await ViewHost.session(screen("vault", "filen", options)) { host in
            await host.settleUntil(maxSpins: 20) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 8)
        }
    }

    func testAProviderWithNoVisibleOptionsRendersAnEmptyForm() async {
        await ViewHost.session(screen("bare", "local", [makeProviderOption("hidden", hide: 1)])) { host in
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testGoogleNeedsBothCredentialsBeforeCreating() {
        XCTAssertTrue(RemoteOptionsView.googleCredentialsMissing([:]))
        XCTAssertTrue(RemoteOptionsView.googleCredentialsMissing(["client_id": "id"]))
        XCTAssertTrue(RemoteOptionsView.googleCredentialsMissing(["client_id": "id", "client_secret": "   "]))
        XCTAssertTrue(RemoteOptionsView.googleCredentialsMissing(["client_id": 5, "client_secret": "s"]))
        XCTAssertFalse(RemoteOptionsView.googleCredentialsMissing(["client_id": "id", "client_secret": "s"]))
    }

    func testOnlyGoogleStorageNeedsOwnCredentials() {
        XCTAssertTrue(RemoteOptionsView.googleRequiresOwnCredentials("drive"))
        XCTAssertTrue(RemoteOptionsView.googleRequiresOwnCredentials("Google Photos"))
        XCTAssertTrue(RemoteOptionsView.googleRequiresOwnCredentials("googlephotos"))
        XCTAssertFalse(RemoteOptionsView.googleRequiresOwnCredentials("dropbox"))
        XCTAssertEqual(RemoteOptionsView.googleCredentialFields, ["client_id", "client_secret"])
        XCTAssertEqual(RemoteOptionsView.SectionType.allCases.compactMap(\.title), ["Required", "Optional", "Advanced"])
    }
}

@MainActor
final class EditRemoteAdvancedSectionTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!
    private var rclone: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        stub.on("config/dump", json: ["error": "stubbed", "status": 500, "path": "config/dump"], status: 500)
        Rclone.qaRcUrlOverride = stub.url
        rclone = RcloneManager()
        let json: [String: Any] = ["Name": "s3", "Description": "s3 test", "Prefix": "s3", "Options": [
            ["Name": "access_key_id", "FieldName": "access_key_id", "Help": "h", "Required": true, "Type": "string"],
            ["Name": "secret_access_key", "FieldName": "secret_access_key", "Help": "h", "IsPassword": true, "Type": "string"],
            ["Name": "region", "FieldName": "region", "Help": "h", "Type": "string"],
            ["Name": "upload_cutoff", "FieldName": "upload_cutoff", "Help": "h", "Advanced": true, "Type": "SizeSuffix", "DefaultStr": "200Mi"],
            ["Name": "no_check_bucket", "FieldName": "no_check_bucket", "Help": "h", "Advanced": true, "Type": "bool"],
        ]]
        rclone.allProviders = [try JSONDecoder().decode(Provider.self, from: JSONSerialization.data(withJSONObject: json))]
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        rclone = nil
        try await super.tearDown()
    }

    func testTheAdvancedSectionRendersItsOptionsWhenOpened() async {
        stub.on("config/get", json: ["type": "s3", "access_key_id": "AKIA", "secret_access_key": "obscured", "upload_cutoff": "1G"])
        let view = EditRemoteView(remoteName: "my-s3", remoteType: "s3", expandAllSections: true)
            .environmentObject(rclone)
        await ViewHost.session(view, size: CGSize(width: 700, height: 1600)) { host in
            await host.settleUntil { self.stub.callCount("config/get") > 0 }
            XCTAssertEqual(self.stub.callCount("config/get"), 1)
            XCTAssertGreaterThan(host.renderedViewCount, 8)
        }
    }
}
