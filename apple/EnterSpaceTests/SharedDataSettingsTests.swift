//
//  SharedDataSettingsTests.swift
//  EnterSpaceTests
//
//  `SharedData`'s settings, queues and derived lookups, every one of them
//  against throwaway stores (`TestSharedStores`): a private defaults suite in
//  place of the App Group suite and an in-memory store in place of iCloud KVS.
//  The test host runs under the production identity, so without the override
//  each of these would rewrite the user's live preferences — and, through
//  KVS, their other devices'.
//

import XCTest
@testable import EnterSpace

final class SharedDataSettingsTests: XCTestCase {

    private var stores: TestSharedStores!

    override func setUp() {
        super.setUp()
        stores = TestSharedStores()
    }

    override func tearDown() {
        stores.uninstall()
        super.tearDown()
    }

    func testTheOverrideIsWhatSharedDataReadsAndWrites() {
        XCTAssertTrue(SharedData.defaultsGroup === stores.defaults)
        SharedData.debugModeEnabled = true
        XCTAssertTrue(stores.defaults.bool(forKey: "debugModeEnabled"))
        XCTAssertTrue(DEBUG_MODE)
    }

    // MARK: - Enabled remotes and refresh flags

    func testEnabledRemotesMarkInitializationAndRequestARefresh() {
        XCTAssertFalse(SharedData.enabledRemotesInitialized)
        XCTAssertFalse(SharedData.shouldRefresh)
        SharedData.enabledRemotes = []
        XCTAssertTrue(SharedData.enabledRemotesInitialized, "an empty list written on purpose is not 'never seeded'")
        XCTAssertTrue(SharedData.shouldRefresh)
        SharedData.enabledRemotes = ["a", "b"]
        XCTAssertEqual(SharedData.enabledRemotes, ["a", "b"])
        SharedData.enabledRemotesInitialized = false
        XCTAssertFalse(SharedData.enabledRemotesInitialized)
    }

    func testPerItemRefreshClearsTheGlobalFlagWithTheLastItem() {
        SharedData.markForRefresh("one")
        SharedData.markForRefresh("two")
        SharedData.shouldRefresh = true
        XCTAssertEqual(SharedData.itemIdentifiersNeedingRefresh, ["one", "two"])
        XCTAssertTrue(SharedData.checkAndClearRefreshNeeded(for: "one"))
        XCTAssertTrue(SharedData.shouldRefresh, "another item still needs a refresh")
        XCTAssertFalse(SharedData.checkAndClearRefreshNeeded(for: "one"), "cleared once")
        XCTAssertTrue(SharedData.checkAndClearRefreshNeeded(for: "two"))
        XCTAssertFalse(SharedData.shouldRefresh)
    }

    // MARK: - Storage list

    func testStorageSortAndRecentAccess() {
        XCTAssertEqual(SharedData.storageSortModeRaw, "alphabetical")
        SharedData.storageSortModeRaw = "recent"
        XCTAssertEqual(SharedData.storageSortModeRaw, "recent")
        SharedData.recordStorageAccess("Home", at: 100)
        SharedData.recordStorageAccess("", at: 200)
        SharedData.recordStorageAccess("Home", at: 300)
        XCTAssertEqual(SharedData.storageLastAccessed, ["Home": 300], "an empty key is ignored")
    }

    // MARK: - Write routing

    func testWriteRoutingSettings() {
        XCTAssertFalse(SharedData.writeRoutingEnabled)
        SharedData.writeRoutingEnabled = true
        XCTAssertTrue(SharedData.writeRoutingEnabled)
        SharedData.writeRoutingRemote = "NAS"
        XCTAssertEqual(SharedData.writeRoutingRemote, "NAS")
        SharedData.writeRoutingRemote = ""
        XCTAssertNil(SharedData.writeRoutingRemote, "empty clears the destination")
        stores.defaults.set("", forKey: "writeRoutingRemote")
        XCTAssertNil(SharedData.writeRoutingRemote)
        SharedData.writeRoutingPath = "/Inbox/iOS Saves/"
        XCTAssertEqual(SharedData.writeRoutingPath, "Inbox/iOS Saves")
        XCTAssertTrue(SharedData.shouldRefresh, "routing changes reshape the File Provider root")
    }

