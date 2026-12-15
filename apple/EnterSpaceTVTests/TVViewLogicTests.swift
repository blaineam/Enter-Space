//
//  TVViewLogicTests.swift
//  EnterSpaceTVTests
//
//  The rules the Apple TV screens apply before anything is drawn: paywall
//  plan rows and badges, add/edit-remote field rules, folder-browser sort and
//  filter, card classification, the manage-sources sheet and the Photos grid
//  window. Pure functions over in-memory models; no rendering.
//

import Testing
import SwiftUI
import MediaStream
@testable import EnterSpaceTV

// MARK: - Paywall

@MainActor
struct TVPaywallLogicTests {
    private let monthly = SubscriptionProduct.monthly.rawValue
    private let yearly = SubscriptionProduct.yearly.rawValue
    private let lifetime = SubscriptionProduct.lifetime.rawValue

    @Test func planNamesCoverEveryProductAndFallBackToActive() {
        #expect(TVPaywallLogic.planName(activeProductID: lifetime) == "Lifetime Access")
        #expect(TVPaywallLogic.planName(activeProductID: yearly) == "Yearly Plan")
        #expect(TVPaywallLogic.planName(activeProductID: monthly) == "Monthly Plan")
        #expect(TVPaywallLogic.planName(activeProductID: "com.other.thing") == "Active")
    }

    @Test func lifetimeOwnersSeeOnlyTheLifetimeRow() {
        let bought = TVPaywallLogic.hasLifetime(isGrandfathered: false, activeProductID: lifetime)
        let grandfathered = TVPaywallLogic.hasLifetime(isGrandfathered: true, activeProductID: nil)
        let subscriber = TVPaywallLogic.hasLifetime(isGrandfathered: false, activeProductID: yearly)
        #expect(bought && grandfathered && !subscriber)
        #expect(TVPaywallLogic.isHidden(productID: monthly, hasLifetime: true))
        #expect(TVPaywallLogic.isHidden(productID: yearly, hasLifetime: true))
        #expect(!TVPaywallLogic.isHidden(productID: lifetime, hasLifetime: true))
        #expect(!TVPaywallLogic.isHidden(productID: monthly, hasLifetime: false))
    }

    @Test func currentAndGrandfatheredRowsCannotBePurchased() {
        #expect(!TVPaywallLogic.isSelectable(productID: yearly, activeProductID: yearly, isGrandfathered: false))
        #expect(!TVPaywallLogic.isSelectable(productID: lifetime, activeProductID: nil, isGrandfathered: true))
        #expect(TVPaywallLogic.isSelectable(productID: lifetime, activeProductID: yearly, isGrandfathered: false))
        #expect(TVPaywallLogic.isSelectable(productID: monthly, activeProductID: nil, isGrandfathered: false))
        #expect(TVPaywallLogic.isSelectable(productID: monthly, activeProductID: nil, isGrandfathered: true),
                "grandfathering only locks the lifetime row")
    }

    @Test func badgesFollowCurrentThenEarlySupporterThenBestValue() {
        #expect(TVPaywallLogic.badge(productID: yearly, activeProductID: yearly, isGrandfathered: false) == .currentPlan)
        #expect(TVPaywallLogic.badge(productID: lifetime, activeProductID: nil, isGrandfathered: true) == .earlySupporter)
        #expect(TVPaywallLogic.badge(productID: yearly, activeProductID: nil, isGrandfathered: false) == .bestValue)
        #expect(TVPaywallLogic.badge(productID: monthly, activeProductID: nil, isGrandfathered: false) == .none)
        #expect(TVPaywallLogic.badge(productID: lifetime, activeProductID: nil, isGrandfathered: false) == .none)
    }

    @Test func detailLinesMatchTheProductKind() {
        #expect(TVPaywallLogic.detail(productID: monthly, isGrandfathered: false) == .billedMonthly)
        #expect(TVPaywallLogic.detail(productID: yearly, isGrandfathered: true) == .freeTrial)
        #expect(TVPaywallLogic.detail(productID: lifetime, isGrandfathered: false) == .oneTimePurchase)
        #expect(TVPaywallLogic.detail(productID: lifetime, isGrandfathered: true) == .includedFree)
        #expect(!TVPaywallLogic.showsPrice(productID: lifetime, isGrandfathered: true))
        #expect(TVPaywallLogic.showsPrice(productID: lifetime, isGrandfathered: false))
        #expect(TVPaywallLogic.showsPrice(productID: yearly, isGrandfathered: true))
    }
}

