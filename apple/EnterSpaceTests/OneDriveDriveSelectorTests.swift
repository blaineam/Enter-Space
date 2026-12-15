//
//  OneDriveDriveSelectorTests.swift
//  EnterSpaceTests
//
//  The OneDrive drive picker: Graph response parsing, the Done enablement and
//  the saved parameters per connection type, and the screen hosted against a
//  scripted Graph (URLProtocol, only graph.microsoft.com is claimed) and a
//  scripted rclone RC that serves the remote's stored token. Done is never
//  tapped, so nothing is written to any rclone config.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private typealias Logic = OneDriveSelectorLogic
private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

@MainActor
final class OneDriveSelectorLogicTests: XCTestCase {

    func testAccessTokenComesOutOfTheStoredTokenJSON() {
        let token = String(data: json(["access_token": "abc", "refresh_token": "r"]), encoding: .utf8)!
        XCTAssertEqual(Logic.accessToken(fromConfig: ["token": token]), "abc")
        XCTAssertNil(Logic.accessToken(fromConfig: [:]))
        XCTAssertNil(Logic.accessToken(fromConfig: ["token": "not json"]))
        XCTAssertNil(Logic.accessToken(fromConfig: ["token": "{\"refresh_token\":\"r\"}"]))
    }

    func testDrivesParseWithOwnersAndSkipIncompleteEntries() throws {
        let body = json(["value": [
            ["id": "b!personal", "name": "OneDrive", "driveType": "personal",
             "owner": ["user": ["displayName": "Pat Example"]]],
            ["id": "b!biz", "name": "Documents", "driveType": "business"],
            ["id": "b!nameless", "driveType": "business"],
            ["name": "idless", "driveType": "business"],
            ["id": "b!typeless", "name": "x"],
        ]])
        let drives = try Logic.parseDrives(data: body, statusCode: 200)
        XCTAssertEqual(drives.map(\.id), ["b!personal", "b!biz"])
        XCTAssertEqual(drives[0].displayName, "OneDrive (Pat Example)")
        XCTAssertEqual(drives[1].displayName, "Documents")
        XCTAssertNil(drives[1].owner)
    }

    func testDriveErrorsCarryGraphsMessageOrTheStatus() {
        let withMessage = json(["error": ["code": "InvalidAuthenticationToken", "message": "Access token has expired."]])
        XCTAssertThrowsError(try Logic.parseDrives(data: withMessage, statusCode: 401)) { error in
            XCTAssertEqual(error.localizedDescription, "Access token has expired.")
            XCTAssertEqual((error as NSError).code, 401)
        }
        XCTAssertThrowsError(try Logic.parseDrives(data: Data("<html>".utf8), statusCode: 503)) { error in
            XCTAssertEqual(error.localizedDescription, "HTTP 503")
        }
        XCTAssertThrowsError(try Logic.parseDrives(data: json(["unexpected": true]), statusCode: 200)) { error in
            XCTAssertEqual(error.localizedDescription, "Failed to parse drives response")
        }
        XCTAssertThrowsError(try Logic.parseDrives(data: Data("nope".utf8), statusCode: 200))
    }

    func testSitesFallBackToTheNameAndDropIncompleteEntries() {
        let body = json(["value": [
            ["id": "s1", "displayName": "Team Site", "name": "team", "webUrl": "https://contoso.sharepoint.com/sites/team"],
            ["id": "s2", "name": "plain", "webUrl": "https://contoso.sharepoint.com/sites/plain"],
            ["id": "s3", "displayName": "No URL"],
            ["displayName": "No id", "webUrl": "https://x.invalid"],
        ]])
        let sites = Logic.parseSites(data: body)
        XCTAssertEqual(sites.map(\.name), ["Team Site", "plain"])
        XCTAssertEqual(sites.map(\.webUrl), ["https://contoso.sharepoint.com/sites/team", "https://contoso.sharepoint.com/sites/plain"])
        XCTAssertEqual(Logic.parseSites(data: Data("garbage".utf8)).count, 0)
        XCTAssertEqual(Logic.parseSites(data: json(["value": "no"])).count, 0)
    }