    // MARK: - Crash detection

    func testCrashedPathsExpireAndClear() {
        SharedData.addCrashedPath("/a")
        XCTAssertTrue(SharedData.isPathCrashed("/a"))
        XCTAssertFalse(SharedData.isPathCrashed("/b"))
        SharedData.clearCrashedPath("/a")
        XCTAssertFalse(SharedData.isPathCrashed("/a"))
        SharedData.clearCrashedPath("/never")

        // An entry older than five minutes is gone on the next read.
        stores.defaults.set(["/old": Date().timeIntervalSince1970 - 301, "/new": Date().timeIntervalSince1970],
                            forKey: "crashedPathsWithTimestamps")
        XCTAssertFalse(SharedData.isPathCrashed("/old"))
        XCTAssertTrue(SharedData.isPathCrashed("/new"))

        SharedData.crashedPaths = ["/x", "/y"]
        XCTAssertEqual(Set(SharedData.crashedPaths), ["/x", "/y"])
    }

    func testNavigatingAwayClearsTheCrashedPathOnlyWhenItMoved() {
        SharedData.addCrashedPath("/crashed")
        SharedData.mostRecentEnumerationPath = "/crashed"
        SharedData.clearCrashedPathIfNavigatedAway(currentPath: "/crashed")
        XCTAssertTrue(SharedData.isPathCrashed("/crashed"), "re-entering the same folder keeps it")
        SharedData.clearCrashedPathIfNavigatedAway(currentPath: "/elsewhere")
        XCTAssertFalse(SharedData.isPathCrashed("/crashed"))
    }

    func testClearAllCrashDetectionState() {
        SharedData.mostRecentEnumerationPath = "/m"
        SharedData.pendingCrashedPath = "/p"
        SharedData.pendingAuthReason = .largeDirectoryMemoryLimit
        SharedData.addCrashedPath("/c")
        XCTAssertEqual(SharedData.pendingAuthReason, .largeDirectoryMemoryLimit)
        SharedData.clearAllCrashDetectionState()
        XCTAssertNil(SharedData.mostRecentEnumerationPath)
        XCTAssertNil(SharedData.pendingCrashedPath)
        XCTAssertEqual(SharedData.pendingAuthReason, .unknown)
        XCTAssertTrue(SharedData.crashedPaths.isEmpty)
        stores.defaults.set("bogus", forKey: "pendingAuthReason")
        XCTAssertEqual(SharedData.pendingAuthReason, .unknown)
    }

    // MARK: - Plain toggles

