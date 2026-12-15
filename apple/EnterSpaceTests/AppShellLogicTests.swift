//
//  AppShellLogicTests.swift
//  EnterSpaceTests
//
//  The routing / formatting / privacy rules the app shell (ContentView,
//  EnterSpaceApp) relies on: where a File Provider action path points, which
//  files count as media, how Home hides remotes across per-device prefixes.
//

import XCTest
@testable import EnterSpace

@MainActor
final class AppShellLogicTests: XCTestCase {

    // MARK: parseRemotePath

    func testColonFormSplitsRemoteAndForcesLeadingSlash() {
        let a = AppShellLogic.parseRemotePath("nas:Movies/Film.mkv")
        XCTAssertEqual(a.remote, "nas"); XCTAssertEqual(a.path, "/Movies/Film.mkv")
        let b = AppShellLogic.parseRemotePath("nas:/Movies")
        XCTAssertEqual(b.remote, "nas"); XCTAssertEqual(b.path, "/Movies")
    }

    func testColonWinsOverSlashesAndOnlyFirstColonSplits() {
        let r = AppShellLogic.parseRemotePath("b2:a/b:c.txt")
        XCTAssertEqual(r.remote, "b2"); XCTAssertEqual(r.path, "/a/b:c.txt")
        let empty = AppShellLogic.parseRemotePath("nas:")
        XCTAssertEqual(empty.remote, "nas"); XCTAssertEqual(empty.path, "/")
    }

    func testSlashFormTakesFirstComponentAsRemote() {
        let r = AppShellLogic.parseRemotePath("nas/Movies/Film.mkv")
        XCTAssertEqual(r.remote, "nas"); XCTAssertEqual(r.path, "/Movies/Film.mkv")
        let lead = AppShellLogic.parseRemotePath("/nas/Movies")
        XCTAssertEqual(lead.remote, "nas"); XCTAssertEqual(lead.path, "/Movies")
    }

    func testBareNameIsARemoteAtTheRoot() {
        let r = AppShellLogic.parseRemotePath("nas")
        XCTAssertEqual(r.remote, "nas"); XCTAssertEqual(r.path, "/")
        let none = AppShellLogic.parseRemotePath("")
        XCTAssertEqual(none.remote, ""); XCTAssertEqual(none.path, "/")
    }

    // MARK: parseProviderPath

    func testProviderContainerPathNamesTheRemoteAfterTheIdentifier() throws {
        let p = "/private/var/mobile/Library/Mobile Documents/com~blainemiller~ReSpace~ReSpaceFiles/nas/Movies/Film.mkv"
        // the container component uses "~"; the matcher also accepts the dotted spelling
        let r = try XCTUnwrap(AppShellLogic.parseProviderPath(p, knownRemotes: []))
        XCTAssertEqual(r.remoteName, "nas")
        XCTAssertEqual(r.remotePath, "/Movies/Film.mkv")
    }

    func testFileProviderStoragePathIsRecognised() throws {
        let p = "/var/mobile/Containers/Shared/File Provider Storage/EnterSpace/b2/x.txt"
        // "File Provider Storage/EnterSpace" spans two components, so the
        // component scan cannot match; the known-remote fallback resolves it.
        let r = try XCTUnwrap(AppShellLogic.parseProviderPath(p, knownRemotes: ["b2"]))
        XCTAssertEqual(r.remoteName, "b2")
        XCTAssertEqual(r.remotePath, "/x.txt")
        XCTAssertNil(AppShellLogic.parseProviderPath(p, knownRemotes: []))
    }

    func testForeignPathMatchesOnlyAConfiguredRemoteDirectory() throws {
        let r = try XCTUnwrap(AppShellLogic.parseProviderPath("/Users/me/nas/Docs/a.pdf", knownRemotes: ["other", "nas"]))
        XCTAssertEqual(r.remoteName, "nas"); XCTAssertEqual(r.remotePath, "/Docs/a.pdf")
        XCTAssertNil(AppShellLogic.parseProviderPath("/Users/me/Docs/a.pdf", knownRemotes: ["nas"]))
        XCTAssertNil(AppShellLogic.parseProviderPath("/Users/me/nas", knownRemotes: ["nas"]),
                     "needs the trailing slash: a file called nas is not inside remote nas")
    }