// MARK: - Remote form

@MainActor
struct TVRemoteFormLogicTests {
    private typealias F = TVFixtures

    @Test func optionsAreBucketedAndConfiguratorHiddenOnesDropped() {
        let groups = TVRemoteFormLogic.optionGroups(of: F.sampleProvider().options)
        #expect(groups.required.map(\.name) == ["host", "user"])
        #expect(groups.optional.map(\.name) == ["pass", "key_use_agent", "root_folder", "remote"])
        #expect(groups.advanced.map(\.name) == ["idle_timeout", "secret"])
        let all = (groups.required + groups.optional + groups.advanced).map(\.name)
        #expect(!all.contains("token"), "Hide bit 2 (configurator) removes OAuth token blobs")
    }

    @Test func commandLineOnlyHiddenOptionsStayVisible() {
        let host = F.option(name: "host", required: true, hide: 1)
        let both = F.option(name: "x", hide: 3)
        let groups = TVRemoteFormLogic.optionGroups(of: [host, both])
        #expect(groups.required.map(\.name) == ["host"], "Hide bit 1 only hides it from rclone flags")
        #expect(groups.optional.isEmpty)
        #expect(TVRemoteFormLogic.optionGroups(of: nil).required.isEmpty)
    }

    @Test func advancedWinsOverRequired() {
        let o = F.option(name: "both", required: true, advanced: true)
        let groups = TVRemoteFormLogic.optionGroups(of: [o])
        #expect(groups.advanced.count == 1 && groups.required.isEmpty)
    }

    @Test func pathAndRemoteLocationFieldsAreRecognisedByName() {
        for name in ["root_folder", "PATH", "bucket", "directory", "dir_cache", "base_path"] {
            #expect(TVRemoteFormLogic.isPathField(F.option(name: name)), "\(name)")
        }
        for name in ["host", "user", "port", "remote"] {
            #expect(!TVRemoteFormLogic.isPathField(F.option(name: name)), "\(name)")
        }
        for name in ["remote", "Upstreams", "original", "WRAPPED"] {
            #expect(TVRemoteFormLogic.isRemoteLocationField(F.option(name: name)), "\(name)")
            #expect(TVRemoteFormLogic.isRemoteLocationFieldKey(name), "\(name)")
        }
        #expect(!TVRemoteFormLogic.isRemoteLocationField(F.option(name: "remote_path")))
    }

