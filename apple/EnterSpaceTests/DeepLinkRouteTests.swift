//
//  DeepLinkRouteTests.swift
//  EnterSpaceTests
//
//  Pins the `enterspace://` host table: which hosts are features, which name a
//  remote, and — the case this file exists for — what happens to a host that is
//  neither.
//
//  `enterspace://syncs` used to open an empty "Remote Files - syncs" browser and
//  then raise "Your device couldn't connect to the server", because an
//  unrecognized host fell through to "this must be a remote name". Every row
//  below is asserted against a FIXED remote set rather than whatever rclone.conf
//  happens to hold, so the table is pinned on any machine.
//

import XCTest
@testable import EnterSpace

final class DeepLinkRouteTests: XCTestCase {

    /// Stands in for rclone.conf. "sync" is deliberately also a scheduled-syncs
    /// host, so the feature-vs-remote precedence is exercised, and "Home NAS"
    /// covers the percent-encoded case.
    private let remotes: Set<String> = ["B2", "Home NAS", "sync"]

    private func route(_ string: String) -> DeepLinkRoute? {
        guard let url = URL(string: string) else {
            XCTFail("could not form a URL from \(string)")
            return nil
        }
        return DeepLinkRoute.route(for: url, configuredRemotes: remotes)
    }

    // MARK: - The reported bug

    func testUnknownHostIsInertRatherThanARemoteName() {
        // The whole point: no remote is named, so nothing opens and no
        // connection is attempted.
        XCTAssertEqual(route("enterspace://not-a-real-host"), .unknownHost("not-a-real-host"))
    }

    func testBothSyncSpellingsOpenTheScheduledSyncsSurface() {
        XCTAssertEqual(route("enterspace://sync"), .scheduledSyncs)
        XCTAssertEqual(route("enterspace://syncs"), .scheduledSyncs)
        XCTAssertEqual(route("enterspace://scheduled-syncs"), .scheduledSyncs)
    }

    func testAScheduledSyncsHostWinsOverARemoteOfTheSameName() {
        // "sync" is in `remotes` above. Feature hosts are matched first, so a
        // user who happens to name a remote "sync" cannot shadow the window.
        XCTAssertEqual(route("enterspace://sync"), .scheduledSyncs)
    }

    // MARK: - Every known host

    func testShareEntryHosts() {
        for host in DeepLinkRoute.shareEntryHosts {
            XCTAssertEqual(route("enterspace://\(host)?path=/tmp/x"), .shareEntry(host: host), host)
        }
    }

    func testShareDrained() {
        XCTAssertEqual(route("enterspace://share-drained"), .shareDrained)
    }

    func testFPEActionHosts() {
        for host in DeepLinkRoute.fpeActionHosts {
            XCTAssertEqual(route("enterspace://\(host)?path=B2:/a/b"), .fpeAction(host: host), host)
        }
    }

    func testRequestFilesIsAnFPEActionOnEveryPlatform() {
        // Was known to the iOS router only; on macOS it used to be read as a
        // remote called "request-files".
        XCTAssertEqual(route("enterspace://request-files?path=B2:/a"), .fpeAction(host: "request-files"))
    }

    func testSettingsSectionHosts() {
        XCTAssertEqual(route("enterspace://bandwidth"), .settingsSection("bandwidth"))
        XCTAssertEqual(route("enterspace://offline-files"), .settingsSection("sync"))
        XCTAssertEqual(route("enterspace://settings?section=bandwidth"), .settingsSection("bandwidth"))
    }

    func testBareSettingsHostFallsBackToTheSyncSection() {
        XCTAssertEqual(route("enterspace://settings"), .settingsSection("sync"))
    }

    func testScheduledSyncDetailCarriesItsId() {
        XCTAssertEqual(
            route("enterspace://scheduled-sync?id=ABC-123"),
            .scheduledSyncDetail(id: "ABC-123"))
    }

    func testScheduledSyncWithoutAnIdIsStillTheDetailRouteNotTheWindow() {
        // Singular stays singular — the call sites decide that a missing id
        // means "do nothing", and that decision is not the table's to make.
        XCTAssertEqual(route("enterspace://scheduled-sync"), .scheduledSyncDetail(id: nil))
    }