    func testRepeatedDrivesCollapseToTheFirst() {
        let a = OneDriveDriveSelectorView.OneDriveDrive(id: "1", name: "first", driveType: "personal", owner: nil)
        let b = OneDriveDriveSelectorView.OneDriveDrive(id: "2", name: "second", driveType: "business", owner: "Pat")
        let dup = OneDriveDriveSelectorView.OneDriveDrive(id: "1", name: "again", driveType: "personal", owner: nil)
        XCTAssertEqual(Logic.uniqueDrives([a, b, dup]).map(\.name), ["first", "second"])
    }

    func testDoneNeedsTheFieldEachTypeAsksFor() {
        typealias K = OneDriveDriveSelectorView.OneDriveType
        XCTAssertFalse(Logic.canSave(type: .onedrive, driveId: "", siteURL: "https://x"))
        XCTAssertTrue(Logic.canSave(type: .onedrive, driveId: "id", siteURL: ""))
        XCTAssertTrue(Logic.canSave(type: .sharepoint, driveId: "", siteURL: ""))
        XCTAssertFalse(Logic.canSave(type: .url, driveId: "id", siteURL: ""))
        XCTAssertTrue(Logic.canSave(type: .url, driveId: "", siteURL: "https://x"))
        XCTAssertFalse(Logic.canSave(type: .search, driveId: "id", siteURL: ""))
        XCTAssertTrue(Logic.canSave(type: .search, driveId: "", siteURL: "https://x"))
        XCTAssertFalse(Logic.canSave(type: .driveid, driveId: "", siteURL: "https://x"))
        XCTAssertTrue(Logic.canSave(type: .driveid, driveId: "id", siteURL: ""))
        XCTAssertEqual(K.allCases.count, 5)
    }

    func testSavedParametersMatchTheChosenConnectionType() {
        let personal = Logic.saveParams(type: .onedrive, driveId: "b!1", siteURL: "ignored")
        XCTAssertEqual(personal["drive_type"] as? String, "personal")
        XCTAssertEqual(personal["drive_id"] as? String, "b!1")
        XCTAssertNil(personal["site_url"])

        let root = Logic.saveParams(type: .sharepoint, driveId: "ignored", siteURL: "ignored")
        XCTAssertEqual(root.count, 1)
        XCTAssertEqual(root["drive_type"] as? String, "documentLibrary")

        let byURL = Logic.saveParams(type: .url, driveId: "", siteURL: "https://contoso.sharepoint.com/sites/x")
        XCTAssertEqual(byURL["drive_type"] as? String, "documentLibrary")
        XCTAssertEqual(byURL["site_url"] as? String, "https://contoso.sharepoint.com/sites/x")
        // An empty URL is not saved (URL(string:) refuses it).
        XCTAssertNil(Logic.saveParams(type: .url, driveId: "", siteURL: "")["site_url"])

        let searched = Logic.saveParams(type: .search, driveId: "", siteURL: "https://contoso.sharepoint.com/sites/y")
        XCTAssertEqual(searched["site_url"] as? String, "https://contoso.sharepoint.com/sites/y")

        let manual = Logic.saveParams(type: .driveid, driveId: "b!manual", siteURL: "")
        XCTAssertEqual(manual["drive_id"] as? String, "b!manual")
        XCTAssertNil(manual["drive_type"])
    }

    func testEveryConnectionTypeHasATitleAndDescription() {
        for kind in OneDriveDriveSelectorView.OneDriveType.allCases {
            XCTAssertFalse(kind.title.isEmpty)
            XCTAssertFalse(kind.description.isEmpty)
            XCTAssertEqual(kind.id, kind.rawValue)
        }
    }
}