    @Test func fieldKeyPrefersNameThenFieldNameThenHelpHash() {
        #expect(TVRemoteFormLogic.fieldKey(for: F.option(name: "host", fieldName: "Host")) == "host")
        #expect(TVRemoteFormLogic.fieldKey(for: F.option(name: "", fieldName: "Port")) == "Port")
        let nameless = TVRemoteFormLogic.fieldKey(for: F.option(help: "some help"))
        #expect(nameless.hasPrefix("opt_"))
        #expect(nameless == TVRemoteFormLogic.fieldKey(for: F.option(help: "some help")))
        #expect(nameless != TVRemoteFormLogic.fieldKey(for: F.option(help: "other help")),
                "two nameless options must not share a key")
    }

    @Test func labelsPreferFieldNameAndCapitalize() {
        #expect(TVRemoteFormLogic.displayLabel(for: F.option(name: "host", fieldName: "host name")) == "Host Name")
        #expect(TVRemoteFormLogic.displayLabel(for: F.option(name: "key_use_agent")) == "Key_Use_Agent")
        #expect(TVRemoteFormLogic.displayLabel(for: F.option()) == "Value")
    }

    @Test func providerPickerHidesExcludedTypesAndSortsByDescription() {
        let providers = [
            F.provider(name: "zeta", description: "zeta store", options: []),
            F.provider(name: "cache", description: "Cache (hidden)", options: []),
            F.provider(name: "alpha", prefix: "alp", description: "Alpha Drive", options: []),
            F.provider(name: "Memory", description: "RAM", options: []),
        ]
        let shown = TVRemoteFormLogic.supportedProviders(providers)
        #expect(shown.map(\.typeKey) == ["alp", "zeta"])
    }

    @Test func remoteLocationValuesSplitAtTheFirstColon() {
        #expect(TVRemoteFormLogic.splitRemoteLocation("nas:Movies/2025") == ("nas", "Movies/2025"))
        #expect(TVRemoteFormLogic.splitRemoteLocation("nas:a:b") == ("nas", "a:b"))
        #expect(TVRemoteFormLogic.splitRemoteLocation("nas") == ("nas", ""))
        #expect(TVRemoteFormLogic.splitRemoteLocation("") == ("", ""))
        #expect(TVRemoteFormLogic.replacingRemote(in: "old:Photos", with: "new") == "new:Photos")
        #expect(TVRemoteFormLogic.replacingRemote(in: "", with: "new") == "new:")
        #expect(TVRemoteFormLogic.valueAfterBrowsing(key: "remote", remote: "nas", selectedPath: "Pics") == "nas:Pics")
        #expect(TVRemoteFormLogic.valueAfterBrowsing(key: "root_folder", remote: "nas", selectedPath: "Pics") == "Pics")
        #expect(TVRemoteFormLogic.remotePathPlaceholder(selectedRemote: "", remotePath: "") == "Select a remote first")
        #expect(TVRemoteFormLogic.remotePathPlaceholder(selectedRemote: "nas", remotePath: "") == "/")
        #expect(TVRemoteFormLogic.remotePathPlaceholder(selectedRemote: "nas", remotePath: "x") == "x")
    }

    @Test func remotePickerHidesInternalDeviceAndLockedRemotes() {
        let remotes = [
            F.remote("nas"), F.remote("vault"), F.remote(".enter-space-serve-1"),
            F.remote("__device_ABCD1234__Folder", type: "alias"), F.remote("editing"),
        ]
        let locked = TVRemoteFormLogic.selectableRemotes(remotes, hiddenNames: ["vault"], hiddenUnlocked: false, excluding: "editing")
        #expect(locked.compactMap(\.name) == ["nas"])
        let unlocked = TVRemoteFormLogic.selectableRemotes(remotes, hiddenNames: ["vault"], hiddenUnlocked: true, excluding: "editing")
        #expect(unlocked.compactMap(\.name) == ["nas", "vault"])
        let all = TVRemoteFormLogic.selectableRemotes(remotes, hiddenNames: [], hiddenUnlocked: false)
        #expect(all.compactMap(\.name) == ["nas", "vault", "editing"])
    }

    @Test func configDumpLookupIsCaseInsensitiveAndNormalizesValues() {
        let root: [String: Any] = [
            "MyNAS": ["type": "sftp", "port": 22 as NSNumber, "agent": true, "x": NSNull(), "host": "h"] as [String: Any],
            "other": ["type": "s3"] as [String: Any],
        ]
        let exact = TVRemoteFormLogic.remoteDict(in: root, named: "other")
        #expect(exact?["type"] as? String == "s3")
        let folded = TVRemoteFormLogic.remoteDict(in: root, named: "mynas")
        #expect(folded != nil)
        #expect(TVRemoteFormLogic.remoteDict(in: root, named: "missing") == nil)

        let values = TVRemoteFormLogic.normalizedValues(folded ?? [:])
        #expect(values["type"] == "sftp")
        #expect(values["port"] == "22")
        #expect(values["agent"] == "true")
        #expect(values["host"] == "h")
        #expect(values["x"] == nil, "nulls are dropped")
        #expect(TVRemoteFormLogic.normalizedValues(["list": [1, 2]])["list"] != nil)
    }

    @Test func rcErrorEnvelopeIsRecognisedOnlyWithStatus() {
        let envelope: [String: Any] = ["error": "boom", "input": [:] as [String: Any], "path": "config/dump", "status": 400]
        #expect(TVRemoteFormLogic.rcErrorMessage(in: envelope) == "boom")
        #expect(TVRemoteFormLogic.rcErrorMessage(in: ["error": "a remote named error"]) == nil)
        #expect(TVRemoteFormLogic.rcErrorMessage(in: ["nas": [:] as [String: Any]]) == nil)
    }

    @Test func dumpDiagnosticListsTenKeysAndElides() {
        let keys = (1...12).map { "k\($0)" }
        let text = TVRemoteFormLogic.dumpDiagnostic(keys: keys)
        #expect(text.hasPrefix("JSON keys (12): "))
        #expect(text.hasSuffix("…"))
        #expect(TVRemoteFormLogic.dumpDiagnostic(keys: ["b", "a"]) == "JSON keys (2): a, b")
    }

    @Test func onlyFilledFieldsAreSent() {
        let params = TVRemoteFormLogic.saveParameters(from: ["host": "h", "user": "", "port": "22"])
        #expect(params.count == 2)
        #expect(params["host"] as? String == "h")
        #expect(params["user"] == nil)
    }
}

