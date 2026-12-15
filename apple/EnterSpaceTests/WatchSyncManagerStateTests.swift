//
//  WatchSyncManagerStateTests.swift
//  EnterSpaceTests
//
//  WatchSyncManager through its test-only initializer: a throwaway directory
//  and defaults suite, a fake pin manager, a fixed media key, a local-only
//  uplink, and passes recorded instead of run. The shared singleton (owner's
//  encrypted store, WCSession, keychain) is never created.
//

import XCTest
import Combine
import CryptoKit
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif
@testable import EnterSpace

@MainActor
private final class FakePinner: WatchSyncPinning {
    var lastPinError: String?
    var covering: OfflinePin?
    var failPins = false
    private(set) var coveringCalls: [(String, String)] = []
    private(set) var pinCalls: [(String, String, Bool)] = []

    func pinCovering(remote: String, path: String) -> OfflinePin? {
        coveringCalls.append((remote, path))
        return covering
    }

    func pin(remote: String, path: String, wifiOnly: Bool) -> OfflinePin? {
        pinCalls.append((remote, path, wifiOnly))
        if failPins { return nil }
        return OfflinePin(remote: remote, path: path, wifiOnly: wifiOnly)
    }

    /// Paths some folder pin already covers, so no single-file pin is made.
    var alreadyCovered: Set<String> = []
    private(set) var filePins: [String: Set<String>] = [:]
    private(set) var unpinned: [String] = []

    func pinFiles(remote: String, paths: [String], wifiOnly: Bool) -> [String] {
        let fresh = paths.filter { !alreadyCovered.contains($0) && !(filePins[remote] ?? []).contains($0) }
        filePins[remote, default: []].formUnion(fresh)
        return fresh
    }

    func unpinFiles(remote: String, paths: [String]) {
        filePins[remote]?.subtract(paths)
        unpinned.append(contentsOf: paths)
    }
}

@MainActor
final class WatchSyncManagerStateTests: XCTestCase {