    func testBooleanAndStringSettingsRoundTrip() {
        let toggles: [(WritableKeyPath<Toggles, Bool>, String)] = [
            (\.enableExternalHTTPS, "enableExternalHTTPS"), (\.keepDisplayAwake, "keepDisplayAwake"),
            (\.storageUsageBarHidden, "storageUsageBarHidden"), (\.storageUsageBarMonochrome, "storageUsageBarMonochrome"),
            (\.encryptDownloadedMedia, "encryptDownloadedMedia"), (\.didMigrateDataProtectionKeychain, "didMigrateDataProtectionKeychainV1"),
            (\.skipExpensive, "skipScheduledSyncsOnExpensiveNetwork"), (\.skipBattery, "skipScheduledSyncsOnBatteryPower"),
            (\.reduceCPUUsage, "reduceCPUUsage"), (\.previewModeEnabled, "previewModeEnabled"),
        ]
        var t = Toggles()
        for (path, key) in toggles {
            XCTAssertFalse(t[keyPath: path], key)
            t[keyPath: path] = true
            XCTAssertTrue(stores.defaults.bool(forKey: key), key)
            XCTAssertTrue(t[keyPath: path], key)
        }
        // Defaults that start ON.
        XCTAssertTrue(SharedData.recentlyPlayedEnabled)
        SharedData.recentlyPlayedEnabled = false
        XCTAssertFalse(SharedData.recentlyPlayedEnabled)
        XCTAssertTrue(SharedData.iCloudSyncEnabled)
        SharedData.iCloudSyncEnabled = false
        XCTAssertFalse(SharedData.iCloudSyncEnabled)
        XCTAssertTrue(SharedData.showDataUsageChart)
        SharedData.showDataUsageChart = false
        XCTAssertFalse(SharedData.showDataUsageChart)

        SharedData.sslCertificatePath = "/c.pem"
        SharedData.sslKeyPath = "/k.pem"
        XCTAssertEqual(SharedData.sslCertificatePath, "/c.pem")
        XCTAssertEqual(SharedData.sslKeyPath, "/k.pem")
        SharedData.sslCertificatePath = nil
        SharedData.sslKeyPath = nil
        XCTAssertNil(SharedData.sslCertificatePath)
        XCTAssertNil(SharedData.sslKeyPath)

        for (set, get): ((String?) -> Void, () -> String?) in [
            ({ SharedData.pendingCodeEditorPath = $0 }, { SharedData.pendingCodeEditorPath }),
            ({ SharedData.pendingMediaGalleryPath = $0 }, { SharedData.pendingMediaGalleryPath }),
            ({ SharedData.pendingPublicLinkPath = $0 }, { SharedData.pendingPublicLinkPath }),
            ({ SharedData.lastSecureDropRemote = $0 }, { SharedData.lastSecureDropRemote }),
            ({ SharedData.lastSecureDropPath = $0 }, { SharedData.lastSecureDropPath }),
            ({ SharedData.tvDeviceName = $0 }, { SharedData.tvDeviceName }),
        ] {
            set("value")
            XCTAssertEqual(get(), "value")
            set(nil)
            XCTAssertNil(get())
        }

        SharedData.fileRequestUploaderPageURL = "https://example.org/u"
        XCTAssertEqual(SharedData.fileRequestUploaderPageURL, "https://example.org/u")
        SharedData.fileRequestUploaderPageURL = nil
        XCTAssertNil(SharedData.fileRequestUploaderPageURL, "cleared to empty, read back as nil")
        #if os(macOS)
        XCTAssertEqual(SharedData.platformIntegrationMode, .finder)
        SharedData.platformIntegrationMode = .both
        XCTAssertEqual(SharedData.platformIntegrationMode, .both)
        XCTAssertEqual(PlatformIntegrationMode.nfs.displayName, "Volume Mount")
        #endif
    }

    // MARK: - Public links and Google audit flags

    func testPublicLinkSupportCache() {
        XCTAssertFalse(SharedData.supportsPublicLink(remote: "B2"))
        SharedData.setPublicLinkSupport(remote: "B2", supported: true)
        XCTAssertTrue(SharedData.supportsPublicLink(remote: "B2"))
        SharedData.setPublicLinkSupport(remote: "B2", supported: false)
        XCTAssertFalse(SharedData.supportsPublicLink(remote: "B2"))
    }

    func testGoogleReauthPendingFlags() {
        SharedData.setGoogleReauthPending("Drive", true)
        SharedData.setGoogleReauthPending("Photos", true)
        SharedData.setGoogleReauthPending("Photos", false)
        XCTAssertEqual(SharedData.googleReauthPendingRemotes(), ["Drive"])
        XCTAssertTrue(SharedData.googleRemotesMissingOwnCredentials().contains("Drive"))
        XCTAssertFalse(SharedData.supportsFileRequestsCached(remote: "Drive"))
        stores.defaults.set(["Drive"], forKey: "fileRequestCapableRemotes")
        XCTAssertTrue(SharedData.supportsFileRequestsCached(remote: "Drive"))
    }

    // MARK: - Share queue