// MARK: - Folder browser

@MainActor
struct TVRemoteFilesLogicTests {
    private typealias F = TVFixtures
    private typealias L = TVRemoteFilesLogic

    @Test func classificationUsesCaseInsensitiveExtensions() {
        #expect(L.isImage("A.JPG") && L.isImage("x.svg") && !L.isImage("x.mp4"))
        #expect(L.isVideo("m.MKV") && !L.isVideo("m.webm"), "webm is media for the gallery but not a filter-pill video")
        #expect(L.isAudio("s.flac") && !L.isAudio("s.aiff"))
        #expect(L.isMedia("s.aiff") && L.isMedia("p.cr3") && L.isMedia("v.webm"))
        #expect(L.isMedia("book.cbz") && L.isComic("book.CBZ"))
        #expect(!L.isMedia("notes.txt") && !L.isMedia("README"))
    }

    private var mixed: [RemoteFile] {
        [
            F.file("zebra.jpg", size: 30, modTime: "2026-03-01T00:00:00Z"),
            F.file("Apple.png", size: 10, modTime: "2026-01-01T00:00:00Z"),
            F.file("movie.mp4", size: 500, modTime: "2026-02-01T00:00:00Z"),
            F.file("song.mp3", size: 5, modTime: "2026-04-01T00:00:00Z"),
            F.file("notes.txt", size: 1, modTime: "2025-12-01T00:00:00Z"),
            F.file("Zdir", dir: true), F.file("adir", dir: true),
        ]
    }

    @Test func directoriesAlwaysLeadAndSortAscending() {
        for order in [TVRemoteFilesView.SortOrder.nameAsc, .nameDesc, .dateAsc, .dateDesc, .sizeAsc, .sizeDesc] {
            let names = L.sorted(mixed, by: order).map(\.name)
            #expect(Array(names.prefix(2)) == ["adir", "Zdir"], "\(order)")
        }
    }

