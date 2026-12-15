//
//  ContentViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the real ContentView (the app's root screen) against throwaway
//  stores and a RcloneManager whose server setup is pre-marked done, so the
//  view's `.task` never starts the production rclone server or registers
//  File Provider domains. Each test renders one state branch.
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class ContentViewHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rclone: RcloneManager!
    private var hadSeenWelcome: Any?

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        // macOS routes the view's RC calls to the hermetic in-process server.
        // The iOS host owns its own (simulator-sandboxed) rclone, so there is
        // nothing to redirect there.
        if HermeticRclone.supportsRC {
            try HermeticRclone.shared.requireRC()
            HermeticRclone.shared.reloadConfig()
            Rclone.qaRcUrlOverride = HermeticRclone.shared.rcURL
        }
        rclone = RcloneManager()
        rclone.hasCompletedSetup = true
        hadSeenWelcome = UserDefaults.standard.object(forKey: "HasSeenWelcomeGuide")
    }

    override func tearDown() async throws {
        if let hadSeenWelcome {
            UserDefaults.standard.set(hadSeenWelcome, forKey: "HasSeenWelcomeGuide")
        } else {
            UserDefaults.standard.removeObject(forKey: "HasSeenWelcomeGuide")
        }
        rclone = nil
        Rclone.qaRcUrlOverride = nil
        stores?.uninstall()
        stores = nil
        try await super.tearDown()
    }

    private func root(tab: Int? = nil, browsing: String? = nil) -> some View {
        ContentView(initialTab: tab, browsingRemote: browsing)
            .environmentObject(rclone)
            .environmentObject(NavigationManager.shared)
    }

    func testRootRendersWithNoRemotes() async {
        await ViewHost.session(root()) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testRootRendersWithRemotesAndEveryStorageSortMode() async {
        rclone.remotes = [
            Remote(name: "nas", type: "sftp"),
            Remote(name: "cloud", type: "s3"),
            Remote(name: "photos", type: "drive"),
        ]
        for mode in StorageSortMode.allCases {
            SharedData.storageSortModeRaw = mode.rawValue
            await ViewHost.session(root()) { host in
                NotificationCenter.default.post(name: .storageSortModeChanged, object: nil)
                await host.settle()
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
            }
        }
    }

    func testRootRendersAtCompactAndRegularSizes() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp")]
        for size in [CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768), CGSize(width: 1440, height: 900)] {
            await ViewHost.session(root(), size: size) { host in
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
            }
        }
    }

    func testRootReactsToSafeAppNotifications() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp")]
        await ViewHost.session(root()) { host in
            let center = NotificationCenter.default
            center.post(name: .developerModeChanged, object: nil)
            center.post(name: .recentlyPlayedDidChange, object: nil)
            center.post(name: .storageSortModeChanged, object: nil)
            center.post(name: .launchBackupSetupWizard, object: nil)
            await host.settle()
            center.post(name: .backupWizardUserDidDismiss, object: nil)
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    // MARK: Storage tab

    private func seedStorage() -> [FolderBookmark] {
        rclone.remotes = [
            Remote(name: "nas", type: "sftp"),
            Remote(name: "cloud", type: "s3"),
            Remote(name: "photos", type: "drive"),
            Remote(name: "vault", type: "crypt", underlyingTarget: "nas:vault"),
            Remote(name: "scratch", type: "alias", underlyingTarget: "/tmp/scratch"),
        ]
        SharedData.enabledRemotes = ["nas", "cloud"]
        SharedData.setFilesystemIntegrationMode(.fskit, for: "photos")
        SharedData.setFilesystemIntegrationMode(.both, for: "cloud")
        let bookmarks = [
            FolderBookmark(name: "Scans", bookmarkData: Data()),
            FolderBookmark(name: "Stale", bookmarkData: Data(), isStale: true),
        ]
        BookmarkManager.shared.bookmarks = bookmarks
        return bookmarks
    }

    func testStorageTabRendersEveryItemKindInBothSortOrders() async {
        let original = BookmarkManager.shared.bookmarks
        defer { BookmarkManager.shared.bookmarks = original }
        _ = seedStorage()
        for mode in StorageSortMode.allCases {
            SharedData.storageSortModeRaw = mode.rawValue
            await ViewHost.session(root(tab: 1)) { host in
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
            }
        }
    }

    func testStorageTabHonoursHiddenRemotesAndDeveloperMode() async {
        let original = BookmarkManager.shared.bookmarks
        defer { BookmarkManager.shared.bookmarks = original }
        _ = seedStorage()
        SharedData.hiddenRemoteNames = ["photos"]
        await ViewHost.session(root(tab: 1)) { _ in }
        // Developer mode reveals hidden remotes and folders (dimmed).
        SharedData.previewModeEnabled = true
        await ViewHost.session(root(tab: 1)) { host in
            NotificationCenter.default.post(name: .developerModeChanged, object: nil)
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testHomeTabRendersWithFavouritesAndHealthBanner() async {
        _ = seedStorage()
        defer { BookmarkManager.shared.bookmarks = [] }
        await ViewHost.session(root(tab: 0)) { host in
            NotificationCenter.default.post(name: .recentlyPlayedDidChange, object: nil)
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testRootCanOpenStraightOntoARemoteBrowser() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp")]
        await ViewHost.session(root(browsing: "nas")) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testRootSurvivesConfigChangeNotificationsThatReloadRemotes() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp")]
        await ViewHost.session(root(tab: 1)) { host in
            NotificationCenter.default.post(name: .bookmarksChanged, object: nil)
            NotificationCenter.default.post(name: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: nil)
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    // MARK: Notification-driven state

    /// Every receiver that only flips view state (sheets, banners, browsers).
    /// Receivers that start real work - restarting the File Provider, the
    /// rclone server, the FSKit volume, the code editor - are not posted.
    func testSafeNotificationsDriveEverySheetAndBannerBranch() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp"), Remote(name: "drive1", type: "drive")]
        let center = NotificationCenter.default
        await ViewHost.session(root(tab: 1)) { host in
            var requests: [Notification.Name] = []
            #if os(iOS)
            requests.append(.backupWizardRequestICloudTemplate)   // macOS would raise a real NSOpenPanel
            #endif
            requests += [.backupWizardRequestPhotosTemplate, .backupWizardRequestHomeTemplate,
                         .backupWizardRequestNewRemote, .backupWizardRequestUnencryptedRemote,
                         .backupWizardRequestRecoveryGuide, .launchBackupSetupWizard,
                         .launchWriteRoutingSettings, .openScheduledSyncs]
            for name in requests {
                center.post(name: name, object: nil)
                await host.settle(passes: 2)
            }
            center.post(name: .openScheduledSyncDetail, object: nil,
                        userInfo: ["scheduledSyncId": UUID().uuidString])
            center.post(name: .openSettingsSection, object: nil, userInfo: ["section": "bandwidth"])
            center.post(name: .openRemoteWindow, object: nil, userInfo: ["remote": "nas", "path": "/docs"])
            center.post(name: .openRemoteWindow, object: nil, userInfo: ["remote": "nas"])
            center.post(name: .openRemoteWindow, object: nil)
            center.post(name: .openMediaGalleryFromFPE, object: nil, userInfo: ["remote": "nas", "path": "/a/b.jpg"])
            center.post(name: .openMediaGalleryFromFPE, object: nil)
            center.post(name: .openPublicLinkFromFPE, object: nil, userInfo: ["remote": "nas", "path": "/a/b.jpg"])
            center.post(name: .openPublicLinkFromFPE, object: nil)
            center.post(name: .openRequestFilesFromFPE, object: nil, userInfo: ["remote": "drive1", "path": "/inbox/"])
            center.post(name: .openRequestFilesFromFPE, object: nil, userInfo: ["remote": "missing", "path": "/"])
            center.post(name: .showFileProviderActionSheet, object: nil,
                        userInfo: ["remoteName": "nas", "remotePath": "/a/b.jpg", "fileName": "b.jpg"])
            await host.settle()
            center.post(name: .showFileProviderActionSheet, object: nil,
                        userInfo: ["remoteName": "nas", "remotePath": "/a/notes.txt", "fileName": "notes.txt"])
            center.post(name: .showFileProviderActionSheet, object: nil, userInfo: ["remoteName": "nas"])
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    #if os(iOS)
    func testIOSOnlyNotificationsRaiseTheCrashAlertAndShareBanner() async {
        rclone.remotes = [Remote(name: "nas", type: "sftp")]
        let center = NotificationCenter.default
        await ViewHost.session(root(tab: 1)) { host in
            for reason in ["encrypted_remote", "large_directory", "unknown", "garbled"] {
                center.post(name: .fileProviderCrashDetected, object: nil,
                            userInfo: ["path": "/Files/nas/Docs", "reason": reason])
                await host.settle(passes: 2)
            }
            center.post(name: .fileProviderCrashDetected, object: nil)
            center.post(name: .shareEntrySaveToRemote, object: nil, userInfo: ["name": "Report.pdf"])
            center.post(name: .shareEntrySaveToRemote, object: nil)
            center.post(name: .openCodeEditorFromFPE, object: nil, userInfo: ["remote": "nas", "path": "/a.txt"])
            await host.settle()
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }
    #endif

    #if os(macOS)
    // MARK: In-progress syncs (macOS popover)

    func testHomeTabShowsRunningSyncsWithEveryProgressDetail() async {
        let manager = ScheduledSyncManager.shared
        let originalSyncs = manager.scheduledSyncs
        let originalExecutions = manager.activeExecutions
        defer {
            manager.scheduledSyncs = originalSyncs
            manager.activeExecutions = originalExecutions
        }
        let sync = ScheduledSync(name: "Docs to NAS", sourcePath: "/tmp/docs", sourceRemote: nil,
                                 destinationPath: "docs", destinationRemote: "nas",
                                 syncType: .sync, triggers: [.manual])
        let bare = ScheduledSync(name: "Bare", sourcePath: "/tmp/b", sourceRemote: nil,
                                 destinationPath: "b", destinationRemote: "nas",
                                 syncType: .copy, triggers: [.manual])
        manager.scheduledSyncs = [sync, bare]
        manager.activeExecutions = [
            SyncExecution(syncId: sync.id, status: .running, progress: 0.4,
                          bytesTransferred: 4_000_000, totalBytes: 10_000_000,
                          filesTransferred: 3, totalFiles: 9, triggeredBy: .manual,
                          speed: 1_500_000, eta: 125, checks: 12, deletes: 2, errors: 1),
            SyncExecution(syncId: bare.id, status: .running, triggeredBy: .manual),
            // An execution whose sync was deleted mid-run renders nothing, not a crash.
            SyncExecution(syncId: UUID(), status: .running, triggeredBy: .manual),
        ]
        await ViewHost.session(root(tab: 0)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
        await ViewHost.session(root(tab: 1)) { _ in }
    }

    // MARK: Standalone confirmation windows (macOS)

    func testConfirmationWindowsRenderTheirCopy() async {
        await ViewHost.session(
            VStack {
                RenameBookmarkView(bookmarkName: "Scans", onSave: { _ in }, onCancel: {})
                DeleteBookmarkView(bookmarkName: "Scans", onDelete: {}, onCancel: {})
                RemoteDeleteConfirmationView(remoteName: "nas", onDelete: {}, onCancel: {})
                FileProviderRestartConfirmationView(onRestart: {}, onCancel: {})
            },
            size: CGSize(width: 600, height: 900)
        ) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testCredentialsAlertTreatsErrorMessagesAsErrors() async {
        XCTAssertTrue(CredentialsAlertView(message: "Error saving", onClose: {}).isError)
        XCTAssertTrue(CredentialsAlertView(message: "an error occurred", onClose: {}).isError)
        XCTAssertFalse(CredentialsAlertView(message: "Credentials saved", onClose: {}).isError)
        await ViewHost.session(
            VStack {
                CredentialsAlertView(message: "Error: nope", onClose: {})
                CredentialsAlertView(message: "Saved", onClose: {})
            }
        )
    }
    #endif
}
