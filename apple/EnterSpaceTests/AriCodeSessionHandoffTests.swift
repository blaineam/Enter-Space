//
//  AriCodeSessionHandoffTests.swift
//  EnterSpaceTests
//
//  "Open in Ari Code Session": the URL handed to Ari, the volume path a remote
//  folder resolves to, and the two states in which a remote folder has no
//  path to hand over. Pure functions; no mount, no Ari.
//

import XCTest
@testable import EnterSpace

final class AriCodeSessionHandoffTests: XCTestCase {

    // MARK: URL

    func testURLCarriesTheFolderAsAFileURLInTheQuery() throws {
        let url = try XCTUnwrap(AriCodeSessionHandoff.url(forFolderAt: "/Volumes/Enter Space/NAS/my site"))
        XCTAssertEqual(url.scheme, "ari")
        XCTAssertEqual(url.host, "code-session")
        let item = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "folder" })
        let folder = try XCTUnwrap(URL(string: try XCTUnwrap(item.value)))
        XCTAssertTrue(folder.isFileURL)
        XCTAssertEqual(folder.path, "/Volumes/Enter Space/NAS/my site")
        XCTAssertTrue(folder.hasDirectoryPath, "Ari treats the target as a directory")
    }

    func testURLSurvivesCharactersThatBreakABarePath() throws {
        for name in ["a&b", "c#d", "100% done", "Ünïcödé 日本"] {
            let url = try XCTUnwrap(AriCodeSessionHandoff.url(forFolderAt: "/tmp/\(name)"), name)
            let value = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, name)
            XCTAssertEqual(URL(string: value)?.path, "/tmp/\(name)", name)
        }
    }

    // MARK: Volume path

    func testRemoteFolderResolvesUnderTheRemotesShownName() {
        let location = AriCodeSessionHandoff.volumeLocation(
            remote: "NAS", remotePath: "sites/blog",
            mountPath: "/Volumes/Enter Space", mountedRemotes: ["B2", "NAS"])
        XCTAssertEqual(location, .path("/Volumes/Enter Space/NAS/sites/blog"))
    }

    func testLeadingSlashAndRootAreHandled() {
        XCTAssertEqual(AriCodeSessionHandoff.volumeLocation(remote: "NAS", remotePath: "/sites/blog/",
                                                            mountPath: "/Volumes/Enter Space", mountedRemotes: ["NAS"]),
                       .path("/Volumes/Enter Space/NAS/sites/blog"))
        XCTAssertEqual(AriCodeSessionHandoff.volumeLocation(remote: "NAS", remotePath: "",
                                                            mountPath: "/Volumes/Enter Space", mountedRemotes: ["NAS"]),
                       .path("/Volumes/Enter Space/NAS"), "the remote's root is the remote's folder")
        XCTAssertEqual(AriCodeSessionHandoff.volumeLocation(remote: "NAS", remotePath: "/",
                                                            mountPath: "/Volumes/Enter Space", mountedRemotes: ["NAS"]),
                       .path("/Volumes/Enter Space/NAS"))
    }

    func testDeviceScopedRemoteUsesTheFolderNameTheVolumeShows() {
        // The module strips `__device_<id>__`; the handoff must agree with it
        // or the path points at a folder that does not exist.
        let internalName = "__device_A97A1234-0000__Securely-Encrypted"
        let location = AriCodeSessionHandoff.volumeLocation(
            remote: internalName, remotePath: "docs",
            mountPath: "/Volumes/Enter Space", mountedRemotes: ["B2", internalName])
        let shown = RemoteDisplayNames.mapping(for: ["B2", internalName]).displayName(for: internalName)
        XCTAssertEqual(location, .path("/Volumes/Enter Space/\(shown)/docs"))
        XCTAssertEqual(shown, "Securely-Encrypted")
    }

    func testUnmountedVolumeAndAbsentRemoteExplainThemselves() {
        let unmounted = AriCodeSessionHandoff.volumeLocation(remote: "NAS", remotePath: "x",
                                                             mountPath: nil, mountedRemotes: [])
        XCTAssertEqual(unmounted, .volumeNotMounted)
        XCTAssertNotNil(AriCodeSessionHandoff.explanation(for: unmounted))

        let absent = AriCodeSessionHandoff.volumeLocation(remote: "__device_1__Photos", remotePath: "x",
                                                          mountPath: "/Volumes/Enter Space", mountedRemotes: ["NAS"])
        XCTAssertEqual(absent, .remoteNotOnVolume("Photos"))
        XCTAssertTrue(AriCodeSessionHandoff.explanation(for: absent)!.contains("Photos"))

        XCTAssertNil(AriCodeSessionHandoff.explanation(for: .path("/Volumes/Enter Space/NAS/x")))
    }
}