    @Test func filesFollowTheChosenOrder() {
        func files(_ o: TVRemoteFilesView.SortOrder) -> [String] {
            L.sorted(mixed, by: o).filter { !$0.isDir }.map(\.name)
        }
        #expect(files(.nameAsc) == ["Apple.png", "movie.mp4", "notes.txt", "song.mp3", "zebra.jpg"])
        #expect(files(.nameDesc) == ["zebra.jpg", "song.mp3", "notes.txt", "movie.mp4", "Apple.png"])
        #expect(files(.sizeAsc) == ["notes.txt", "song.mp3", "Apple.png", "zebra.jpg", "movie.mp4"])
        #expect(files(.sizeDesc) == ["movie.mp4", "zebra.jpg", "Apple.png", "song.mp3", "notes.txt"])
        #expect(files(.dateAsc) == ["notes.txt", "Apple.png", "movie.mp4", "zebra.jpg", "song.mp3"])
        #expect(files(.dateDesc) == ["song.mp3", "zebra.jpg", "movie.mp4", "Apple.png", "notes.txt"])
    }

    @Test func gridHidesNonMediaAndFiltersByKind() {
        let all = L.displayFiles(mixed, order: .nameAsc, filter: .all).map(\.name)
        #expect(all == ["adir", "Zdir", "Apple.png", "movie.mp4", "song.mp3", "zebra.jpg"])
        #expect(L.displayFiles(mixed, order: .nameAsc, filter: .images).map(\.name) == ["adir", "Zdir", "Apple.png", "zebra.jpg"])
        #expect(L.displayFiles(mixed, order: .nameAsc, filter: .videos).map(\.name) == ["adir", "Zdir", "movie.mp4"])
        #expect(L.displayFiles(mixed, order: .nameAsc, filter: .audio).map(\.name) == ["adir", "Zdir", "song.mp3"])
    }

    @Test func pairedThumbnailAndSidecarAreHiddenFromTheGrid() {
        let files = [F.file("clip.mp4"), F.file("clip.jpg"), F.file("clip.json"), F.file("solo.jpg")]
        let companions = L.companionNames(files)
        #expect(companions.contains("clip.jpg"))
        let shown = L.displayFiles(files, order: .nameAsc, filter: .all).map(\.name)
        #expect(shown.contains("clip.mp4") && shown.contains("solo.jpg"))
        #expect(!shown.contains("clip.jpg"))
    }

    @Test func filterPillsAppearOnlyForMixedFolders() {
        #expect(L.availableFilters([F.file("a.jpg"), F.file("b.png")]).isEmpty, "one kind → no pills")
        #expect(L.availableFilters([]).isEmpty)
        #expect(L.availableFilters([F.file("a.jpg"), F.file("b.mp4")]) == [.all, .images, .videos])
        #expect(L.availableFilters([F.file("a.jpg"), F.file("b.mp4"), F.file("c.mp3")]) == [.all, .images, .videos, .audio])
        #expect(L.availableFilters([F.file("d", dir: true), F.file("a.jpg")]).isEmpty, "directories do not count")
    }

    @Test func pathsRootAtSlashAndDropTheLeadingOneForRclone() {
        #expect(L.childPath(currentPath: "/", name: "a") == "/a")
        #expect(L.childPath(currentPath: "", name: "a") == "/a")
        #expect(L.childPath(currentPath: "/Movies", name: "a") == "/Movies/a")
        #expect(L.relativeFilePath(currentPath: "/", name: "a.jpg") == "a.jpg")
        #expect(L.relativeFilePath(currentPath: "/Movies/2025", name: "a.jpg") == "Movies/2025/a.jpg")
        #expect(L.relativeFilePath(currentPath: "Movies", name: "a.jpg") == "Movies/a.jpg")
        #expect(L.listRemotePath("/Movies") == "Movies")
        #expect(L.listRemotePath("/") == "")
        #expect(L.listRemotePath("Movies") == "Movies")
    }