    func testActivateOnlyHosts() {
        XCTAssertEqual(route("enterspace://"), .activate)
        XCTAssertEqual(route("enterspace://open?path=B2/a/b"), .activate)
    }

    // MARK: - Remote navigation

    func testAConfiguredRemoteRoutesToItsBrowser() {
        XCTAssertEqual(route("enterspace://B2/lestone/Documents"),
                       .remote(name: "B2", path: "/lestone/Documents"))
    }

    func testARemoteWithNoPathGetsTheRoot() {
        XCTAssertEqual(route("enterspace://B2"), .remote(name: "B2", path: "/"))
        XCTAssertEqual(route("enterspace://B2/"), .remote(name: "B2", path: "/"))
    }

    func testAPercentEncodedRemoteNameIsDecodedBeforeMatching() {
        // WidgetSnapshotBridge.storageDeepLink has to encode the name, so the
        // table has to decode it or "Home NAS" never matches.
        XCTAssertEqual(route("enterspace://Home%20NAS/Photos"),
                       .remote(name: "Home NAS", path: "/Photos"))
    }

    func testTheSchemeOnlyFormStillNavigates() {
        // `enterspace:<remote>/<path>` — the form the app builds for itself
        // when the File Provider reports a failed path.
        XCTAssertEqual(route("enterspace:B2/lestone/Documents"),
                       .remote(name: "B2", path: "/lestone/Documents"))
    }

    func testAnUnconfiguredRemoteNameIsUnknownNotNavigated() {
        XCTAssertEqual(route("enterspace://NotMyRemote/a/b"), .unknownHost("NotMyRemote"))
    }

    func testWithNoConfiguredRemotesNothingNavigates() {
        let url = URL(string: "enterspace://B2/x")!
        XCTAssertEqual(DeepLinkRoute.route(for: url, configuredRemotes: []), .unknownHost("B2"))
    }

    // MARK: - Non-enterspace URLs

    func testForeignSchemesAreNotOurs() {
        let url = URL(string: "https://example.com/x")!
        XCTAssertNil(DeepLinkRoute.route(for: url, configuredRemotes: remotes))
    }

    func testFileURLsAreNotOurs() {
        let url = URL(fileURLWithPath: "/tmp/whatever.txt")
        XCTAssertNil(DeepLinkRoute.route(for: url, configuredRemotes: remotes))
    }

    // MARK: - Reading remote names out of an rclone config

    func testSectionNamesAreTheRemoteNames() {
        let conf = """
        [B2]
        type = b2
        account = xxx

        [Home NAS]
        type = sftp

        [crypt-vault]
        type = crypt
        remote = B2:vault
        """
        XCTAssertEqual(DeepLinkRoute.sectionNames(in: conf), ["B2", "Home NAS", "crypt-vault"])
    }

    func testConfigNoiseIsNotMistakenForASection() {
        let conf = """
        ; a comment
        [B2]
        type = b2
        []
        not a header
        """
        XCTAssertEqual(DeepLinkRoute.sectionNames(in: conf), ["B2"])
    }

    func testAnEmptyConfigNamesNoRemotes() {
        XCTAssertEqual(DeepLinkRoute.sectionNames(in: ""), [])
    }

    // MARK: - The tables do not overlap

    func testNoHostIsClaimedByTwoTables() {
        let tables: [(String, Set<String>)] = [
            ("shareEntry", DeepLinkRoute.shareEntryHosts),
            ("fpeAction", DeepLinkRoute.fpeActionHosts),
            ("scheduledSyncs", DeepLinkRoute.scheduledSyncsHosts),
            ("settings", ["bandwidth", "settings", "offline-files"]),
            ("other", ["share-drained", "scheduled-sync", "open"]),
        ]
        for (i, lhs) in tables.enumerated() {
            for rhs in tables.dropFirst(i + 1) {
                XCTAssertTrue(lhs.1.isDisjoint(with: rhs.1),
                              "\(lhs.0) and \(rhs.0) both claim \(lhs.1.intersection(rhs.1))")
            }
        }
    }
}
