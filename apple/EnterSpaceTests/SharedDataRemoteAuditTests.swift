//
//  SharedDataRemoteAuditTests.swift
//  EnterSpaceTests
//
//  How the app decides a remote "bottoms out on this device" (which keeps it
//  out of the File Provider) and which Google remotes still ride on rclone's
//  shared OAuth credentials: the pure config walkers, and the two cached audits
//  that read rclone's DECRYPTED config (`config/dump`) from the hermetic RC.
//  The RC server's conf file is pointed at a temp file, so the user's own
//  `<group>/Documents/rclone.conf` is never statted or read.
//

import XCTest
@testable import EnterSpace

final class SharedDataRemoteChainTests: XCTestCase {

    private let sample = """
    [Local]
    type = alias
    remote = /Users/me/Docs

    [Spaced]
    type = alias
    remote = \"\"\"/Users/me/My Docs\"\"\"

    [ViaAlias]
    type = alias
    remote = Local:sub

    [Vault]
    type = crypt
    remote = ViaAlias:enc
    password = x

    [BareCrypt]
    type = crypt
    remote = /Volumes/x

    [Cloud]
    type = s3
    provider = AWS

    [CloudCrypt]
    type = crypt
    remote = Cloud:bucket

    [LoopA]
    type = alias
    remote = LoopB:

    [LoopB]
    type = alias
    remote = LoopA:

    [Dangling]
    type = alias
    remote = Nowhere:x

    [NoType]
    remote = /x

    [Web]
    type = webdav
    url = https://example.com/dav?a=b
    """

    private var sections: [String: [String: String]] { SharedData.parseRemoteSections(sample) }

    func testSectionsAreParsedWithKeysAndValues() {
        XCTAssertEqual(Set(sections.keys), ["Local", "Spaced", "ViaAlias", "Vault", "BareCrypt", "Cloud",
                                            "CloudCrypt", "LoopA", "LoopB", "Dangling", "NoType", "Web"])
        XCTAssertEqual(sections["Local"]?["type"], "alias")
        XCTAssertEqual(sections["Local"]?["remote"], "/Users/me/Docs")
        XCTAssertEqual(sections["Web"]?["url"], "https://example.com/dav?a=b", "only the FIRST = splits key from value")
        XCTAssertEqual(sections["Vault"]?["password"], "x")
    }

    func testKeysBeforeAnySectionAreIgnored() {
        let parsed = SharedData.parseRemoteSections("stray = 1\n[a]\ntype = local\n")
        XCTAssertEqual(parsed, ["a": ["type": "local"]])
    }

    func testTheTypeOfANamedSectionIsFound() {
        XCTAssertEqual(SharedData.parseRemoteType(from: sample, remoteName: "Cloud"), "s3")
        XCTAssertEqual(SharedData.parseRemoteType(from: sample, remoteName: "Vault"), "crypt")
        XCTAssertNil(SharedData.parseRemoteType(from: sample, remoteName: "Missing"))
        XCTAssertNil(SharedData.parseRemoteType(from: sample, remoteName: "NoType"))
    }

    func testChainsThatBottomOutOnADeviceFolderAreLocal() {
        let s = sections
        for name in ["Local", "Spaced", "ViaAlias", "Vault", "BareCrypt"] {
            XCTAssertTrue(SharedData.remoteChainsToLocalPath(name, in: s), name)
        }
    }

    func testCloudDanglingAndLoopingChainsAreNotLocal() {
        let s = sections
        for name in ["Cloud", "CloudCrypt", "LoopA", "LoopB", "Dangling", "NoType", "Web", "Unknown"] {
            XCTAssertFalse(SharedData.remoteChainsToLocalPath(name, in: s), name)
        }
    }
}

/// The two audits read `config/dump` from the harness's RC and cache the answer.
final class SharedDataAuditRefreshTests: HermeticRCTestCase {