    func testShareActionsQueueDrainsOnce() {
        let a = SharedData.PendingShareAction(kind: .openInCodeEditor, localPath: "/in/a.swift", displayName: "a.swift", isDirectory: false)
        let b = SharedData.PendingShareAction(kind: .addFolderBookmark, localPath: "/in/dir", bookmarkBase64: "AAAA",
                                              displayName: "dir", isDirectory: true)
        SharedData.appendPendingShareAction(a)
        SharedData.appendPendingShareAction(b)
        XCTAssertEqual(SharedData.peekPendingShareActionPaths(), ["/in/a.swift", "/in/dir"])
        XCTAssertEqual(SharedData.drainPendingShareActions(), [a, b])
        XCTAssertEqual(SharedData.drainPendingShareActions(), [], "a second drain finds nothing")
        stores.defaults.set(Data("garbage".utf8), forKey: "pendingShareActions")
        XCTAssertEqual(SharedData.peekPendingShareActionPaths(), [], "an unreadable queue reads as empty")
    }

    func testTimePortalEligiblePaths() {
        XCTAssertEqual(SharedData.timePortalEligibleSourcePaths(), [])
        SharedData.setTimePortalEligibleSourcePaths(["/Users/me/Docs"])
        XCTAssertEqual(SharedData.timePortalEligibleSourcePaths(), ["/Users/me/Docs"])
    }

    // MARK: - Hidden things

    func testHiddenRemotesMatchAcrossTheDevicePrefix() {
        SharedData.enabledRemotes = ["NAS", "Other"]
        SharedData.toggleRemoteHidden("NAS")
        XCTAssertTrue(SharedData.isRemoteHidden("NAS"))
        XCTAssertEqual(SharedData.enabledRemotes, ["Other"], "hiding a remote takes it out of the File Provider")
        XCTAssertTrue(SharedData.isRemoteHiddenSource("__device_ABC__NAS"), "either name form matches")
        SharedData.previewModeEnabled = true
        XCTAssertFalse(SharedData.isRemoteHidden("NAS"), "preview mode reveals hidden remotes")
        XCTAssertTrue(SharedData.isRemoteHiddenSource("NAS"), "but they stay hidden SOURCES")
        SharedData.toggleRemoteHidden("NAS")
        XCTAssertFalse(SharedData.hiddenSetContains("NAS"))
    }

    func testHiddenSyncsAndBookmarks() {
        SharedData.toggleScheduledSyncHidden("s1")
        SharedData.toggleBookmarkHidden("b1")
        XCTAssertTrue(SharedData.isScheduledSyncHidden("s1"))
        XCTAssertTrue(SharedData.isBookmarkHidden("b1"))
        SharedData.previewModeEnabled = true
        XCTAssertFalse(SharedData.isScheduledSyncHidden("s1"))
        XCTAssertFalse(SharedData.isBookmarkHidden("b1"))
        SharedData.toggleScheduledSyncHidden("s1")
        SharedData.toggleBookmarkHidden("b1")
        XCTAssertTrue(SharedData.hiddenScheduledSyncIDs.isEmpty)
        XCTAssertTrue(SharedData.hiddenBookmarkIDs.isEmpty)
    }

    // MARK: - Versioning (iCloud-first, local fallback)