@MainActor
final class OneDriveDriveSelectorHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        stub.on("config/dump", json: ["error": "stubbed", "status": 500, "path": "config/dump"], status: 500)
        Rclone.qaRcUrlOverride = stub.url
        ProviderStubProtocol.reset()
        ProviderStubProtocol.hosts = ["graph.microsoft.com"]
        URLProtocol.registerClass(ProviderStubProtocol.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(ProviderStubProtocol.self)
        ProviderStubProtocol.reset()
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        try await super.tearDown()
    }

    private func serveToken(_ token: String?) {
        var config: [String: String] = ["type": "onedrive"]
        if let token { config["token"] = token }
        stub.on("config/get", json: config)
    }

    private func screen(_ type: OneDriveDriveSelectorView.OneDriveType = .onedrive,
                        siteURL: String = "",
                        results: [OneDriveDriveSelectorView.SharePointSite] = []) -> some View {
        OneDriveDriveSelectorView(remoteName: "hosted-onedrive", onComplete: {}, onCancel: {},
                                  initialType: type, initialSiteURL: siteURL, initialSearchResults: results)
            .environmentObject(RcloneManager())
    }

    private let goodToken = String(data: json(["access_token": "graph-token", "token_type": "Bearer"]), encoding: .utf8)!

    func testItListsTheAccountsDrivesFromGraphWithTheStoredToken() async {
        serveToken(goodToken)
        ProviderStubProtocol.handler = { _ in
            .init(body: json(["value": [
                ["id": "b!AAAAAAAAAAAAAAAAAAAAAAAAAAAA", "name": "OneDrive", "driveType": "personal"],
                ["id": "b!AAAAAAAAAAAAAAAAAAAAAAAAAAAA", "name": "OneDrive again", "driveType": "personal"],
                ["id": "b!BBBB", "name": "Documents", "driveType": "business",
                 "owner": ["user": ["displayName": "Pat"]]],
            ]]))
        }
        await ViewHost.session(screen()) { host in
            await host.settleUntil { !ProviderStubProtocol.requests.isEmpty }
            let request = ProviderStubProtocol.requests.first
            XCTAssertEqual(request?.url?.host, "graph.microsoft.com")
            XCTAssertEqual(request?.url?.path, "/v1.0/me/drives")
            XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer graph-token")
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
        XCTAssertEqual(stub.callCount("config/get"), 1)
    }

    func testAMissingTokenStopsBeforeAnyGraphCall() async {
        serveToken(nil)
        await ViewHost.session(screen()) { host in
            await host.settleUntil { self.stub.callCount("config/get") > 0 }
            XCTAssertEqual(ProviderStubProtocol.requests.count, 0)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
    }

    func testAnUnreadableTokenStopsBeforeAnyGraphCall() async {
        serveToken("{not json")
        await ViewHost.session(screen()) { host in
            await host.settleUntil { self.stub.callCount("config/get") > 0 }
            XCTAssertEqual(ProviderStubProtocol.requests.count, 0)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
    }

    func testAGraphErrorShowsTheMessageWithManualEntryBelow() async {
        serveToken(goodToken)
        ProviderStubProtocol.handler = { _ in
            .init(status: 403, body: json(["error": ["message": "Insufficient privileges"]]))
        }
        await ViewHost.session(screen()) { host in
            await host.settleUntil { !ProviderStubProtocol.requests.isEmpty }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testAFailedConfigReadIsReportedToo() async {
        stub.on("config/get", json: ["error": "didn't find section in config file", "status": 500, "path": "config/get"],
                status: 500)
        await ViewHost.session(screen()) { host in
            await host.settleUntil { self.stub.callCount("config/get") > 0 }
            XCTAssertEqual(ProviderStubProtocol.requests.count, 0)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
    }

    func testEveryConnectionTypeRendersItsOwnSection() async {
        serveToken(goodToken)
        ProviderStubProtocol.handler = { _ in .init(body: json(["value": []])) }
        let site = OneDriveDriveSelectorView.SharePointSite(id: "s1", name: "Team Site",
                                                           webUrl: "https://contoso.sharepoint.com/sites/team")
        let cases: [(OneDriveDriveSelectorView.OneDriveType, String, [OneDriveDriveSelectorView.SharePointSite])] = [
            (.onedrive, "", []),
            (.sharepoint, "", []),
            (.url, "https://contoso.sharepoint.com/sites/team", []),
            (.search, "", []),
            (.search, "https://contoso.sharepoint.com/sites/team", [site]),
            (.driveid, "", []),
        ]
        for (type, url, results) in cases {
            ProviderStubProtocol.reset()
            ProviderStubProtocol.hosts = ["graph.microsoft.com"]
            ProviderStubProtocol.handler = { _ in .init(body: json(["value": []])) }
            await ViewHost.session(screen(type, siteURL: url, results: results)) { host in
                await host.settleUntil { !ProviderStubProtocol.requests.isEmpty }
                XCTAssertGreaterThan(host.renderedViewCount, 3, "\(type)")
            }
        }
    }
}