    @Test func headerNamesTheRemoteAtRootAndTheFolderBelow() {
        #expect(L.breadcrumbTitle(remote: "nas", currentPath: "/") == "nas")
        #expect(L.breadcrumbTitle(remote: "nas", currentPath: "") == "nas")
        #expect(L.breadcrumbTitle(remote: "nas", currentPath: "/Movies/2025") == "2025")
        #expect(L.favoriteName(remote: "nas", currentPath: "/") == "nas")
        #expect(L.favoriteName(remote: "nas", currentPath: "/Movies/2025") == "2025")
    }

    @Test func dotfilesAreHiddenFromListings() {
        let kept = L.visibleEntries([F.file(".enterspace", dir: true), F.file("a.jpg"), F.file(".DS_Store")])
        #expect(kept.map(\.name) == ["a.jpg"])
    }

    // MARK: Card

    @Test func cardKindsUseNarrowerListsThanTheGrid() {
        #expect(TVFileCardLogic.isImage("a.heic") && !TVFileCardLogic.isImage("a.svg"))
        #expect(TVFileCardLogic.isVideo("a.flv") && TVFileCardLogic.isAudio("a.wma"))
    }

    @Test func placeholderIconsAndColorsFollowTheKind() {
        #expect(TVFileCardLogic.iconName(name: "d", isDir: true) == "folder.fill")
        #expect(TVFileCardLogic.iconName(name: "a.svg", isDir: false) == "photo")
        #expect(TVFileCardLogic.iconName(name: "a.mkv", isDir: false) == "play.rectangle.fill")
        #expect(TVFileCardLogic.iconName(name: "a.ogg", isDir: false) == "music.note")
        #expect(TVFileCardLogic.iconName(name: "a.pdf", isDir: false) == "doc")
        #expect(TVFileCardLogic.iconColor(name: "d", isDir: true) == .blue)
        #expect(TVFileCardLogic.iconColor(name: "a.png", isDir: false) == .green)
        #expect(TVFileCardLogic.iconColor(name: "a.mov", isDir: false) == .purple)
        #expect(TVFileCardLogic.iconColor(name: "a.wav", isDir: false) == .orange)
        #expect(TVFileCardLogic.iconColor(name: "a.pdf", isDir: false) == .secondary)
    }

    @Test func cardAspectCropsStereoThumbnailsToOneEye() {
        let size = CGSize(width: 1000, height: 500)
        let wide = Double(16) / Double(9)
        #expect(abs(Double(TVFileCardLogic.aspectRatio(imageSize: nil, vrProjection: nil)) - wide) < 1e-9)
        #expect(abs(Double(TVFileCardLogic.aspectRatio(imageSize: .zero, vrProjection: nil)) - wide) < 1e-9)
        #expect(TVFileCardLogic.aspectRatio(imageSize: size, vrProjection: nil) == 2.0)
        #expect(TVFileCardLogic.aspectRatio(imageSize: size, vrProjection: .sbs) == 1.0, "left half only")
        #expect(TVFileCardLogic.aspectRatio(imageSize: size, vrProjection: .tb) == 4.0, "top half only")
        #expect(TVFileCardLogic.aspectRatio(imageSize: size, vrProjection: .equirectangular360) == 2.0)
    }

    @Test func fileSizesUseDecimalUnits() {
        #expect(!TVFileCardLogic.formatFileSize(0).isEmpty)
        #expect(TVFileCardLogic.formatFileSize(1_500_000).contains("MB"))
        #expect(TVFileCardLogic.formatFileSize(2_000).contains("KB"))
    }
}

// MARK: - Manage sources

@MainActor
struct TVMediaSourcesLogicTests {
    @Test func savedKeyIsMaskedToItsLastFour() {
        #expect(TVMediaSourcesLogic.maskedKey(nil) == "")
        #expect(TVMediaSourcesLogic.maskedKey("abcdef123456") == "•••• 3456")
        #expect(TVMediaSourcesLogic.maskedKey("ab") == "•••• ab")
    }