    private var stores: TestSharedStores!
    private var confStub: URL?

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        SharedData.resetAuditCachesForTesting()
        confStub = harness.root.appendingPathComponent("rcserver-\(UUID().uuidString.prefix(8)).conf")
        SharedData.testRcServerConfURL = confStub
    }

    override func tearDown() async throws {
        SharedData.testRcServerConfURL = nil
        if let confStub { try? FileManager.default.removeItem(at: confStub) }
        stores?.uninstall()
        harness.resetConfigFile()
        try await super.tearDown()
    }

    /// Run `body`, then wait for the audit's "I changed" notification.
    private func awaitNotification(_ name: Notification.Name, _ body: () -> Void) {
        let posted = expectation(forNotification: name, object: nil)
        body()
        wait(for: [posted], timeout: 30)
    }

    func testGoogleAuditFlagsDriveAndPhotosRemotesWithoutTheirOwnCredentials() throws {
        let extra = """

        [g_default]
        type = drive

        [g_blank_secret]
        type = drive
        client_id = abc
        client_secret =

        [g_own]
        type = drive
        client_id = abc
        client_secret = def

        [photos_default]
        type = google photos
        """
        try (harness.configText + extra).write(to: harness.confURL, atomically: true, encoding: .utf8)
        harness.reloadConfig()

        awaitNotification(SharedData.googleCredAuditUpdated) { SharedData.refreshGoogleCredentialAudit() }
        XCTAssertEqual(SharedData.googleRemotesMissingOwnCredentials(),
                       ["g_default", "g_blank_secret", "photos_default"])

        // Every remote may host a file-request link; the extension reads this cache.
        XCTAssertTrue(SharedData.supportsFileRequestsCached(remote: "g_own"), "g_own")
        XCTAssertTrue(SharedData.supportsFileRequestsCached(remote: "qa_local"), "qa_local")
        XCTAssertFalse(SharedData.supportsFileRequestsCached(remote: "never_configured"))

        // A saved-but-not-yet-granted remote still counts until its OAuth completes.
        SharedData.setGoogleReauthPending("g_own", true)
        XCTAssertEqual(SharedData.googleReauthPendingRemotes(), ["g_own"])
        XCTAssertTrue(SharedData.googleRemotesMissingOwnCredentials().contains("g_own"), "pending counts")
        SharedData.setGoogleReauthPending("g_own", false)
        XCTAssertTrue(SharedData.googleReauthPendingRemotes().isEmpty, "pending cleared")
        // Those two calls each post the audit's notification from the main queue;
        // let them land so they cannot satisfy the wait below.
        let flushed = expectation(description: "main queue drained")
        DispatchQueue.main.async { flushed.fulfill() }
        wait(for: [flushed], timeout: 5)

        // Back to the plain harness config: the cache empties again.
        harness.resetConfigFile()
        awaitNotification(SharedData.googleCredAuditUpdated) { SharedData.refreshGoogleCredentialAudit() }
        XCTAssertTrue(SharedData.googleRemotesMissingOwnCredentials().isEmpty, "\(SharedData.googleRemotesMissingOwnCredentials())")
    }

    func testLocalPathAuditReadsTheDecryptedConfigAndFollowsTheConfFile() throws {
        let confStub = try XCTUnwrap(self.confStub)
        // A plaintext stub conf the fallback can parse while the audit is cold.
        try "[stub_local]\ntype = alias\nremote = /tmp/stub\n\n[stub_cloud]\ntype = s3\n"
            .write(to: confStub, atomically: true, encoding: .utf8)

        // Cold cache: answered from the plaintext stub, refresh kicked off.
        var firstAnswer = false
        awaitNotification(SharedData.localPathAuditUpdated) {
            firstAnswer = SharedData.remotePointsToLocalPath("stub_local")
        }
        XCTAssertTrue(firstAnswer, "a plaintext conf is parsed directly until the audit lands")

        // Warm cache: the DECRYPTED config (the harness's) is the authority now.
        XCTAssertTrue(SharedData.remotePointsToLocalPath("qa_local"), "alias onto a temp folder")
        XCTAssertTrue(SharedData.remotePointsToLocalPath("qa_exact"), "crypt over a temp folder")
        XCTAssertFalse(SharedData.remotePointsToLocalPath("qa_s3"), "an S3 remote is not local")
        XCTAssertFalse(SharedData.remotePointsToLocalPath("stub_local"),
                       "the cache answers; the stub file is no longer consulted")

        // An encrypted conf cannot be parsed: a cold cache serves the last answer.
        try "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nabcdef\n"
            .write(to: confStub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: confStub.path)
        // The conf changed underneath the cache, so the next read re-audits; give
        // the decrypted config something new so the audit has a change to announce.
        try (harness.configText + "\n[qa_extra]\ntype = alias\nremote = \(harness.localDir.path)\n")
            .write(to: harness.confURL, atomically: true, encoding: .utf8)
        harness.reloadConfig()
        awaitNotification(SharedData.localPathAuditUpdated) {
            XCTAssertTrue(SharedData.remotePointsToLocalPath("qa_local"),
                          "encrypted file: the previous answer is served while the re-audit runs")
        }
        XCTAssertTrue(SharedData.remotePointsToLocalPath("qa_extra"))
    }
}