    func testVersioningConfigsLiveInICloudWithALocalCopy() throws {
        XCTAssertTrue(SharedData.remoteVersioningConfigs.isEmpty)
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "B2", enabled: true))
        XCTAssertNotNil(stores.kvs.data(forKey: "remoteVersioningConfigs"))
        XCTAssertNotNil(stores.defaults.data(forKey: "remoteVersioningConfigs"))
        XCTAssertTrue(SharedData.isVersioningEnabled(for: "B2"))
        XCTAssertTrue(SharedData.isVersioningEnabled(for: "__device_X__B2"), "the device prefix is ignored")
        XCTAssertEqual(SharedData.remotesWithVersioningEnabled, ["B2"])

        var edited = try XCTUnwrap(SharedData.versioningConfig(for: "B2"))
        edited.dateFormat = "yyyyMMdd"
        SharedData.setVersioningConfig(edited)
        XCTAssertEqual(SharedData.remoteVersioningConfigs.count, 1, "an edit replaces, never duplicates")
        XCTAssertEqual(SharedData.versioningConfig(for: "B2")?.dateFormat, "yyyyMMdd")

        SharedData.disableVersioning(for: "B2")
        XCTAssertFalse(SharedData.isVersioningEnabled(for: "B2"))
        SharedData.removeVersioningConfig(for: "B2")
        XCTAssertNil(SharedData.versioningConfig(for: "B2"))
    }

    func testVersioningFallsBackToTheLocalCopyAndMigratesIt() throws {
        let local = [RemoteVersioningConfig(remoteName: "S3", enabled: true)]
        stores.defaults.set(try JSONEncoder().encode(local), forKey: "remoteVersioningConfigs")
        XCTAssertEqual(SharedData.remoteVersioningConfigs.map(\.remoteName), ["S3"])
        XCTAssertNotNil(stores.kvs.data(forKey: "remoteVersioningConfigs"), "the local copy is pushed to iCloud")

        stores.kvs.set(Data("corrupt".utf8), forKey: "remoteVersioningConfigs")
        XCTAssertEqual(SharedData.remoteVersioningConfigs.map(\.remoteName), ["S3"], "a corrupt iCloud copy falls back")
    }

    // MARK: - Filesystem integration

    func testFilesystemIntegrationModes() {
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "NAS"), .fpe, "absent → File Provider")
        SharedData.setFilesystemIntegrationMode(.fskit, for: "NAS")
        SharedData.setFilesystemIntegrationMode(.both, for: "Cloud")
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "NAS"), .fskit)
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "__device_D__NAS"), .fskit)
        XCTAssertEqual(Set(SharedData.remotesWithFSKitEnabled), ["NAS", "Cloud"])
        SharedData.setFilesystemIntegrationMode(.fpe, for: "NAS")
        XCTAssertEqual(SharedData.remoteFilesystemConfigs.count, 2)
        SharedData.removeFilesystemIntegrationConfig(for: "Cloud")
        XCTAssertNil(SharedData.filesystemIntegrationConfig(for: "Cloud"))
    }

    func testFilesystemConfigsFallBackToLocalAndMigrate() throws {
        let local = [RemoteFilesystemIntegrationConfig(remoteName: "R", mode: .both)]
        stores.defaults.set(try JSONEncoder().encode(local), forKey: "remoteFilesystemConfigs")
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "R"), .both)
        XCTAssertNotNil(stores.kvs.data(forKey: "remoteFilesystemConfigs"))
    }

    func testExposureSwitchDrivesFileProviderMembership() {
        SharedData.enabledRemotes = []
        SharedData.setRemoteFilesystemExposed(false, for: "NAS")
        XCTAssertFalse(SharedData.remoteIsFilesystemExposed("NAS"))
        XCTAssertEqual(SharedData.enabledRemotes, [])
        SharedData.setRemoteFilesystemExposed(true, for: "NAS")
        XCTAssertEqual(SharedData.enabledRemotes, ["NAS"], "exposed + File Provider mode → a member")
        SharedData.setFilesystemIntegrationMode(.fskit, for: "NAS")
        SharedData.reconcileEnabledRemotes(for: "NAS")
        XCTAssertEqual(SharedData.enabledRemotes, [], "an FSKit-only remote leaves the File Provider")
        SharedData.reconcileEnabledRemotes(for: "NAS")
        XCTAssertEqual(SharedData.enabledRemotes, [], "already consistent → untouched")
    }

    func testRenameCarriesEveryFilesystemSettingAcross() {
        SharedData.setFilesystemIntegrationMode(.both, for: "Old")
        SharedData.setFilesystemIntegrationMode(.fskit, for: "New") // stale entry under the new name
        SharedData.setRemoteFilesystemExposed(false, for: "Old")
        SharedData.enabledRemotes = ["Old", "New", "Other"]
        SharedData.renameRemoteFilesystemSettings(from: "Old", to: "New")
        XCTAssertEqual(SharedData.filesystemIntegrationMode(for: "New"), .both, "the moved entry wins over the stale one")
        XCTAssertNil(SharedData.remoteFilesystemConfigs.first { $0.remoteName == "Old" })
        XCTAssertFalse(SharedData.remoteIsFilesystemExposed("New"))
        XCTAssertTrue(SharedData.remoteIsFilesystemExposed("Old"))
        XCTAssertEqual(SharedData.enabledRemotes, ["New", "Other"], "renamed in place, de-duplicated")
        SharedData.renameRemoteFilesystemSettings(from: "Same", to: "Same")
        XCTAssertEqual(SharedData.renamingRemote(in: [], from: "a", to: "b"), [])
    }

    // MARK: - Bandwidth caps

    func testParseCap() {
        XCTAssertNil(SharedData.parseCap(""))
        XCTAssertEqual(SharedData.parseCap("512"), 512)
        XCTAssertEqual(SharedData.parseCap("10B"), 10)
        XCTAssertEqual(SharedData.parseCap("2K"), 2048)
        XCTAssertEqual(SharedData.parseCap("1.5M"), 1_572_864)
        XCTAssertEqual(SharedData.parseCap("50G"), 50 * 1_073_741_824)
        XCTAssertEqual(SharedData.parseCap(" 1T "), 1_099_511_627_776)
        XCTAssertEqual(SharedData.parseCap("1P"), 1_125_899_906_842_624)
        XCTAssertNil(SharedData.parseCap("0G"), "a zero cap is no cap")
        XCTAssertNil(SharedData.parseCap("ten"))
        XCTAssertNil(SharedData.parseCap("5X"))
    }

    func testLegacyCapAccessorsAndMigration() {
        XCTAssertFalse(SharedData.bandwidthDailyCapEnabled)
        SharedData.bandwidthDailyCapGB = 50
        XCTAssertEqual(SharedData.bandwidthDailyCap, "50G")
        XCTAssertTrue(SharedData.bandwidthDailyCapEnabled)
        XCTAssertEqual(SharedData.bandwidthDailyCapGB, 50)
        SharedData.bandwidthDailyCapEnabled = false
        XCTAssertEqual(SharedData.bandwidthDailyCap, "")
        SharedData.bandwidthDailyCapGB = 0
        XCTAssertEqual(SharedData.bandwidthDailyCapGB, 0)

        SharedData.bandwidthMonthlyCapGB = 500
        XCTAssertEqual(SharedData.bandwidthMonthlyCap, "500G")
        XCTAssertEqual(SharedData.bandwidthMonthlyCapGB, 500)
        XCTAssertTrue(SharedData.bandwidthMonthlyCapEnabled)
        SharedData.bandwidthMonthlyCapEnabled = false
        SharedData.bandwidthMonthlyCapGB = 0
        XCTAssertEqual(SharedData.bandwidthMonthlyCap, "")

        stores.defaults.set(true, forKey: "bandwidthDailyCapEnabled")
        stores.defaults.set(20.0, forKey: "bandwidthDailyCapGB")
        stores.defaults.set(true, forKey: "bandwidthMonthlyCapEnabled")
        stores.defaults.set(300.0, forKey: "bandwidthMonthlyCapGB")
        SharedData.migrateBandwidthCaps()
        XCTAssertEqual(SharedData.bandwidthDailyCap, "20G")
        XCTAssertEqual(SharedData.bandwidthMonthlyCap, "300G")
        XCTAssertNil(stores.defaults.object(forKey: "bandwidthDailyCapGB"), "the old keys are removed")
    }

    // MARK: - Config parsing helpers

    func testParseConfigDump() {
        XCTAssertNil(SharedData.parseConfigDump(nil))
        XCTAssertNil(SharedData.parseConfigDump("[]"))
        let parsed = SharedData.parseConfigDump(#"{"a":{"type":"alias","remote":"/x","n":3}}"#)
        XCTAssertEqual(parsed?["a"], ["type": "alias", "remote": "/x"], "non-string values are dropped")
    }

    func testLocalChainFollowsAliasAndCryptToAPath() {
        let remotes: [String: [String: String]] = [
            "crypt": ["type": "crypt", "remote": "__device_A__Folder:sub"],
            "__device_A__Folder": ["type": "alias", "remote": "\"/Users/me/Folder\""],
            "cloud": ["type": "s3"],
            "loop1": ["type": "alias", "remote": "loop2:"],
            "loop2": ["type": "alias", "remote": "loop1:"],
        ]
        let chain = SharedData.localChain(of: "crypt", in: remotes)
        XCTAssertEqual(chain.remotes, ["crypt", "__device_A__Folder"])
        XCTAssertEqual(chain.localPath, "/Users/me/Folder")
        XCTAssertNil(SharedData.localChain(of: "cloud", in: remotes).localPath)
        XCTAssertEqual(SharedData.localChain(of: "loop1", in: remotes).remotes, ["loop1", "loop2"], "a cycle stops")
        XCTAssertNil(SharedData.localChain(of: "missing", in: remotes).localPath)
    }

    func testLogRotationMovesAnOversizedLogAside() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("es-rot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("app.log")
        try Data(repeating: 65, count: 100).write(to: log)
        rotateLogIfTooLarge(log, sizeLimitBytes: 1_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path), "under the limit: untouched")
        rotateLogIfTooLarge(log, sizeLimitBytes: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("app.previous.log")).count, 100)
    }
}

