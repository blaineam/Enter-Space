//
//  TVBrowseModelsTests.swift
//  EnterSpaceTVTests
//
//  The Apple TV Photos chips, the provider-icon resolver and the small value
//  models that drive navigation. These are the seams the focus-driven views
//  read from, so they are pinned here rather than through the (slow, flaky)
//  tvOS UI runner.
//

import Testing
import Foundation
@testable import EnterSpaceTV

@MainActor
struct TVBrowseModelsTests {

    // MARK: Quick filters

    @Test func quickFiltersAreSixDistinctChipsInOrder() {
        let all = TVPhotosQuickFilter.allCases
        #expect(all.count == 6)
        #expect(Set(all.map(\.title)).count == 6, "every chip needs its own label")
        #expect(Set(all.map(\.systemImage)).count == 6, "every chip needs its own glyph")
        #expect(all.first == .all)
    }

    @Test func allChipAppliesNoFilterAtAll() {
        #expect(TVPhotosQuickFilter.all.mediaFilter == .all)
        #expect(TVPhotosQuickFilter.all.mediaFilter.isEmpty)
    }

    @Test func favoritesChipRestrictsToFavoritesOnly() {
        let f = TVPhotosQuickFilter.favorites.mediaFilter
        #expect(f.favoritesOnly)
        #expect(f.kinds == nil)
        #expect(!f.isEmpty)
    }

    @Test func kindChipsRestrictToExactlyOneKind() {
        #expect(TVPhotosQuickFilter.videos.mediaFilter.kinds == [.video])
        #expect(TVPhotosQuickFilter.screenshots.mediaFilter.kinds == [.screenshot])
        #expect(TVPhotosQuickFilter.pano360.mediaFilter.kinds == [.pano360])
        #expect(TVPhotosQuickFilter.panoramas.mediaFilter.kinds == [.panorama])
        for chip in TVPhotosQuickFilter.allCases where chip != .all && chip != .favorites {
            #expect(!chip.mediaFilter.favoritesOnly)
        }
    }

    @Test func chipTitlesMatchWhatTheUserSees() {
        #expect(TVPhotosQuickFilter.pano360.title == "360°")
        #expect(TVPhotosQuickFilter.panoramas.title == "Panoramas")
        #expect(TVPhotosQuickFilter.screenshots.title == "Screenshots")
    }

    // MARK: Provider icons

    @Test func systemImageNameForwardsToTheSharedFallbackTable() {
        #expect(ProviderIcon.systemImageName(for: "sftp") == "server.rack")
        #expect(ProviderIcon.systemImageName(for: "CRYPT") == "lock.shield", "lookup is case-insensitive")
        #expect(ProviderIcon.systemImageName(for: "s3") == "cloud")
    }

    @Test func resolverIsStableAcrossRepeatedLookups() {
        let a = ResolvedProviderIcon.resolve(for: "definitely-not-a-provider")
        let b = ResolvedProviderIcon.resolve(for: "definitely-not-a-provider")
        switch (a, b) {
        case let (.symbol(x), .symbol(y)):
            #expect(x == y)
            #expect(x == Provider.fallbackIcon(for: "definitely-not-a-provider"))
        default:
            Issue.record("an unknown provider has no branded asset and must resolve to a symbol")
        }
    }

    // MARK: Value models

    @Test func navigationDestinationsAreValueEqual() {
        let a = TVNavigationDestination.remoteFiles(remote: "nas", path: "/Movies")
        #expect(a == .remoteFiles(remote: "nas", path: "/Movies"))
        #expect(a != .remoteFiles(remote: "nas", path: "/Music"))
        #expect(a != .remoteFile(remote: "nas", path: "/Movies", filename: "x.mkv"))
        #expect(Set([a, a]).count == 1, "hashable so NavigationStack can de-duplicate pushes")
    }

    @Test func mediaSourceRowsCompareByIdAndTitle() {
        let r = TVMediaSourceRow(id: "nas:/Movies", title: "Movies")
        #expect(r == TVMediaSourceRow(id: "nas:/Movies", title: "Movies"))
        #expect(r != TVMediaSourceRow(id: "nas:/Movies", title: "Films"))
    }

    // MARK: Remote form policy

    @Test func oauthProvidersAreSentToAPhoneBecauseTVHasNoBrowser() {
        let oauth = TVRemoteFormView.oauthProviders
        for p in ["drive", "dropbox", "box", "onedrive", "pcloud", "googlephotos"] {
            #expect(oauth.contains(p), "\(p) needs a browser sign-in")
        }
        for p in ["s3", "sftp", "webdav", "smb", "b2", "crypt"] {
            #expect(!oauth.contains(p), "\(p) is configured with plain fields on the TV")
        }
    }

    @Test func formModeCarriesTheRemoteBeingEdited() {
        let remote = Remote(name: "nas", type: "sftp")
        if case .edit(let r) = TVRemoteFormMode.edit(remote: remote) {
            #expect(r.name == "nas")
            #expect(r.type == "sftp")
        } else {
            Issue.record("edit mode must hand back the remote")
        }
        if case .add = TVRemoteFormMode.add {} else { Issue.record("add mode has no remote") }
    }
}
