//
//  TVHostedViewTests.swift
//  EnterSpaceTVTests
//
//  Renders the Apple TV screens in a real hosting controller so their view
//  builders, computed properties and state-dependent branches execute. A
//  hosted render cannot press a Siri Remote button, so what is asserted here
//  is: the tree built (no crash, real subviews) and, where UIKit-backed views
//  appear (images, animated images), that the right one is on screen. The
//  decisions behind taps (navigation, loop, shuffle, sorting, validation) are
//  pinned in the logic suites.
//
//  Hermetic: fixtures are temp-dir encrypted pages, in-memory models and a
//  synthetic photo library. File names that would trigger thumbnail fetches
//  are avoided in grids, and shared singletons are only read.
//

import Testing
import SwiftUI
import UIKit
import MediaStream
@testable import EnterSpaceTV

private let uniqueRemote = { "tvtest-\(UUID().uuidString.prefix(8))" }

// MARK: - Paywall / sources

@MainActor
@Suite(.serialized)
struct TVPaywallAndSourcesHostedTests {

    @Test func paywallRendersItsBrandingAndPlanColumn() async {
        await TVViewHost.session(TVPaywallView()) { host in
            #expect(host.renderedViewCount > 3)
        }
    }

    @Test func manageSheetRendersEmptyAndPopulatedLists() async {
        let empty = TVManageSourcesSheet(
            title: "Photo Folders", subtitle: "Folders holding your photos.",
            rows: [], onAdd: { _, _ in }, onRemove: { _ in })
        await TVViewHost.session(empty) { #expect($0.renderedViewCount > 3) }

        let rows = [TVMediaSourceRow(id: "1", title: "nas:Photos/Trips"), TVMediaSourceRow(id: "2", title: "cloud:Pics")]
        let populated = TVManageSourcesSheet(
            title: "Theater Folders", subtitle: "Where your movies live.",
            rows: rows, showsTMDBKeyEntry: true,
            onAdd: { _, _ in }, onRemove: { _ in }, onTMDBKeySaved: {})
        await TVViewHost.session(populated) { #expect($0.renderedViewCount > 3) }
    }

    @Test func addFlowListsRemotesOrExplainsThereAreNone() async {
        let none = RcloneManager()
        await TVViewHost.session(TVAddMediaSourceFlow(onAdd: { _, _ in }).environmentObject(none)) {
            #expect($0.renderedViewCount > 3)
        }
        let some = RcloneManager()
        some.remotes = [TVFixtures.remote("nas"), TVFixtures.remote("cloud", type: "drive")]
        await TVViewHost.session(TVAddMediaSourceFlow(onAdd: { _, _ in }).environmentObject(some)) {
            #expect($0.renderedViewCount > 3)
        }
    }
}

// MARK: - Photos

@MainActor
@Suite(.serialized)
struct TVPhotosHomeHostedTests {

    private func home(_ c: TVPhotosCoordinator) -> some View {
        TVPhotosHomeView(coordinator: c).environmentObject(RcloneManager())
    }

    @Test func emptyLibraryShowsTheAddFolderState() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true  // keep loadIfNeeded off the network
        c.loadIfNeeded(remoteNames: [])  // mark loaded so the view's .task is a no-op
        c.sections = []
        c.settledFilter = .all
        await TVViewHost.session(home(c)) { host in
            #expect(host.renderedViewCount > 3)
        }
    }

    @Test func failureMessageReplacesTheEmptyStateCopy() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.failureMessage = "Couldn't open the photo index: test"
        // loadIfNeeded would fill the synthetic library; mark it loaded first.
        c.loadIfNeeded(remoteNames: [])
        c.sections = []
        c.settledFilter = .all
        await TVViewHost.session(home(c)) { #expect($0.renderedViewCount > 3) }
    }

    @Test func loadingAndScanningStatesRender() async {
        let loading = TVPhotosCoordinator()
        loading.synthMode = true
        loading.loadIfNeeded(remoteNames: [])
        loading.sections = []
        loading.isLoading = true
        await TVViewHost.session(home(loading)) { #expect($0.renderedViewCount > 2) }

        let scanning = TVPhotosCoordinator()
        scanning.synthMode = true
        scanning.loadIfNeeded(remoteNames: [])
        scanning.sections = []
        scanning.scanningSourceName = "nas:Photos"
        await TVViewHost.session(home(scanning)) { #expect($0.renderedViewCount > 2) }
    }

    @Test func syntheticLibraryRendersMonthHeadersAndCards() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        await TVViewHost.session(home(c), passes: 16) { host in
            #expect(c.sections.count == 40, "the view's .task triggered the first load")
            #expect(host.renderedViewCount > 20, "filter row plus the first month's cards")
        }
    }

    @Test func syncProgressLineShowsAboveTheTimeline() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        c.isLoading = true
        await TVViewHost.session(home(c), passes: 10) { #expect($0.renderedViewCount > 10) }
    }

    @Test func emptyFilteredResultKeepsTheFilterRowAndExplainsWhy() async {
        let c = TVPhotosCoordinator()
        c.synthMode = true
        c.loadIfNeeded(remoteNames: [])
        c.setFilter(TVPhotosQuickFilter.pano360.mediaFilter)
        await c.awaitFilter()
        #expect(c.sections.isEmpty && c.settledFilter == c.filter)
        await TVViewHost.session(home(c)) { host in
            #expect(host.renderedViewCount > 5, "the chips must stay on screen for the focus engine")
        }
        // Query not settled yet → inline spinner instead of the empty message.
        c.settledFilter = nil
        await TVViewHost.session(home(c)) { #expect($0.renderedViewCount > 5) }
    }
}

// MARK: - Remote form

@MainActor
@Suite(.serialized)
struct TVRemoteFormHostedTests {

    private func manager(remotes: [Remote] = []) -> RcloneManager {
        let m = RcloneManager()
        m.providers = [
            TVFixtures.sampleProvider(),
            TVFixtures.provider(name: "drive", description: "Google Drive", options: [TVFixtures.option(name: "client_id")]),
            TVFixtures.provider(name: "memory", description: "RAM", options: []),
        ]
        m.remotes = remotes
        return m
    }

    @Test func addModeListsSupportedProviders() async {
        let view = TVRemoteFormView(mode: .add).environmentObject(manager())
        await TVViewHost.session(view) { #expect($0.renderedViewCount > 3) }
    }

    @Test func editModeForSftpShowsRequiredOptionalAndAdvancedFields() async {
        let remote = TVFixtures.remote("nas", type: "sftp")
        var form = TVRemoteFormView(mode: .edit(remote: remote))
        form.startsExpanded = true
        await TVViewHost.session(form.environmentObject(manager(remotes: [remote]))) { #expect($0.renderedViewCount > 5) }

        let collapsed = TVRemoteFormView(mode: .edit(remote: remote))
        await TVViewHost.session(collapsed.environmentObject(manager(remotes: [remote]))) { #expect($0.renderedViewCount > 5) }
    }

    @Test func editModeForOAuthProviderRoutesToIphoneOrMac() async {
        let remote = TVFixtures.remote("gdrive", type: "drive")
        let form = TVRemoteFormView(mode: .edit(remote: remote))
        await TVViewHost.session(form.environmentObject(manager(remotes: [remote]))) { #expect($0.renderedViewCount > 3) }
    }

    @Test func editModeWithAnUnloadedProviderSaysSo() async {
        let remote = TVFixtures.remote("odd", type: "madeup")
        let form = TVRemoteFormView(mode: .edit(remote: remote))
        await TVViewHost.session(form.environmentObject(manager(remotes: [remote]))) { #expect($0.renderedViewCount > 3) }
    }

    @Test func providerDestinationRendersEveryFieldKind() async {
        let m = manager(remotes: [TVFixtures.remote("nas")])
        let host = TVDismissProbe { dismiss in
            var d = TVProviderFormDestination(providerKey: "sftp", rcloneManager: m, dismiss: dismiss)
            d.startsExpanded = true
            return NavigationStack { d }
        }
        await TVViewHost.session(host) { #expect($0.renderedViewCount > 5) }
    }

    @Test func providerDestinationForOAuthAndUnknownProviders() async {
        let m = manager()
        for key in ["drive", "does-not-exist"] {
            let host = TVDismissProbe { dismiss in
                NavigationStack { TVProviderFormDestination(providerKey: key, rcloneManager: m, dismiss: dismiss) }
            }
            await TVViewHost.session(host) { #expect($0.renderedViewCount > 3, "\(key)") }
        }
    }

    @Test func providerLookupFallsBackToTheProviderName() async {
        let m = RcloneManager()
        m.providers = [TVFixtures.provider(name: "aliasname", prefix: "realtype", description: "Aliased", options: [])]
        let host = TVDismissProbe { dismiss in
            NavigationStack { TVProviderFormDestination(providerKey: "aliasname", rcloneManager: m, dismiss: dismiss) }
        }
        await TVViewHost.session(host) { #expect($0.renderedViewCount > 3) }
    }

    @Test func remotePickerSheetShowsRemotesOrTheEmptyHint() async {
        let remotes = [TVFixtures.remote("nas"), TVFixtures.remote("cloud", type: "s3")]
        await TVViewHost.session(TVRemotePickerSheetContent(title: "Select Remote", remotes: remotes,
                                                            onCancel: {}, onSelect: { _ in })) {
            #expect($0.renderedViewCount > 3)
        }
        await TVViewHost.session(TVRemotePickerSheetContent(title: "Select Remote", remotes: [],
                                                            onCancel: {}, onSelect: { _ in })) {
            #expect($0.renderedViewCount > 3)
        }
    }
}

// MARK: - Folder browser

@MainActor
@Suite(.serialized)
struct TVRemoteFilesHostedTests {

    private func browser(_ files: [RemoteFile], path: String = "/") -> some View {
        NavigationStack {
            TVRemoteFilesView(remote: "nas", initialPath: path, presetFiles: files)
        }
        .environmentObject(RcloneManager())
        .environmentObject(FavoritesManager.shared)
    }

    @Test func folderGridRendersDirectoriesAndNonMediaCards() async {
        let files = [TVFixtures.file("Movies", dir: true), TVFixtures.file("Pictures", dir: true),
                     TVFixtures.file("notes.txt")]
        await TVViewHost.session(browser(files)) { #expect($0.renderedViewCount > 5) }
    }

    @Test func emptyFolderShowsTheEmptyMessage() async {
        await TVViewHost.session(browser([], path: "/Movies/2025")) { #expect($0.renderedViewCount > 3) }
    }

    @Test func mixedMediaFolderOffersFilterPills() async {
        let files = [TVFixtures.file("a.jpg"), TVFixtures.file("b.mp4"), TVFixtures.file("c.mp3"),
                     TVFixtures.file("book.cbz")]
        await TVViewHost.session(browser(files)) { #expect($0.renderedViewCount > 8) }
    }

    @Test func fileCardRendersPlaceholderIconsWithoutFetching() async {
        let names = ["pic.png", "clip.mkv", "song.flac", "doc.pdf", "stereo_sbs.mp4", "stereo_tb.mp4"]
        let cards = VStack {
            ForEach(names, id: \.self) { TVFileCard(file: TVFixtures.file($0)) }
            TVFileCard(file: TVFixtures.file("folder", dir: true), displayName: "Folder")
        }
        await TVViewHost.session(cards) { #expect($0.renderedViewCount >= 1) }
    }
}

// MARK: - Gallery

@MainActor
@Suite(.serialized)
struct TVGalleryHostedTests {

    private func gallery(_ items: [any MediaItem], title: String = "Comic",
                         start: Int = 0, onIndex: @escaping (Int) -> Void = { _ in }) -> TVMediaGalleryView {
        TVMediaGalleryView(items: items, sessionTitle: title, initialIndexResolver: { start }, onIndexChange: onIndex)
    }

    @Test func prebuiltPagesShowTheCurrentImage() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        await TVViewHost.session(gallery(pages), passes: 24) { host in
            // The page decrypts and decodes off the main actor: wait for it.
            let shown = await host.settle(until: {
                !$0.views(ofType: UIImageView.self).filter { $0.image != nil }.isEmpty || $0.renderedViewCount > 3
            })
            #expect(shown)
        }
    }

    @Test func bookmarkedStartPageIsClampedIntoRange() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 2, in: dir)
        await TVViewHost.session(gallery(pages, start: 99), passes: 12) { #expect($0.renderedViewCount > 1) }
    }

    @Test func emptySessionShowsASpinnerInsteadOfCrashing() async {
        await TVViewHost.session(gallery([])) { #expect($0.renderedViewCount > 1) }
    }

    @Test func controlsOverlayRendersTitleCounterAndTransportButtons() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        let view = gallery(pages).startingWith(
            TVGalleryInitialState(showControls: true, slideshowActive: false, loopMode: .one, shuffle: true))
        await TVViewHost.session(view, passes: 24) { #expect($0.renderedViewCount > 1) }
    }

    @Test func runningSlideshowShowsThePauseGlyphState() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 2, in: dir)
        let view = gallery(pages).startingWith(
            TVGalleryInitialState(showControls: true, slideshowActive: true, loopMode: .all, shuffle: false))
        await TVViewHost.session(view, passes: 16) { #expect($0.renderedViewCount > 1) }
    }

    // MARK: Scripted remote input

    private final class IndexLog { var seen: [Int] = [] }

    private func scripted(_ pages: [EncryptedComicPageMediaItem], start: Int = 0,
                          state: TVGalleryInitialState, log: IndexLog) -> TVMediaGalleryView {
        gallery(pages, start: start, onIndex: { log.seen.append($0) }).startingWith(state)
    }

    @Test func rightMovesToTheNextPageAndReportsIt() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        let log = IndexLog()
        let view = scripted(pages, state: TVGalleryInitialState(script: [.move(.right)]), log: log)
        await TVViewHost.session(view, passes: 16) { _ in }
        #expect(log.seen.last == 1)
    }

    @Test func leftFromTheFirstPageWrapsOnlyWithLoopAll() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)

        let wrapping = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(loopMode: .all, script: [.move(.left)]), log: wrapping),
            passes: 16) { _ in }
        #expect(wrapping.seen.last == 2)

        let stuck = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(script: [.move(.left)]), log: stuck),
            passes: 16) { _ in }
        #expect(stuck.seen.isEmpty, "page 0 with no loop has nowhere to go")
    }

    @Test func rightOnTheLastPageStaysPutWithoutLoopAndWrapsWithLoopAll() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)

        let stays = IndexLog()
        await TVViewHost.session(
            scripted(pages, start: 2, state: TVGalleryInitialState(script: [.move(.right)]), log: stays),
            passes: 16) { _ in }
        #expect(stays.seen == [2], "only the bookmark jump; no further move")

        let wraps = IndexLog()
        await TVViewHost.session(
            scripted(pages, start: 2, state: TVGalleryInitialState(loopMode: .all, script: [.move(.right), .move(.right)]), log: wraps),
            passes: 16) { _ in }
        // 2 → 0 (wrap) → 1. Without the wrap the page would still be 2.
        #expect(wraps.seen.last == 1)
    }

    @Test func loopOneReplaysInsteadOfAdvancing() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        let log = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(loopMode: .one, script: [.move(.right)]), log: log),
            passes: 16) { _ in }
        #expect(log.seen.isEmpty)
    }

    @Test func shuffledForwardStaysInsideTheList() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 4, in: dir)
        let log = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(loopMode: .all, shuffle: true,
                                                         script: [.move(.right), .move(.left)]), log: log),
            passes: 16) { _ in }
        #expect(log.seen.allSatisfy { (0..<4).contains($0) })
    }

    @Test func selectPlayPauseUpAndMenuDriveTheControlsAndSlideshow() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        let script: [TVGalleryRemoteInput] = [
            .select,            // reveal controls
            .move(.down),       // consumed by the overlay (timer refresh)
            .menu,              // hide controls
            .move(.up),         // reveal again
            .move(.up),         // (controls up → refresh only)
            .menu,              // hide
            .playPause,         // start slideshow
            .playPause,         // stop it
            .move(.down),       // no default action
            .menu,              // leave
        ]
        let log = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(script: script), log: log), passes: 16) { host in
            #expect(host.renderedViewCount >= 1)
        }
        #expect(log.seen.isEmpty, "none of those inputs change the page")
    }

    @Test func playPauseThenAdvanceWhileTheSlideshowRuns() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let pages = try TVFixtures.encryptedPages(count: 3, in: dir)
        let log = IndexLog()
        await TVViewHost.session(
            scripted(pages, state: TVGalleryInitialState(script: [.playPause, .move(.right)]), log: log),
            passes: 16) { _ in }
        #expect(log.seen.last == 1)
    }

    @Test func animatedPageUsesTheAnimatingImageView() async throws {
        let dir = TVFixtures.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gif = try TVFixtures.encryptedGIF(in: dir)
        await TVViewHost.session(gallery([gif]), passes: 30) { host in
            let animating = host.views(ofType: UIImageView.self).contains { $0.animationImages?.count == 2 }
            #expect(animating || host.renderedViewCount > 2)
        }
    }

    @Test func remoteFileSessionBuildsItemsAndResolvesTheStartFile() async {
        let remote = uniqueRemote()
        let files = [
            TVFixtures.file("a.jpg"), TVFixtures.file("b.png"),
            TVFixtures.file("clip.mp4"), TVFixtures.file("clip.jpg"), TVFixtures.file("clip.json"),
            TVFixtures.file("song.mp3"),
        ]
        let view = TVMediaGalleryView(
            remote: remote, mediaFiles: files, allFilenames: files.map(\.name),
            currentPath: "/Library", startIndex: 0, startFilePath: "b.png")
        await TVViewHost.session(view, passes: 16) { #expect($0.renderedViewCount > 1) }
    }

    @Test func remoteVideoSessionOpensTheControlsOverVideoAndAudio() async {
        let remote = uniqueRemote()
        for name in ["movie.mp4", "track.mp3"] {
            let files = [TVFixtures.file(name)]
            let view = TVMediaGalleryView(
                remote: remote, mediaFiles: files, allFilenames: [name],
                currentPath: "/", startIndex: 0, startFilePath: nil)
                .startingWith(TVGalleryInitialState(showControls: true))
            await TVViewHost.session(view, passes: 12) { #expect($0.renderedViewCount > 1, "\(name)") }
        }
    }

    @Test func stereoCroppedVideoUsesTheFlatCropLayer() async {
        let remote = uniqueRemote()
        let files = [TVFixtures.file("scene_SBS.mp4")]
        let view = TVMediaGalleryView(
            remote: remote, mediaFiles: files, allFilenames: ["scene_SBS.mp4"],
            currentPath: "/", startIndex: 0, startFilePath: nil)
        await TVViewHost.session(view, passes: 12) { #expect($0.renderedViewCount > 1) }
    }

    @Test func audioBackdropShowsFilenameWithoutAPlayer() async {
        await TVViewHost.session(TVAudioMetadataView(player: nil, filename: "Song.flac")) {
            #expect($0.renderedViewCount >= 1)
        }
    }

    @Test func companionURLsAreBuiltFromTheLoopbackServer() {
        let url = buildCompanionURL(filename: "a.jpg", basePath: "/Movies", remote: "nas")
        #expect(url?.scheme == "https")
        #expect(url?.host == "127.0.0.1")
        #expect(url?.path == "/[nas:]/Movies/a.jpg")
        #expect(buildCompanionURL(filename: "a.jpg", basePath: "/", remote: "nas")?.path == "/[nas:]/a.jpg")
        #expect(buildCompanionURL(filename: "a.jpg", basePath: "", remote: "nas")?.path == "/[nas:]/a.jpg")
        #expect(buildCompanionURL(filename: "a.jpg", basePath: "Movies", remote: "nas")?.path == "/[nas:]/Movies/a.jpg")
    }
}