    private var dir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var pinner: FakePinner!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "watch-sync-manager-state-test" }
    private let mediaKey = SymmetricKey(size: .bits256)

    override func setUp() async throws {
        try await super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-sync-manager-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suiteName = "watch-sync-manager-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        pinner = FakePinner()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
        pinner = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    private func makeManager(kekAvailable: Bool = true, key: SymmetricKey? = nil,
                             useDefaultKey: Bool = true) -> WatchSyncManager {
        let fixedKey = useDefaultKey ? mediaKey : key
        let source = kek
        return WatchSyncManager(
            testingBaseDirectory: dir, defaults: defaults,
            kekSourceProvider: { kekAvailable ? source : nil },
            pinner: pinner,
            mediaKey: { _ in fixedKey })
    }

    private func seedStore(selections: [WatchSyncSelection] = [], uploads: [WatchManifestEntry] = [], rev: Int = 0) throws {
        let store = try WatchSyncStore(at: dir.appendingPathComponent("watchsync.sqlite"), kekSource: kek)
        for selection in selections { XCTAssertTrue(store.upsertSelection(selection)) }
        for entry in uploads { XCTAssertTrue(store.upsertUpload(WatchUploadedItem(entry: entry))) }
        if rev > 0 { store.setManifestRev(rev) }
        store.close()
    }

    private func entry(_ path: String, bytes: Int64 = 100) -> WatchManifestEntry {
        var e = WatchManifestEntry(
            id: WatchManifestEntry.itemID(remote: "Drive", path: path), remote: "Drive", path: path,
            name: (path as NSString).lastPathComponent, folder: "Drive:Media", kind: .photo, version: "1|t")
        e.encryptedBytes = bytes
        return e
    }

    private func awaitNotification(_ name: Notification.Name, during work: () async -> Void) async -> Int {
        var count = 0
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in count += 1 }
        await work()
        NotificationCenter.default.removeObserver(token)
        return count
    }

    // MARK: Opening

    func testOpensTheStoreAndLoadsSavedSelectionsAndTotals() throws {
        let saved = WatchSyncSelection(remote: "Drive", path: "/Media/", createdDate: Date(timeIntervalSince1970: 1_760_000_000))
        try seedStore(selections: [saved], uploads: [entry("Media/a.jpg", bytes: 300), entry("Media/b.jpg", bytes: 200)])
        let manager = makeManager()
        XCTAssertEqual(manager.selections, [saved])
        XCTAssertEqual(manager.publishedItemCount, 2)
        XCTAssertEqual(manager.publishedEncryptedBytes, 500)
        XCTAssertTrue(manager.isSelected(remote: "Drive", path: "Media"))
        XCTAssertTrue(manager.isSelected(remote: "Drive", path: "/Media/"), "paths normalise like pins")
        XCTAssertFalse(manager.isSelected(remote: "Other", path: "Media"))
        XCTAssertEqual(manager.blobCacheDirectory.lastPathComponent, "blobs")
    }

    func testAnUnreadableStoreIsLeftAloneNotRecreated() throws {
        try seedStore(selections: [WatchSyncSelection(remote: "Drive", path: "Media")])
        let wrong = WatchSyncManager(
            testingBaseDirectory: dir, defaults: defaults,
            kekSourceProvider: { .rotatingPassword { "a different password" } },
            pinner: pinner, mediaKey: { _ in self.mediaKey })
        XCTAssertTrue(wrong.selections.isEmpty)
        XCTAssertNil(wrong.syncToWatch(remote: "Drive", path: "Other"),
                     "nothing can be saved into a store that will not open")
        XCTAssertEqual(makeManager().selections.count, 1,
                       "an undecryptable history is never replaced by an empty one")
    }

    func testRestoresTheLastDiagnosticFromDefaults() throws {
        let diagnostic = WatchSyncManager.WatchSyncDiagnostic(
            date: Date(timeIntervalSince1970: 1_780_000_000), trigger: "timer", selectionCount: 1,
            sourceFileCount: 3, mirroredEntryCount: 4, uplinkMode: "iCloud", wcState: "x",
            uploaded: 3, unchanged: 0, failed: 0, firstError: nil, headline: "Published 3", isHealthy: true)
        defaults.set(try JSONEncoder().encode(diagnostic), forKey: WatchSyncManager.WatchSyncDiagnostic.storageKey)
        XCTAssertEqual(makeManager().diagnostic, diagnostic)
    }

    // MARK: Selections

    func testSyncToWatchPersistsPinsAndRequestsAPass() throws {
        let manager = makeManager()
        let posted = NotificationCenter.default.publisher(for: .watchSyncChanged)
        var changes = 0
        let sub = posted.sink { _ in changes += 1 }
        defer { sub.cancel() }

        let selection = try XCTUnwrap(manager.syncToWatch(
            remote: "Drive", path: "/Media/Trips/", photos: true, videos: false, audio: true,
            includeSubfolders: false, quality: .balanced, browseMode: .flat))
        XCTAssertEqual(selection.path, "Media/Trips")
        XCTAssertFalse(selection.syncVideos)
        XCTAssertFalse(selection.includeSubfolders)
        XCTAssertEqual(manager.selections, [selection])
        XCTAssertEqual(manager.scheduledPassTriggers, ["selection-added"])
        XCTAssertEqual(pinner.pinCalls.count, 1)
        XCTAssertEqual(pinner.pinCalls.first?.1, "Media/Trips")
        XCTAssertEqual(pinner.pinCalls.first?.2, true, "watch mirrors stay Wi-Fi only")
        XCTAssertNil(manager.lastErrorMessage)
        XCTAssertGreaterThanOrEqual(changes, 1)

        // Durable: a second manager over the same files sees it.
        XCTAssertEqual(makeManager().selections.map(\.id), [selection.id])
    }

    // MARK: Music selections (an artist, an album or a playlist)

    private func songs(_ paths: String..., remote: String = "Drive") -> [(remote: String, path: String)] {
        paths.map { (remote: remote, path: $0) }
    }

    func testAnAlbumSyncsOnlyItsSongsAndPinsThemAsFiles() throws {
        let manager = makeManager()
        manager.syncMusicToWatch(key: "album:lp", title: "LP",
                                 files: songs("/Music/A/LP/02.mp3", "Music/A/LP/01.mp3"), quality: .compact)
        let selection = try XCTUnwrap(manager.selections.first)
        XCTAssertEqual(manager.selections.count, 1)
        XCTAssertEqual(selection.musicKey, "album:lp")
        XCTAssertEqual(selection.displayName, "LP")
        XCTAssertEqual(selection.path, "Music/A/LP")
        XCTAssertEqual(selection.files, ["Music/A/LP/01.mp3", "Music/A/LP/02.mp3"])
        XCTAssertEqual(selection.ownedPinPaths, ["Music/A/LP/01.mp3", "Music/A/LP/02.mp3"])
        XCTAssertEqual(selection.quality, .compact)
        XCTAssertTrue(selection.syncAudio)
        XCTAssertFalse(selection.syncPhotos)
        XCTAssertFalse(selection.syncVideos)
        XCTAssertEqual(pinner.filePins["Drive"], ["Music/A/LP/01.mp3", "Music/A/LP/02.mp3"])
        XCTAssertTrue(pinner.pinCalls.isEmpty, "the album's folder is never pinned as a whole")
        XCTAssertEqual(manager.scheduledPassTriggers, ["selection-added"])
        XCTAssertTrue(manager.isMusicSelected("album:lp"))
        XCTAssertFalse(manager.isSelected(remote: "Drive", path: "Music/A/LP"),
                       "a music selection is not a folder selection")
        let reloaded = try XCTUnwrap(makeManager().selections.first)
        XCTAssertEqual(reloaded.id, selection.id, "durable")
        XCTAssertEqual(reloaded.musicKey, "album:lp")
        XCTAssertEqual(reloaded.files, selection.files)
        XCTAssertEqual(reloaded.ownedPinPaths, selection.ownedPinPaths)
    }

    func testSongsAFolderPinAlreadyCoversAreNotPinnedOrOwned() throws {
        pinner.alreadyCovered = ["Music/A/LP/01.mp3"]
        let manager = makeManager()
        manager.syncMusicToWatch(key: "album:lp", title: "LP", files: songs("Music/A/LP/01.mp3", "Music/A/LP/02.mp3"))
        XCTAssertEqual(manager.selections.first?.ownedPinPaths, ["Music/A/LP/02.mp3"])
        manager.removeMusicFromWatch(key: "album:lp")
        XCTAssertEqual(pinner.unpinned, ["Music/A/LP/02.mp3"], "only the pins it made are removed")
    }

    func testAPlaylistAcrossRemotesGetsOneSelectionPerRemote() throws {
        let manager = makeManager()
        manager.syncMusicToWatch(key: "playlist:p", title: "Drive Time",
                                 files: songs("Music/A/x.mp3") + songs("Rock/B/y.flac", "Rock/C/z.flac", remote: "NAS"))
        XCTAssertEqual(manager.selections.count, 2)
        let nas = try XCTUnwrap(manager.selections.first { $0.remote == "NAS" })
        XCTAssertEqual(nas.path, "Rock", "the folder the songs share")
        XCTAssertEqual(nas.files, ["Rock/B/y.flac", "Rock/C/z.flac"])
        XCTAssertEqual(manager.selections.first { $0.remote == "Drive" }?.path, "Music/A")

        manager.removeMusicFromWatch(key: "playlist:p")
        XCTAssertTrue(manager.selections.isEmpty)
        XCTAssertEqual(Set(pinner.unpinned), ["Music/A/x.mp3", "Rock/B/y.flac", "Rock/C/z.flac"])
        XCTAssertEqual(manager.scheduledPassTriggers.last, "selection-removed")
        XCTAssertTrue(makeManager().selections.isEmpty)
    }

    func testRemovingOneSelectionKeepsASongAnotherStillLists() throws {
        let manager = makeManager()
        manager.syncMusicToWatch(key: "album:lp", title: "LP", files: songs("Music/A/LP/01.mp3", "Music/A/LP/02.mp3"))
        manager.syncMusicToWatch(key: "playlist:p", title: "Mix", files: songs("Music/A/LP/01.mp3"))
        manager.removeMusicFromWatch(key: "album:lp")
        XCTAssertEqual(pinner.unpinned, ["Music/A/LP/02.mp3"], "the shared song stays offline")
        XCTAssertEqual(manager.selections.first?.ownedPinPaths, ["Music/A/LP/01.mp3"],
                       "and the playlist now owns its pin")
        manager.removeMusicFromWatch(key: "playlist:p")
        XCTAssertEqual(pinner.unpinned, ["Music/A/LP/02.mp3", "Music/A/LP/01.mp3"])
    }

    func testAMusicSelectionFollowsTheLibrary() throws {
        let manager = makeManager()
        manager.syncMusicToWatch(key: "playlist:p", title: "Mix", files: songs("Music/a.mp3", "Music/b.mp3"), quality: .high)
        var library: (title: String, files: [(remote: String, path: String)])? = ("Mix 2", songs("Music/b.mp3", "Music/c.mp3"))
        manager.musicResolver = { _ in library }

        XCTAssertTrue(manager.refreshMusicSelections())
        let selection = try XCTUnwrap(manager.selections.first)
        XCTAssertEqual(selection.files, ["Music/b.mp3", "Music/c.mp3"])
        XCTAssertEqual(selection.title, "Mix 2")
        XCTAssertEqual(selection.quality, .high, "a refresh keeps the chosen quality")
        XCTAssertEqual(selection.ownedPinPaths, ["Music/b.mp3", "Music/c.mp3"])
        XCTAssertEqual(pinner.unpinned, ["Music/a.mp3"], "a song dropped from the playlist is no longer kept offline")
        XCTAssertFalse(manager.refreshMusicSelections(), "nothing changed the second time")

        // An unloaded library, a deleted playlist or an emptied one changes nothing.
        library = nil
        XCTAssertFalse(manager.refreshMusicSelections())
        library = ("Mix 2", [])
        XCTAssertFalse(manager.refreshMusicSelections())
        XCTAssertEqual(manager.selections.first?.files, ["Music/b.mp3", "Music/c.mp3"])
    }

    func testRemovingAMusicSelectionByIdRemovesTheWholeKey() throws {
        let manager = makeManager()
        manager.syncMusicToWatch(key: "artist:a", title: "A", files: songs("Music/A/x.mp3") + songs("M/y.mp3", remote: "NAS"))
        manager.removeSelection(id: try XCTUnwrap(manager.selections.first?.id))
        XCTAssertTrue(manager.selections.isEmpty)
    }

    func testMusicStatusStages() {
        typealias Status = WatchSyncManager.MusicWatchStatus
        XCTAssertEqual(Status(total: 4, downloaded: 1).stage, .downloading)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 1, isSyncing: true).stage, .sending)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 0).stage, .sending, "downloaded, waiting for the pass")
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 4).stage, .done)
        // Once the watch reports what it holds, "done" means it has them all.
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 4, received: 1).stage, .waitingForWatch)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 4, received: 4).stage, .done)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 4, received: 2).fraction, 10.0 / 12.0, accuracy: 0.001)
        XCTAssertEqual(Status(total: 4, downloaded: 0, downloadFailed: 4).stage, .failed)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 3, error: "x.mp3: bad").stage, .failed)
        XCTAssertEqual(Status(total: 4, downloaded: 3, downloadFailed: 1, onWatch: 3).stage, .failed)
        XCTAssertEqual(Status(total: 4, downloaded: 2, onWatch: 0).fraction, 0.25)
        XCTAssertEqual(Status(total: 4, downloaded: 4, onWatch: 4).fraction, 1)
        XCTAssertEqual(Status().fraction, 0)
    }

    func testMusicStatusCountsWhatTheWatchReportsHolding() {
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: "watchSync.watchHeldItems.v1") }
        UserDefaults.standard.removeObject(forKey: "watchSync.watchHeldItems.v1")
        let manager = makeManager()
        manager.syncMusicToWatch(key: "album:lp", title: "LP", files: songs("Music/A/LP/01.mp3", "Music/A/LP/02.mp3"))
        XCTAssertNil(manager.musicStatus(key: "album:lp")?.received, "unknown until the watch has reported")

        let remote = manager.selections.first?.remote ?? ""
        manager.adoptWatchHeldItems([
            WatchManifestEntry.itemID(remote: remote, path: "Music/A/LP/02.mp3"),
            WatchManifestEntry.itemID(remote: remote, path: "Photos/elsewhere.jpg"),
        ])
        XCTAssertEqual(manager.musicStatus(key: "album:lp")?.received, 1, "only this album's songs count")
        XCTAssertEqual(manager.musicFiles(key: "album:lp").map(\.path), ["Music/A/LP/01.mp3", "Music/A/LP/02.mp3"])
    }

    func testMusicStatusIsNilUntilSyncedThenCountsItsSongs() {
        let manager = makeManager()
        XCTAssertNil(manager.musicStatus(key: "album:lp"))
        manager.syncMusicToWatch(key: "album:lp", title: "LP", files: songs("Music/A/LP/01.mp3", "Music/A/LP/02.mp3"))
        let status = manager.musicStatus(key: "album:lp")
        XCTAssertEqual(status?.total, 2)
        XCTAssertEqual(status?.onWatch, 0)
        XCTAssertEqual(status?.stage, .downloading)
    }

    func testCommonFolderOfSongs() {
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: ["a/b/c.mp3", "a/b/d.mp3"]), "a/b")
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: ["a/b/c.mp3", "a/x/d.mp3"]), "a")
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: ["a/b/c.mp3", "ab/c.mp3"]), "")
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: ["a/b/c.mp3", "a/b/c/d.mp3"]), "a/b")
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: ["top.mp3"]), "")
        XCTAssertEqual(WatchSyncSelection.commonFolder(of: []), "")
    }

    func testReselectingAnExistingFolderRerunsThePassWithoutDuplicating() throws {
        let manager = makeManager()
        let first = try XCTUnwrap(manager.syncToWatch(remote: "Drive", path: "Media"))
        let again = try XCTUnwrap(manager.syncToWatch(remote: "Drive", path: "/Media"))
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(manager.selections.count, 1)
        XCTAssertEqual(manager.scheduledPassTriggers, ["selection-added", "selection-reselected"])
        XCTAssertEqual(pinner.pinCalls.count, 1, "no second pin")
    }

    func testAnAlreadyCoveredFolderIsNotPinnedAgain() throws {
        pinner.covering = OfflinePin(remote: "Drive", path: "")
        let manager = makeManager()
        XCTAssertNotNil(manager.syncToWatch(remote: "Drive", path: "Media"))
        XCTAssertTrue(pinner.pinCalls.isEmpty)
    }

    func testAFailedPinKeepsTheSelectionAndSurfacesTheReason() throws {
        pinner.failPins = true
        pinner.lastPinError = "Encryption is locked"
        let manager = makeManager()
        XCTAssertNotNil(manager.syncToWatch(remote: "Drive", path: "Media"), "the selection is kept")
        XCTAssertEqual(manager.selections.count, 1)
        XCTAssertEqual(manager.lastErrorMessage, "Encryption is locked")
        XCTAssertEqual(manager.scheduledPassTriggers, ["selection-added"], "the pass still runs")

        pinner.lastPinError = nil
        let other = makeManager()
        XCTAssertNil(other.lastErrorMessage)
        _ = other.syncToWatch(remote: "Drive", path: "Elsewhere")
        XCTAssertNotNil(other.lastErrorMessage, "a generic message when the pin manager gave no reason")
    }

    func testSavingFailsLoudlyWhenTheStoreCannotOpen() throws {
        let manager = makeManager(kekAvailable: false)
        XCTAssertNil(manager.syncToWatch(remote: "Drive", path: "Media"))
        XCTAssertTrue(manager.selections.isEmpty)
        XCTAssertNotNil(manager.lastErrorMessage)
        let diagnostic = try XCTUnwrap(manager.diagnostic)
        XCTAssertFalse(diagnostic.isHealthy)
        XCTAssertEqual(diagnostic.trigger, "selection-add")
        XCTAssertTrue(pinner.pinCalls.isEmpty, "nothing is pinned for a selection that was not saved")
        XCTAssertTrue(manager.scheduledPassTriggers.isEmpty)
        // The diagnostic is persisted so it survives a relaunch.
        XCTAssertEqual(makeManager(kekAvailable: false).diagnostic?.headline, diagnostic.headline)
    }

    func testRemovingASelectionDropsItAndRequestsAPass() throws {
        let manager = makeManager()
        let selection = try XCTUnwrap(manager.syncToWatch(remote: "Drive", path: "Media"))
        manager.removeFromWatch(remote: "Drive", path: "Elsewhere")
        XCTAssertEqual(manager.selections.count, 1, "an unknown folder is ignored")

        manager.removeSelection(id: UUID())
        XCTAssertEqual(manager.selections.count, 1, "an unknown id is ignored")

        manager.removeSelection(id: selection.id)
        XCTAssertTrue(manager.selections.isEmpty)
        XCTAssertEqual(manager.scheduledPassTriggers.last, "selection-removed")
        XCTAssertTrue(makeManager().selections.isEmpty, "the deletion is durable")
    }

    func testUpdatingFiltersPersistsAndRequestsAPass() throws {
        let manager = makeManager()
        var selection = try XCTUnwrap(manager.syncToWatch(remote: "Drive", path: "Media"))
        selection.syncVideos = false
        selection.maxSourceBytes = 50_000_000
        manager.updateSelection(selection)
        XCTAssertEqual(manager.selections.first?.syncVideos, false)
        XCTAssertEqual(manager.scheduledPassTriggers.last, "filters-changed")
        XCTAssertEqual(makeManager().selections.first?.maxSourceBytes, 50_000_000)

        let before = manager.scheduledPassTriggers.count
        manager.updateSelection(WatchSyncSelection(remote: "Nope", path: "x"))
        XCTAssertEqual(manager.scheduledPassTriggers.count, before, "an unknown selection is ignored")
    }

    // MARK: Passes

    func testPassWithNothingSelectedExplainsItself() async {
        let manager = makeManager()
        await manager.syncNow(trigger: "manual")
        XCTAssertEqual(manager.diagnostic?.headline, "No folders are marked Sync to Watch yet.")
        XCTAssertEqual(manager.diagnostic?.trigger, "manual")
        XCTAssertEqual(manager.diagnostic?.isHealthy, false)
        XCTAssertFalse(manager.isSyncing)
    }

    func testUnsyncingTheLastFolderPublishesAnEmptyManifestAndPrunes() async throws {
        let item = entry("Media/a.jpg")
        try seedStore(uploads: [item], rev: 4)
        let manager = makeManager()
        XCTAssertEqual(manager.publishedItemCount, 1)
        try FileManager.default.createDirectory(at: manager.blobCacheDirectory, withIntermediateDirectories: true)
        let blob = manager.blobCacheDirectory.appendingPathComponent("\(item.id).esw")
        try Data("ciphertext".utf8).write(to: blob)

        await manager.syncNow(trigger: "selection-removed")

        XCTAssertEqual(manager.publishedItemCount, 0)
        XCTAssertEqual(manager.publishedEncryptedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path), "the cached blob is dropped")
        let manifest = manager.blobCacheDirectory.appendingPathComponent("manifest.esw")
        let sealed = try Data(contentsOf: manifest)
        let json = try WatchMediaCrypto.decrypt(sealed, key: mediaKey)
        let decoded = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: json)
        XCTAssertEqual(decoded.rev, 5, "the revision advances so the watch refreshes")
        XCTAssertTrue(decoded.entries.isEmpty)
    }

    func testPassReportsAMissingMediaKey() async throws {
        try seedStore(selections: [WatchSyncSelection(remote: "Drive", path: "Media")])
        let manager = makeManager(key: nil, useDefaultKey: false)
        XCTAssertEqual(manager.selections.count, 1)
        await manager.syncNow(trigger: "manual")
        XCTAssertEqual(manager.diagnostic?.firstError, "watch media key unavailable")
        XCTAssertEqual(manager.lastErrorMessage, "Could not create the watch media key in the Keychain.")
        XCTAssertFalse(manager.isSyncing)
    }

    func testPassOverAnEmptyMirrorReportsZeroSourceFiles() async throws {
        try seedStore(selections: [WatchSyncSelection(remote: "qa-watch-remote-none", path: "Media")])
        let manager = makeManager()
        let changes = await awaitNotification(.watchSyncChanged) {
            await manager.syncNow(trigger: "manual")
        }
        let diagnostic = try XCTUnwrap(manager.diagnostic)
        XCTAssertTrue(diagnostic.headline.hasPrefix("0 source files"), diagnostic.headline)
        XCTAssertFalse(diagnostic.isHealthy)
        XCTAssertEqual(diagnostic.uplinkMode, "local-only")
        XCTAssertEqual(diagnostic.selectionCount, 1)
        XCTAssertEqual(diagnostic.uploaded, 0)
        XCTAssertNotNil(manager.lastSyncDate)
        XCTAssertNotNil(manager.selections.first?.lastSyncedDate, "the selection row records the pass")
        XCTAssertEqual(manager.selections.first?.itemCount, 0)
        XCTAssertFalse(manager.isSyncing)
        XCTAssertNil(manager.syncProgress)
        XCTAssertTrue(manager.liveSelectionRollups.isEmpty)
        XCTAssertGreaterThanOrEqual(changes, 2, "the pass announces its start and its end")
        XCTAssertNotNil(manager.watchLinkStatus)
        // The pass result is persisted for the next launch.
        XCTAssertEqual(makeManager().diagnostic?.headline, diagnostic.headline)
    }

    func testBackgroundPassesAreDeferredWhileMediaIsInUse() async throws {
        try seedStore(selections: [WatchSyncSelection(remote: "Drive", path: "Media")])
        let manager = makeManager()
        ActiveUseGate.shared.begin()
        await manager.syncNow(trigger: "timer")
        ActiveUseGate.shared.end()
        XCTAssertNil(manager.diagnostic, "a deferred background pass leaves no diagnostic")
        XCTAssertNil(manager.lastSyncDate)

        ActiveUseGate.shared.begin()
        await manager.syncNow(trigger: "manual")
        ActiveUseGate.shared.end()
        XCTAssertNotNil(manager.diagnostic, "an explicit action is never deferred")
    }

    #if canImport(WatchConnectivity) && !os(macOS)
    func testForceResendClearsTheLedgerAndRefreshesTheLinkStatus() {
        let manager = makeManager()
        manager.forceResendAllToWatch()
        XCTAssertNotNil(manager.watchLinkStatus)
        manager.pushToWatchNow()
        XCTAssertNotNil(defaults.data(forKey: "watchSync.wcDeliveryLedger.v1"),
                        "the emptied ledger is persisted")
    }
    #endif

    // MARK: Mirror source adapter

    func testMirrorReaderReportsNothingForAnUnpinnedRemote() async {
        let reader = OfflineMirrorSourceReader()
        let files = await reader.mediaFiles(remote: "qa-watch-remote-none", underPath: "Media")
        XCTAssertTrue(files.isEmpty)
        let available = await reader.sourceAvailable(remote: "qa-watch-remote-none", underPath: "Media")
        XCTAssertFalse(available)
        do {
            _ = try await reader.plaintextTempFile(remote: "qa-watch-remote-none", filePath: "Media/a.jpg")
            XCTFail("an unpinned file has no mirror to decrypt")
        } catch {}
        do {
            _ = try await reader.plaintextData(remote: "qa-watch-remote-none", filePath: "Media/a.jpg", maxBytes: 10)
            XCTFail("an unpinned file has no mirror to read")
        } catch {}
    }

    #if canImport(WatchConnectivity) && !os(macOS)
    // MARK: Watch requests over WatchConnectivity

    private func ask(_ manager: WatchSyncManager, _ message: [String: Any]) async -> [String: Any] {
        await withCheckedContinuation { continuation in
            manager.session(.default, didReceiveMessage: message, replyHandler: { continuation.resume(returning: $0) })
        }
    }

    func testWatchRequestsAreAnsweredFromTheCiphertextCache() async throws {
        let manager = makeManager()
        let unknown = await ask(manager, ["junk": 1])
        XCTAssertEqual(unknown[WatchSyncSchema.wcErrorField] as? String, "unknown request")
        let other = await ask(manager, [WatchSyncSchema.wcRequestField: "bogus"])
        XCTAssertEqual(other[WatchSyncSchema.wcErrorField] as? String, "unknown request")

        let none = await ask(manager, [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestManifest])
        XCTAssertEqual(none[WatchSyncSchema.wcErrorField] as? String, "no manifest")

        try FileManager.default.createDirectory(at: manager.blobCacheDirectory, withIntermediateDirectories: true)
        let sealed = Data("sealed manifest bytes".utf8)
        try sealed.write(to: manager.blobCacheDirectory.appendingPathComponent("manifest.esw"))
        let served = await ask(manager, [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestManifest])
        XCTAssertEqual(served[WatchSyncSchema.wcManifestDataField] as? Data, sealed)

        let missing = await ask(manager, [WatchSyncSchema.wcRequestField: WatchSyncSchema.wcRequestItem,
                                          WatchSyncSchema.wcItemIdField: "not-cached"])
        XCTAssertEqual(missing[WatchSyncSchema.wcErrorField] as? String, "not cached")
    }
    #endif
}