    func testProviderPathWithRemoteAsLastComponentGivesRootPath() throws {
        let r = try XCTUnwrap(AppShellLogic.parseProviderPath(
            "/x/com.blainemiller.ReSpace.ReSpaceFiles/nas", knownRemotes: []))
        XCTAssertEqual(r.remoteName, "nas"); XCTAssertEqual(r.remotePath, "/")
    }

    // MARK: formatting

    func testPlaybackPositionFormatting() {
        XCTAssertEqual(AppShellLogic.formatPlaybackPosition(0), "0:00")
        XCTAssertEqual(AppShellLogic.formatPlaybackPosition(65), "1:05")
        XCTAssertEqual(AppShellLogic.formatPlaybackPosition(3599), "59:59")
        XCTAssertEqual(AppShellLogic.formatPlaybackPosition(3723), "1:02:03")
        XCTAssertEqual(AppShellLogic.formatPlaybackPosition(36_000), "10:00:00")
    }

    func testDurationFormatting() {
        XCTAssertEqual(AppShellLogic.formatDuration(7), "7s")
        XCTAssertEqual(AppShellLogic.formatDuration(307), "5m 7s")
        XCTAssertEqual(AppShellLogic.formatDuration(7500), "2h 5m")
        XCTAssertEqual(AppShellLogic.formatDuration(0), "0s")
    }

    // MARK: media classification

    func testMediaFileClassificationIsByExtensionCaseInsensitive() {
        for name in ["a.JPG", "b.heic", "c.MkV", "d.m4a", "e.flac", "dir/f.svg", "g.3gp"] {
            XCTAssertTrue(AppShellLogic.isMediaFile(name), name)
        }
        for name in ["notes.txt", "archive.zip", "README", "photo.jpg.bak", ".jpg"] {
            XCTAssertFalse(AppShellLogic.isMediaFile(name), name)
        }
    }

    // MARK: Home hiding

    func testHomeHidesExactNames() {
        XCTAssertTrue(AppShellLogic.homeHides("Vault", in: ["Vault"]))
        XCTAssertFalse(AppShellLogic.homeHides("Photos", in: ["Vault"]))
        XCTAssertFalse(AppShellLogic.homeHides("Vault", in: []))
    }

    func testHomeHidesAcrossDevicePrefixes() {
        let mine = "__device_AAAA1111__Vault"
        let theirs = "__device_BBBB2222__Vault"
        XCTAssertTrue(AppShellLogic.homeHides(theirs, in: [mine]),
                      "an entry synced from another device must not leak a hidden folder")
        XCTAssertTrue(AppShellLogic.homeHides("Vault", in: [mine]))
        XCTAssertTrue(AppShellLogic.homeHides(mine, in: ["Vault"]))
        XCTAssertFalse(AppShellLogic.homeHides("__device_BBBB2222__Other", in: [mine]))
    }

    // MARK: Backup Health banner routing

    func testBackupHealthRecommendationsRouteToTheirDedicatedFlow() {
        let id = UUID()
        let table: [(BackupHealthRecommendation, BackupHealthRoute)] = [
            (.noBackupAtAll(wizardPreviouslyCompleted: false), .launchWizard),
            (.noBackupAtAll(wizardPreviouslyCompleted: true), .launchWizard),
            (.iCloudDriveNotCovered, .iCloudDriveTemplate),
            (.photosLibraryNotCovered, .photosTemplate),
            (.homeFolderNotCovered, .homeBackupTemplate),
            (.destinationNotEncrypted, .encryptedRemoteSetup),
            (.noOffsiteCopy, .addRemote),
            (.upgradeHomeBackupSafety(syncIds: [id]), .upgradeHomeSafety([id])),
            (.iCloudAppDataNeedsAccess(syncIds: [id]), .iCloudAppDataAccess),
        ]
        for (recommendation, route) in table {
            XCTAssertEqual(AppShellLogic.backupHealthRoute(for: recommendation), route, "\(recommendation)")
        }
    }