/// Key-path access to SharedData's static Bool settings, so one loop can
/// exercise them all.
private struct Toggles {
    var enableExternalHTTPS: Bool { get { SharedData.enableExternalHTTPS } set { SharedData.enableExternalHTTPS = newValue } }
    var keepDisplayAwake: Bool { get { SharedData.keepDisplayAwake } set { SharedData.keepDisplayAwake = newValue } }
    var storageUsageBarHidden: Bool { get { SharedData.storageUsageBarHidden } set { SharedData.storageUsageBarHidden = newValue } }
    var storageUsageBarMonochrome: Bool { get { SharedData.storageUsageBarMonochrome } set { SharedData.storageUsageBarMonochrome = newValue } }
    var encryptDownloadedMedia: Bool { get { SharedData.encryptDownloadedMedia } set { SharedData.encryptDownloadedMedia = newValue } }
    var didMigrateDataProtectionKeychain: Bool { get { SharedData.didMigrateDataProtectionKeychain } set { SharedData.didMigrateDataProtectionKeychain = newValue } }
    var skipExpensive: Bool { get { SharedData.skipScheduledSyncsOnExpensiveNetwork } set { SharedData.skipScheduledSyncsOnExpensiveNetwork = newValue } }
    var skipBattery: Bool { get { SharedData.skipScheduledSyncsOnBatteryPower } set { SharedData.skipScheduledSyncsOnBatteryPower = newValue } }
    var reduceCPUUsage: Bool { get { SharedData.reduceCPUUsage } set { SharedData.reduceCPUUsage = newValue } }
    var previewModeEnabled: Bool { get { SharedData.previewModeEnabled } set { SharedData.previewModeEnabled = newValue } }
}

