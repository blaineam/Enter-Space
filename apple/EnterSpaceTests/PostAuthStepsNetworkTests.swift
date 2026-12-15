//
//  PostAuthStepsNetworkTests.swift
//  EnterSpaceTests
//
//  The post-OAuth selection steps (Google Shared Drives, OneDrive drives, Zoho
//  teams/workspaces, Jottacloud login-token exchange / devices / mountpoints)
//  against a scripted URLProtocol: requests for the providers' API hosts are
//  answered from canned responses and every request the step made is recorded,
//  so the tests assert on the auth header, URL, paging and parsing. The remote
//  config (token, user, region) comes from the hermetic harness's temp
//  rclone.conf, read back through the real `RcloneManager.getRemoteConfig`.
//  No request ever leaves the machine: hosts outside the stub's list are not
//  claimed, and the stubbed hosts are answered locally.
//

import XCTest
@testable import EnterSpace

/// Scripted answers for the providers' API hosts. Registered globally, so it
/// claims ONLY the hosts in `hosts` and leaves loopback RC traffic alone.
private func jsonData(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

final class ProviderStubProtocol: URLProtocol, @unchecked Sendable {
    struct Reply { var status = 200; var body = Data(); var headers: [String: String] = [:] }

    nonisolated(unsafe) static var hosts: Set<String> = []
    nonisolated(unsafe) static var handler: ((URLRequest) -> Reply)?
    nonisolated(unsafe) private static var recorded: [URLRequest] = []
    private static let lock = NSLock()

    static var requests: [URLRequest] { lock.withLock { recorded } }
    static func reset() { lock.withLock { recorded.removeAll() }; handler = nil; hosts = [] }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return hosts.contains(host)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var req = request
        // URLSession drops httpBody into a stream for POSTs; capture it for assertions.
        if req.httpBody == nil, let stream = req.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            req.httpBody = data
        }
        Self.lock.withLock { Self.recorded.append(req) }
        let reply = Self.handler?(req) ?? Reply(status: 404)
        let response = HTTPURLResponse(url: req.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class PostAuthStepsNetworkTests: HermeticRCTestCase {

    private var manager: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        manager = RcloneManager()
        URLProtocol.registerClass(ProviderStubProtocol.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(ProviderStubProtocol.self)
        ProviderStubProtocol.reset()
        harness.resetConfigFile()
        manager = nil
        try await super.tearDown()
    }

    /// Adds a section to the harness conf (alias type: rclone's `config/get`
    /// returns the raw keys) and reloads it.
    private func addRemote(_ name: String, _ keys: [String: String]) throws {
        var text = harness.configText + "\n[\(name)]\ntype = alias\nremote = \(harness.localDir.path)\n"
        for (k, v) in keys { text += "\(k) = \(v)\n" }
        try text.write(to: harness.confURL, atomically: true, encoding: .utf8)
        harness.reloadConfig()
    }

    private func tokenJSON(_ access: String = "AT-123") -> String { #"{"access_token":"\#(access)","token_type":"Bearer"}"# }


    private func stub(hosts: Set<String>, _ handler: @escaping (URLRequest) -> ProviderStubProtocol.Reply) {
        ProviderStubProtocol.hosts = hosts
        ProviderStubProtocol.handler = handler
    }

    // MARK: - Google Drive

    func testGoogleSharedDrivesFollowsPagingAndSendsTheBearerToken() async throws {
        try addRemote("qa_gdrive", ["token": tokenJSON("g-token")])
        stub(hosts: ["www.googleapis.com"]) { req in
            if req.url?.query?.contains("pageToken=P2") == true {
                return .init(body: jsonData(["drives": [["id": "d3", "name": "Ops"]]]))
            }
            return .init(body: jsonData(["drives": [["id": "d1", "name": "Eng"], ["id": "d2", "name": "Design"]], "nextPageToken": "P2"]))
        }
        let options = try await GoogleDriveSharedDriveStep().loadOptions(remoteName: "qa_gdrive", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(options.map(\.id), ["d1", "d2", "d3"])
        XCTAssertEqual(options.map(\.title), ["Eng", "Design", "Ops"])
        XCTAssertTrue(options.allSatisfy { $0.subtitle == "Shared Drive" })
        let reqs = ProviderStubProtocol.requests
        XCTAssertEqual(reqs.count, 2)
        XCTAssertEqual(reqs[0].value(forHTTPHeaderField: "Authorization"), "Bearer g-token")
        XCTAssertTrue(reqs[0].url?.absoluteString.contains("pageSize=100") ?? false)
    }

    func testGoogleSharedDrivesTreatsForbiddenAsNoSharedDrives() async throws {
        try addRemote("qa_gdrive", ["token": tokenJSON()])
        stub(hosts: ["www.googleapis.com"]) { _ in .init(status: 403) }
        let options = try await GoogleDriveSharedDriveStep().loadOptions(remoteName: "qa_gdrive", rcloneManager: manager, previousSelections: [:])
        XCTAssertTrue(options.isEmpty)
    }

    func testStepsRefuseARemoteWithoutAnOAuthToken() async throws {
        try addRemote("qa_notoken", ["user": "alice"])
        func message(_ step: some PostAuthConfigStep) async -> String? {
            do { _ = try await step.loadOptions(remoteName: "qa_notoken", rcloneManager: manager, previousSelections: [:]); return nil }
            catch { return error.localizedDescription }
        }
        let g = await message(GoogleDriveSharedDriveStep())
        XCTAssertTrue(g?.contains("OAuth token") ?? false, g ?? "nil")
        let o = await message(OneDriveDriveSelectionStep())
        XCTAssertTrue(o?.contains("OAuth token") ?? false, o ?? "nil")
        let z = await message(ZohoTeamStep())
        XCTAssertTrue(z?.contains("OAuth token") ?? false, z ?? "nil")
        let zw = await message(ZohoWorkspaceStep())
        XCTAssertTrue(zw?.contains("OAuth token") ?? false, zw ?? "nil")
        XCTAssertTrue(ProviderStubProtocol.requests.isEmpty)
    }

    // MARK: - OneDrive

    func testOneDriveListsDrivesDedupesAndDescribesOwners() async throws {
        try addRemote("qa_od", ["token": tokenJSON("od-token")])
        stub(hosts: ["graph.microsoft.com"]) { _ in
            .init(body: jsonData(["value": [
                ["id": "b!1", "name": "OneDrive", "driveType": "business", "owner": ["user": ["displayName": "Ada"]]],
                ["id": "b!1", "name": "OneDrive dup", "driveType": "business"],
                ["id": "b!2", "name": "Docs", "driveType": "documentLibrary"],
                ["name": "no id"]
            ]]))
        }
        let options = try await OneDriveDriveSelectionStep().loadOptions(remoteName: "qa_od", rcloneManager: manager,
                                                                         previousSelections: ["onedrive_drive_type": "business"])
        XCTAssertEqual(options.map(\.id), ["b!1", "b!2"])
        XCTAssertEqual(options.first?.subtitle, "business - Ada")
        XCTAssertEqual(options.last?.subtitle, "documentLibrary")
        let req = try XCTUnwrap(ProviderStubProtocol.requests.first)
        XCTAssertEqual(req.url?.absoluteString, "https://graph.microsoft.com/v1.0/me/drives")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer od-token")
    }

    func testOneDriveManualModesNeedNoNetwork() async throws {
        try addRemote("qa_od", ["token": tokenJSON()])
        stub(hosts: ["graph.microsoft.com"]) { _ in .init(status: 500) }
        for mode in ["search", "documentLibrary", "driveid"] {
            let options = try await OneDriveDriveSelectionStep().loadOptions(remoteName: "qa_od", rcloneManager: manager,
                                                                             previousSelections: ["onedrive_drive_type": mode])
            XCTAssertTrue(options.isEmpty, mode)
        }
        XCTAssertTrue(ProviderStubProtocol.requests.isEmpty)
    }

    func testOneDriveReportsHTTPAndParseFailures() async throws {
        try addRemote("qa_od", ["token": tokenJSON()])
        stub(hosts: ["graph.microsoft.com"]) { _ in .init(status: 401) }
        do {
            _ = try await OneDriveDriveSelectionStep().loadOptions(remoteName: "qa_od", rcloneManager: manager, previousSelections: [:])
            XCTFail("401 must throw")
        } catch { XCTAssertEqual(error.localizedDescription, "Failed to fetch drives") }
        stub(hosts: ["graph.microsoft.com"]) { _ in .init(body: Data("{}".utf8)) }
        do {
            _ = try await OneDriveDriveSelectionStep().loadOptions(remoteName: "qa_od", rcloneManager: manager, previousSelections: [:])
            XCTFail("missing value array must throw")
        } catch { XCTAssertEqual(error.localizedDescription, "Failed to parse drives response") }
    }

    func testOneDriveDriveTypeChoicesAreStatic() async throws {
        let options = try await OneDriveDriveTypeStep().loadOptions(remoteName: "x", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(options.map(\.id), ["personal", "business", "documentLibrary", "search", "driveid"])
    }

    // MARK: - Zoho

    func testZohoTeamsUseTheRegionFromTheTokenURL() async throws {
        try addRemote("qa_zoho", ["token": tokenJSON("z-token"), "token_url": "https://accounts.zoho.eu/oauth/v2/token"])
        stub(hosts: ["workdrive.zoho.eu"]) { req in
            if req.url?.path == "/api/v1/users/me" { return .init(body: jsonData(["data": ["id": "ZU1"]])) }
            if req.url?.path == "/api/v1/users/ZU1/teams" {
                return .init(body: jsonData(["data": [["id": "T1", "attributes": ["name": "Acme"]], ["id": "T2"]]]))
            }
            return .init(status: 404)
        }
        let options = try await ZohoTeamStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(options.map(\.id), ["T1"], "a team without a name is skipped")
        XCTAssertEqual(options.first?.title, "Acme")
        let reqs = ProviderStubProtocol.requests
        XCTAssertEqual(reqs.map { $0.url?.path }, ["/api/v1/users/me", "/api/v1/users/ZU1/teams"])
        XCTAssertEqual(reqs[0].value(forHTTPHeaderField: "Authorization"), "Zoho-oauthtoken z-token")
    }

    func testZohoRegionMapping() async throws {
        let cases: [(String, String)] = [("zoho.in", "in"), ("zoho.com.au", "com.au"), ("zoho.jp", "jp"), ("zoho.com.cn", "com.cn"), ("zoho.com", "com")]
        for (host, region) in cases {
            try addRemote("qa_zoho", ["token": tokenJSON(), "token_url": "https://accounts.\(host)/oauth/v2/token"])
            stub(hosts: ["workdrive.zoho.\(region)"]) { _ in .init(status: 500) }
            _ = try? await ZohoTeamStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:])
            XCTAssertEqual(ProviderStubProtocol.requests.first?.url?.host, "workdrive.zoho.\(region)", host)
            ProviderStubProtocol.reset()
        }
        try addRemote("qa_zoho", ["token": tokenJSON()])
        stub(hosts: ["workdrive.zoho.com"]) { _ in .init(status: 500) }
        _ = try? await ZohoTeamStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(ProviderStubProtocol.requests.first?.url?.host, "workdrive.zoho.com", "no token_url defaults to the US region")
    }

    func testZohoUserInfoFailures() async throws {
        try addRemote("qa_zoho", ["token": tokenJSON()])
        stub(hosts: ["workdrive.zoho.com"]) { _ in .init(status: 401) }
        do { _ = try await ZohoTeamStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Failed to fetch user info from Zoho") }
        stub(hosts: ["workdrive.zoho.com"]) { _ in .init(body: jsonData(["data": [:]])) }
        do { _ = try await ZohoTeamStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Failed to parse Zoho user info") }
    }

    func testZohoWorkspacesNeedATeamAndParseNames() async throws {
        try addRemote("qa_zoho", ["token": tokenJSON()])
        do { _ = try await ZohoWorkspaceStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: [:]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("No team selected")) }

        stub(hosts: ["workdrive.zoho.com"]) { req in
            if req.url?.path != "/api/v1/teams/TEAM9/workspaces" { return .init(status: 404) }
            return .init(body: jsonData(["data": [["id": "W1", "attributes": ["name": "Marketing"]], ["id": "W2", "attributes": [:]]]]))
        }
        let options = try await ZohoWorkspaceStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager,
                                                                previousSelections: ["zoho_team": "TEAM9"])
        XCTAssertEqual(options.map(\.id), ["W1"])
        XCTAssertEqual(options.first?.subtitle, "Workspace")

        stub(hosts: ["workdrive.zoho.com"]) { _ in .init(status: 500) }
        do { _ = try await ZohoWorkspaceStep().loadOptions(remoteName: "qa_zoho", rcloneManager: manager, previousSelections: ["zoho_team": "T"]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Failed to fetch workspaces from Zoho") }
    }

    // MARK: - Jottacloud

    private static let deviceXML = """
    <user><devices>
      <device><name>Jotta</name><type>JOTTA</type></device>
      <device><name>MacBook</name><display_name>Ada's MacBook</display_name><type>LAPTOP</type></device>
      <device><name>Pixel</name><type>ANDROID</type></device>
      <device><name>Odd</name><type>TOASTER</type></device>
      <device><type>JOTTA</type></device>
    </devices></user>
    """

    func testJottacloudDevicesAreParsedWithDescriptiveSubtitles() async throws {
        try addRemote("qa_jotta", ["token": tokenJSON("j-token"), "user": "ada"])
        let xml = Self.deviceXML
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(body: Data(xml.utf8)) }
        let options = try await JottacloudDeviceStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(options.map(\.id), ["Jotta", "MacBook", "Pixel", "Odd"], "a device with no name is skipped")
        XCTAssertEqual(options.map(\.subtitle), ["Cloud archive", "Computer: Ada's MacBook", "Mobile: Pixel", "TOASTER"])
        XCTAssertEqual(options[1].title, "Ada's MacBook")
        let req = try XCTUnwrap(ProviderStubProtocol.requests.first)
        XCTAssertEqual(req.url?.absoluteString, "https://jfs.jottacloud.com/jfs/ada")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer j-token")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/xml")
    }

    func testJottacloudDevicesFallBackToTheDefaultWhenNoneListed() async throws {
        try addRemote("qa_jotta", ["token": tokenJSON(), "username": "ada"])
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(body: Data("<user/>".utf8)) }
        let options = try await JottacloudDeviceStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(options.map(\.id), ["Jotta"])
    }

    func testJottacloudDeviceErrors() async throws {
        try addRemote("qa_nouser", ["token": tokenJSON()])
        do { _ = try await JottacloudDeviceStep().loadOptions(remoteName: "qa_nouser", rcloneManager: manager, previousSelections: [:]); XCTFail() }
        catch { XCTAssertTrue(error.localizedDescription.contains("No username")) }
        try addRemote("qa_jotta", ["token": tokenJSON(), "user": "ada"])
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(status: 500) }
        do { _ = try await JottacloudDeviceStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: [:]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Failed to fetch devices from Jottacloud") }
    }

    func testJottacloudMountpointsParseOrFallBack() async throws {
        try addRemote("qa_jotta", ["token": tokenJSON(), "user": "ada"])
        let xml = "<device><mountPoints><mountPoint><name>Archive</name></mountPoint><mountPoint><name>Trash</name></mountPoint><mountPoint><name>Custom</name></mountPoint><mountPoint><name></name></mountPoint></mountPoints></device>"
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(body: Data(xml.utf8)) }
        let options = try await JottacloudMountpointStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager,
                                                                      previousSelections: ["jottacloud_device": "My Laptop"])
        XCTAssertEqual(options.map(\.id), ["Archive", "Trash", "Custom"])
        XCTAssertEqual(options.map(\.subtitle), ["Main storage area (default)", "Deleted files", "Mountpoint"])
        XCTAssertEqual(ProviderStubProtocol.requests.first?.url?.absoluteString, "https://jfs.jottacloud.com/jfs/ada/My%20Laptop")

        // The built-in device falls back to its known mountpoints on a server error or an empty answer.
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(status: 503) }
        let fallback = try await JottacloudMountpointStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(fallback.map(\.id), ["Archive", "Sync", "Backup", "Latest", "Shared"])
        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(body: Data("<device/>".utf8)) }
        let empty = try await JottacloudMountpointStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: [:])
        XCTAssertEqual(empty.count, 5)

        stub(hosts: ["jfs.jottacloud.com"]) { _ in .init(status: 503) }
        do { _ = try await JottacloudMountpointStep().loadOptions(remoteName: "qa_jotta", rcloneManager: manager, previousSelections: ["jottacloud_device": "Other"]); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Failed to fetch mountpoints from Jottacloud") }
    }

    func testJottacloudTokenStepLoadsNothing() async throws {
        let options = try await JottacloudTokenStep().loadOptions(remoteName: "x", rcloneManager: manager, previousSelections: [:])
        XCTAssertTrue(options.isEmpty)
    }

    // MARK: - Jottacloud token exchange

    private func loginToken(wellKnown: String, user: String = "ada", authToken: String = "AUTH+/=") -> String {
        let payload = jsonData(["username": user, "realm": "jottacloud", "well_known_link": wellKnown, "auth_token": authToken])
        // rclone uses unpadded base64url.
        return payload.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testJottacloudTokenExchangeProducesAnRcloneTokenBlob() async throws {
        stub(hosts: ["id.jottacloud.test"]) { req in
            if req.url?.path == "/.well-known/openid-configuration" {
                return .init(body: jsonData(["token_endpoint": "https://id.jottacloud.test/token", "issuer": "x"]))
            }
            if req.url?.path == "/token" {
                return .init(body: jsonData(["access_token": "ACC", "refresh_token": "REF", "expires_in": 600, "token_type": "bearer"]))
            }
            return .init(status: 404)
        }
        let values = try await JottacloudTokenStep.exchangeToken("  " + loginToken(wellKnown: "https://id.jottacloud.test/.well-known/openid-configuration") + "\n")
        XCTAssertEqual(values["type"] as? String, "jottacloud")
        XCTAssertEqual(values["user"] as? String, "ada")
        XCTAssertEqual(values["client_id"] as? String, "jottacli")
        XCTAssertEqual(values["tokenURL"] as? String, "https://id.jottacloud.test/token")
        XCTAssertEqual(values["configVersion"] as? String, "1")
        let blob = try XCTUnwrap(values["token"] as? String)
        let token = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(blob.utf8)) as? [String: Any])
        XCTAssertEqual(token["access_token"] as? String, "ACC")
        XCTAssertEqual(token["refresh_token"] as? String, "REF")
        XCTAssertEqual(token["token_type"] as? String, "bearer")
        let expiry = try XCTUnwrap(ISO8601DateFormatter.fractional.date(from: try XCTUnwrap(token["expiry"] as? String)))
        XCTAssertEqual(expiry.timeIntervalSinceNow, 600, accuracy: 30)

        let post = try XCTUnwrap(ProviderStubProtocol.requests.last)
        XCTAssertEqual(post.httpMethod, "POST")
        let form = String(decoding: post.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(form.contains("grant_type=password"), form)
        XCTAssertTrue(form.contains("client_id=jottacli"), form)
        XCTAssertTrue(form.contains("username=ada"), form)
        XCTAssertTrue(form.contains("password=AUTH"), form)
    }

    func testJottacloudTokenExchangeRejectsBadInput() async {
        func failure(_ token: String) async -> String? {
            do { _ = try await JottacloudTokenStep.exchangeToken(token); return nil }
            catch { return error.localizedDescription }
        }
        let notBase64 = await failure("!!!not base64!!!")
        XCTAssertTrue(notBase64?.contains("Invalid login token") ?? false, notBase64 ?? "nil")
        let notJSON = await failure(Data("hello".utf8).base64EncodedString())
        XCTAssertTrue(notJSON?.contains("Failed to parse login token") ?? false, notJSON ?? "nil")

        stub(hosts: ["id.jottacloud.test"]) { _ in .init(status: 500) }
        let discovery = await failure(loginToken(wellKnown: "https://id.jottacloud.test/.well-known/openid-configuration"))
        XCTAssertEqual(discovery, "Failed to discover OAuth endpoints")

        stub(hosts: ["id.jottacloud.test"]) { req in
            req.url?.path == "/token" ? .init(status: 400, body: Data("bad grant".utf8))
                                      : .init(body: jsonData(["token_endpoint": "https://id.jottacloud.test/token"]))
        }
        let exchange = await failure(loginToken(wellKnown: "https://id.jottacloud.test/.well-known/openid-configuration"))
        XCTAssertEqual(exchange, "Token exchange failed: bad grant")
    }
}

private extension ISO8601DateFormatter {
    static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

final class JottacloudXMLParserTests: XCTestCase {
    func testDeviceParserHandlesWhitespaceAndMissingNames() {
        let xml = "<devices><device>\n <name> Jotta </name>\n <display_name>  </display_name>\n <type>JOTTA</type>\n</device><device><type>X</type></device></devices>"
        let devices = JottacloudDeviceXMLParser(data: Data(xml.utf8)).parse()
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices.first?.name, "Jotta")
        XCTAssertNil(devices.first?.displayName, "blank display names collapse to nil")
        XCTAssertEqual(devices.first?.type, "JOTTA")
    }

    func testMalformedXMLYieldsWhatWasParsedSoFar() {
        XCTAssertTrue(JottacloudDeviceXMLParser(data: Data("<<<".utf8)).parse().isEmpty)
        let partial = "<device><name>A</name><type>T</type></device><device><name>B"
        XCTAssertEqual(JottacloudDeviceXMLParser(data: Data(partial.utf8)).parse().map(\.name), ["A"])
        XCTAssertTrue(JottacloudMountpointXMLParser(data: Data("junk".utf8)).parse().isEmpty)
    }
}