    func testBackupThatIsNotHappeningAlwaysOpensTheSyncsSurface() {
        let names = ["Docs"]
        let recommendations: [BackupHealthRecommendation] = [
            .noVersionHistory, .staleOrFailingSyncs(syncNames: names),
            .backupNeverRan(syncNames: names), .backupStoppedRunning(syncNames: names),
            .backupRepeatedlyFailing(syncNames: names), .backupBlockedBySafetyGuard(syncNames: names),
            .backupTransferringNothing(syncNames: names), .restoreTestFailed(syncNames: names),
        ]
        for recommendation in recommendations {
            XCTAssertEqual(AppShellLogic.backupHealthRoute(for: recommendation), .openScheduledSyncs, "\(recommendation)")
        }
    }
}

// MARK: - File Provider action URLs

@MainActor
final class FPEActionURLTests: XCTestCase {

    func testEveryFPEHostMapsToItsOwnNotification() {
        let table: [(String, Notification.Name)] = [
            ("code-editor", .openCodeEditorFromFPE),
            ("media-gallery", .openMediaGalleryFromFPE),
            ("public-link", .openPublicLinkFromFPE),
            ("request-files", .openRequestFilesFromFPE),
            ("timeportal", .openTimePortalFromFPE),
        ]
        for (host, name) in table {
            XCTAssertEqual(AppShellLogic.fpeActionNotification(forHost: host), name, host)
        }
        XCTAssertEqual(Set(table.map { $0.1.rawValue }).count, table.count, "no two hosts share a notification")
    }

    func testNonActionHostsHaveNoNotification() {
        for host in ["syncs", "settings", "", "Code-Editor", "unknown"] {
            XCTAssertNil(AppShellLogic.fpeActionNotification(forHost: host), host)
        }
    }

    func testRequestSplitsRemoteAndPathFromTheColonForm() throws {
        let url = try XCTUnwrap(URL(string: "enterspace://code-editor?path=B2:lestone/Documents/file.txt"))
        XCTAssertEqual(AppShellLogic.fpeActionRequest(from: url),
                       FPEActionRequest(host: "code-editor", remote: "B2", path: "/lestone/Documents/file.txt"))
    }

    func testRequestAcceptsTheSlashFormAndPercentEncodedNames() throws {
        let slash = try XCTUnwrap(URL(string: "enterspace://media-gallery?path=B2/Photos/a.jpg"))
        XCTAssertEqual(AppShellLogic.fpeActionRequest(from: slash)?.remote, "B2")
        XCTAssertEqual(AppShellLogic.fpeActionRequest(from: slash)?.path, "/Photos/a.jpg")
        let encoded = try XCTUnwrap(URL(string: "enterspace://public-link?path=Home%20NAS:Docs/x%20y.pdf"))
        let request = try XCTUnwrap(AppShellLogic.fpeActionRequest(from: encoded))
        XCTAssertEqual(request.remote, "Home NAS")
        XCTAssertEqual(request.path, "/Docs/x y.pdf")
    }

    func testBareRemoteNameIsTheRootPath() throws {
        let url = try XCTUnwrap(URL(string: "enterspace://timeportal?path=B2"))
        XCTAssertEqual(AppShellLogic.fpeActionRequest(from: url),
                       FPEActionRequest(host: "timeportal", remote: "B2", path: "/"))
    }

    func testRequestWithoutAPathQueryItemOrHostIsRejected() throws {
        XCTAssertNil(AppShellLogic.fpeActionRequest(from: try XCTUnwrap(URL(string: "enterspace://code-editor"))))
        XCTAssertNil(AppShellLogic.fpeActionRequest(from: try XCTUnwrap(URL(string: "enterspace://code-editor?other=1"))))
        XCTAssertNil(AppShellLogic.fpeActionRequest(from: try XCTUnwrap(URL(string: "enterspace:///no-host?path=B2:x"))))
    }
}