// MARK: - Screenshot/demo data set (drives the UI suites)

final class ScreenshotDemoDataTests: XCTestCase {

    private typealias Demo = EnterSpaceScreenshotMode

    func testDemoTreeIsFiniteAndConsistent() {
        let root = Demo.files(forRemote: "Home NAS", path: "/")
        XCTAssertEqual(root.map(\.0), ["Movies", "TV Shows", "Photos", "Music", "Documents", "Downloads"])
        XCTAssertTrue(root.allSatisfy { $0.1 && $0.3 == "inode/directory" })
        XCTAssertEqual(Demo.files(forRemote: "x", path: "Movies").count, Demo.movieTitles.count)
        XCTAssertEqual(Demo.files(forRemote: "x", path: "Photos").count, Demo.photoTitles.count)
        for folder in ["TV Shows", "Music", "Documents", "Downloads", "Anything/Else"] {
            let entries = Demo.files(forRemote: "x", path: folder)
            XCTAssertFalse(entries.isEmpty, folder)
            XCTAssertTrue(entries.allSatisfy { !$0.1 && $0.2 > 0 }, "\(folder): leaves only, so scans terminate")
        }
        let all = Demo.recursiveFiles(forRemote: "x", basePath: "")
        XCTAssertEqual(all.filter(\.isDir).count, 6)
        XCTAssertTrue(all.contains { $0.path == "Movies/Golden Fields.mkv" })
        XCTAssertTrue(Demo.recursiveFiles(forRemote: "x", basePath: "", depth: 6).isEmpty, "bounded depth")
    }