    @Test func blankDraftsCannotBeSaved() {
        #expect(!TVMediaSourcesLogic.canSaveKey(draft: ""))
        #expect(!TVMediaSourcesLogic.canSaveKey(draft: "  \t "))
        #expect(TVMediaSourcesLogic.canSaveKey(draft: " key "))
    }

    @Test func lockedRemotesNeverReachThePicker() {
        let names = ["nas", "vault", "cloud"]
        #expect(TVMediaSourcesLogic.visibleRemoteNames(names, hidden: ["vault"], unlocked: false) == ["nas", "cloud"])
        #expect(TVMediaSourcesLogic.visibleRemoteNames(names, hidden: ["vault"], unlocked: true) == names)
        #expect(TVMediaSourcesLogic.visibleRemoteNames(names, hidden: [], unlocked: false) == names)
    }

    @Test func sourceRowsCompareByValue() {
        #expect(TVMediaSourceRow(id: "1", title: "A") == TVMediaSourceRow(id: "1", title: "A"))
        #expect(TVMediaSourceRow(id: "1", title: "A") != TVMediaSourceRow(id: "2", title: "A"))
    }
}

// MARK: - Photos grid

@MainActor
struct TVPhotosGridWindowTests {
    private typealias W = TVPhotosGridWindow

    @Test func placeholderSymbolsAreDistinctPerKind() {
        let symbols = MediaIndexItem.Kind.allCases.map(W.placeholderSymbol(for:))
        #expect(Set(symbols).count == MediaIndexItem.Kind.allCases.count)
        #expect(W.placeholderSymbol(for: .photo) == "photo")
        #expect(W.placeholderSymbol(for: .pano360) == "globe.americas")
    }

    @Test func videoBadgeRoundsAndShowsHoursOnlyWhenNeeded() {
        #expect(W.durationBadge(kind: .video, duration: 42) == "0:42")
        #expect(W.durationBadge(kind: .video, duration: 61.6) == "1:02")
        #expect(W.durationBadge(kind: .video, duration: 3661) == "1:01:01")
        #expect(W.durationBadge(kind: .video, duration: 0) == nil)
        #expect(W.durationBadge(kind: .video, duration: nil) == nil)
        #expect(W.durationBadge(kind: .photo, duration: 42) == nil, "only videos carry a badge")
    }

    @Test func progressLineNamesTheScanningSource() {
        #expect(W.progressMessage(scanningSourceName: "Trips") == "Scanning Trips…")
        #expect(W.progressMessage(scanningSourceName: nil) == "Syncing your photo library…")
    }
}

// MARK: - Continue Watching

@MainActor
struct TVContinueWatchingTests {
    private func entry(_ id: String, kind: TheaterEntry.Kind = .movie, tmdb: Int? = nil,
                       title: String = "The Incredibles", year: Int? = 2004, remote: String = "nas") -> TheaterEntry {
        TheaterEntry(id: id, kind: kind, title: title, year: year, tmdbID: tmdb, posterPath: nil,
                     backdropPath: nil, genreIDs: [], remote: remote, path: "Movies/\(id).mkv",
                     overridePath: nil, episodeFiles: [], modified: nil, fileSize: nil)
    }

