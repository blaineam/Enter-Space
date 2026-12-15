//
//  WatchDeepLink.swift
//  EnterSpaceWatch
//
//  Routing for the photo complication's tap: WidgetKit opens the app with a
//  `respace://photo?id=<id>` URL (see complicationPhotoURL), and this drives
//  a programmatic push to the player at exactly that photo, inside its folder
//  so swiping continues through the rest of the synced folder.
//
//  Hidden-content privacy is preserved: resolution runs through the SAME
//  reveal-gated visible-entries the rest of the UI uses, so a tap can never
//  surface a hidden item while the session is locked.
//

import SwiftUI
import Combine

/// Identifies a deep-linked photo for `navigationDestination(item:)`.
struct WatchPhotoDeepLink: Identifiable, Hashable {
    let id: String   // the photo's stable manifest id
}

/// Holds the pending complication tap. Set from the app's `.onOpenURL`,
/// consumed by WatchRootView's `navigationDestination(item:)` (which clears
/// it on pop).
@MainActor
final class WatchDeepLink: ObservableObject {
    static let shared = WatchDeepLink()

    @Published var target: WatchPhotoDeepLink?

    /// Parse a `respace://photo?id=…` URL and arm the navigation. Ignores any
    /// other scheme/host so unrelated opens are no-ops.
    func handle(_ url: URL) {
        guard url.scheme == "respace", url.host == "photo",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty
        else { return }
        target = WatchPhotoDeepLink(id: id)
    }

    /// Resolve a photo id to the player's (folder playlist, start index, title).
    /// The playlist is the photo's synced-root folder, photos only, ordered by
    /// name — the SAME grouping + order the complication rotates through, so the
    /// player opens on the tapped photo and swiping matches the face's sequence.
    /// nil ⇒ the photo isn't in the currently-visible library (not synced,
    /// removed, or hidden while locked).
    static func resolvePhoto(id: String, entries: [WatchManifestEntry])
        -> (entries: [WatchManifestEntry], index: Int, title: String)? {
        guard let target = entries.first(where: { $0.id == id }) else { return nil }
        let key = "root:" + WatchLibraryGrouping.syncedRootKey(for: target)
        let title = WatchLibraryGrouping.syncedRootDisplayName(for: target)
        let photos = entries
            .filter { $0.kind == .photo
                && "root:" + WatchLibraryGrouping.syncedRootKey(for: $0) == key }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard let idx = photos.firstIndex(where: { $0.id == id }) else { return nil }
        return (photos, idx, title)
    }
}

/// Destination for a complication-tap deep link. Resolves the photo against the
/// live (reveal-gated) library and opens the player on it. On a cold launch the
/// manifest may not be loaded yet, so this resolves reactively: it shows a brief
/// loading state, forces a sync, and falls back to a clear message only if the
/// photo genuinely isn't available.
struct WatchDeepLinkPhotoView: View {
    let photoID: String

    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator
    @EnvironmentObject private var reveal: WatchHiddenReveal
    @State private var attempted = false

    private var resolved: (entries: [WatchManifestEntry], index: Int, title: String)? {
        WatchDeepLink.resolvePhoto(
            id: photoID,
            entries: store.visibleEntries(revealed: reveal.isRevealed))
    }

    var body: some View {
        Group {
            if let r = resolved {
                WatchMediaPlayerView(entries: r.entries, startIndex: r.index, title: r.title)
            } else if attempted {
                ContentUnavailableView(
                    "Photo Not Available",
                    systemImage: "photo.badge.exclamationmark",
                    description: Text("It may not be synced to your watch yet."))
            } else {
                ProgressView("Opening…")
                    .task {
                        // Cold launch: the manifest may still be loading. Pull
                        // once, then mark attempted so we stop waiting forever.
                        await coordinator.refresh()
                        attempted = true
                    }
            }
        }
    }
}