    private func json(_ query: String, _ body: [String: Any]? = nil) -> Any? {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return Demo.demoJSONData(for: query, jsonData: data).flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    func testDemoRCAnswers() throws {
        let about = try XCTUnwrap(json("operations/about", ["fs": "Backups:"]) as? [String: Any])
        XCTAssertEqual((about["total"] as? NSNumber)?.int64Value, 2_000_000_000_000)
        XCTAssertEqual((about["free"] as? NSNumber)?.int64Value, 160_000_000_000)
        XCTAssertNil(json("operations/about", ["fs": "Unknown:"]), "unknown remotes report no quota")

        let cfg = try XCTUnwrap(json("config/get", ["name": "Family Photos"]) as? [String: String])
        XCTAssertEqual(cfg["type"], "crypt")
        XCTAssertEqual(cfg["remote"], "My Cloud:Family")
        for (name, key) in [("Home NAS", "host"), ("Media Library", "url"), ("Backups", "region")] {
            XCTAssertNotNil((json("config/get", ["name": name]) as? [String: String])?[key], name)
        }
        XCTAssertEqual((json("config/get", ["name": "My Cloud"]) as? [String: String])?.count, 1)
        XCTAssertNil(json("config/get", ["name": "nope"]))

        let dump = try XCTUnwrap(json("config/dump") as? [String: [String: String]])
        XCTAssertEqual(Set(dump.keys), Set(Demo.remotes.map(\.0)))

        let flat = try XCTUnwrap((json("operations/list", ["fs": "Home NAS:", "remote": "Music"]) as? [String: Any])?["list"] as? [[String: Any]])
        XCTAssertEqual(flat.first?["Path"] as? String, "Music/Aurora — Single.m4a")
        let deep = try XCTUnwrap((json("operations/list", ["fs": "Home NAS:", "remote": "", "opt": ["recurse": true]]) as? [String: Any])?["list"] as? [[String: Any]])
        XCTAssertGreaterThan(deep.count, flat.count)

        let providers = try XCTUnwrap((json("config/providers") as? [String: Any])?["providers"] as? [[String: Any]])
        XCTAssertTrue(providers.contains { $0["Prefix"] as? String == "s3" && !(($0["Options"] as? [Any]) ?? []).isEmpty })
        XCTAssertEqual((json("config/listremotes") as? [String: [String]])?["remotes"]?.count, Demo.remotes.count)
        XCTAssertNil(json("core/version"), "anything else falls through")
    }

    func testDemoLibraries() {
        XCTAssertEqual(Demo.demoFavorites().count, 5)
        let recent = Demo.demoRecentlyPlayed()
        XCTAssertEqual(recent.count, 4)
        XCTAssertTrue(recent.allSatisfy { $0.lastPlayedDate < Date() })
        XCTAssertEqual(Demo.theaterMovies.count, 15)
        XCTAssertEqual(Demo.theaterShows.count, 6)
        XCTAssertFalse(Demo.codeEditorDemoContent.isEmpty)
        Demo.injectDemoData()
        XCTAssertNil(Demo.demoPosterImage(forDemoPath: "not-a-demo-path"))
    }

    func testUITestModeIsInactiveInUnitTests() {
        XCTAssertFalse(ESUITestMode.isActive)
        XCTAssertFalse(ESUITestMode.flag("-UITestShowPaywall"))
        XCTAssertNil(ESUITestMode.scene)
        XCTAssertFalse(ESUITestMode.showsPaywall)
        XCTAssertFalse(ESUITestMode.biometricEnabled)
        #if os(macOS)
        XCTAssertFalse(ESUITestMode.isThrowawayGroup(bundleID: "com.blainemiller.ReSpace"),
                       "the production identity's defaults are never wiped")
        #endif
    }
}