    @Test func twoCopiesOfAFilmBothBeingWatchedShowOnce() {
        // Newest watched first: the mirror's copy, then the original.
        let shelf = TheaterLibrary.oneCardPerTitleInOrder([
            entry("mirror-copy", tmdb: 9806, remote: "cloud"),
            entry("nas-copy", tmdb: 9806),
            entry("other", tmdb: 11, title: "Star Wars", year: 1977),
        ])
        #expect(shelf.map(\.id) == ["mirror-copy", "other"],
                "one card, for the copy watched most recently, in watch order")
    }

    @Test func unresolvedCopiesMatchByTitleAndYear() {
        let shelf = TheaterLibrary.oneCardPerTitleInOrder([
            entry("a"), entry("b", title: "the incredibles"), entry("sequel", year: 2018),
        ])
        #expect(shelf.map(\.id) == ["a", "sequel"], "same title and year once; the 2018 film is another title")
    }

    @Test func aShowListedTwiceShowsOnce() {
        let shelf = TheaterLibrary.oneCardPerTitleInOrder([
            entry("show-nas", kind: .show, tmdb: 1396, title: "Breaking Bad", year: 2008),
            entry("show-cloud", kind: .show, tmdb: 1396, title: "Breaking Bad", year: 2008, remote: "cloud"),
        ])
        #expect(shelf.map(\.id) == ["show-nas"])
    }

    @Test func aFilmAndAShowWithTheSameNameAreDifferentTitles() {
        let shelf = TheaterLibrary.oneCardPerTitleInOrder([
            entry("film", title: "Fargo", year: 1996),
            entry("series", kind: .show, title: "Fargo", year: 1996),
        ])
        #expect(shelf.count == 2)
        #expect(TheaterLibrary.continueWatchingKey(entry("x", tmdb: 5)) != TheaterLibrary.continueWatchingKey(entry("y", kind: .show, tmdb: 5)))
    }

    @Test func entriesWithNoUsableTitleAreNeverMerged() {
        let shelf = TheaterLibrary.oneCardPerTitleInOrder([
            entry("one", title: "…", year: nil), entry("two", title: "…", year: nil),
        ])
        #expect(shelf.count == 2)
    }
}

// MARK: - Theater player remote

@MainActor
struct TVPlayerRemoteRulesTests {
    private typealias R = TVPlayerRemoteRules

    @Test func menuBacksOutOneLevelAtATime() {
        #expect(R.menuAction(panelOpen: true, controlsVisible: true) == .closePanel)
        #expect(R.menuAction(panelOpen: false, controlsVisible: true) == .hideControls)
        #expect(R.menuAction(panelOpen: false, controlsVisible: false) == .exitPlayer)
        #expect(R.menuAction(panelOpen: true, controlsVisible: false) == .closePanel)
    }

    @Test func menuAndPlayPauseAlwaysBelongToThePlayer() {
        for visible in [true, false] {
            #expect(R.playerTakes(.menu, controlsVisible: visible))
            #expect(R.playerTakes(.playPause, controlsVisible: visible))
        }
    }

    @Test func theDPadIsThePlayersOnlyWhileTheControlsAreHidden() {
        for press in [TVRemotePress.select, .left, .right, .up, .down] {
            #expect(R.playerTakes(press, controlsVisible: false))
            #expect(!R.playerTakes(press, controlsVisible: true),
                    "with the controls up, the focus engine moves between the scrub bar and the buttons")
        }
    }
}

@MainActor
struct TVStreamInfoTests {
    private func stats(throughput: Double, connections: Int, length: Int64?) -> RCStreamStats {
        RCStreamStats(throughputBitsPerSecond: throughput, activeConnections: connections, timeToFirstByte: 0.4,
                      servingURL: URL(string: "https://127.0.0.1:5572/%5Bpcloud:%5D/Movies/The%20Incredibles.mp4"),
                      contentLength: length, bufferedAheadBytes: 0)
    }

    @Test func readsCopyNetworkVideoConnectionsAndBuffer() {
        // 3 GB over 2 h = 3.3 Mbps video.
        let line = TVStreamInfo.line(stats: stats(throughput: 24_500_000, connections: 4, length: 3_000_000_000),
                                     duration: 7_200, bufferedSeconds: 12.4)
        #expect(line == "pcloud · Network 24 Mbps · Video 3.3 Mbps · 4 connections · 12 s buffered")
    }

    @Test func leavesOutWhatIsntKnown() {
        let line = TVStreamInfo.line(stats: stats(throughput: 800_000, connections: 1, length: nil),
                                     duration: 0, bufferedSeconds: nil)
        #expect(line == "pcloud · Network 0.8 Mbps · 1 connection")
    }
}
