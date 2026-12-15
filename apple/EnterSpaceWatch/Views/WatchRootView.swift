//
//  WatchRootView.swift
//  EnterSpaceWatch
//
//  Top level: Library (synced media grouped by source folder),
//  Recents, Favorites, Storage management, and Privacy settings.
//
//  Hidden-content privacy (PRIORITY 3): items sourced from a remote the
//  user hides on the phone arrive tagged `hidden` in the manifest. They are
//  EXCLUDED from every listing here by default — and before a passcode is
//  ever set there is no way to reach them at all. A real, obviously-tappable
//  "Reveal Hidden Items" Button appears at the top of this screen ONLY when
//  there is hidden content, a passcode is set, and the session is locked;
//  tapping it prompts the custom passcode pad and a correct code reveals the
//  hidden items for the foreground session only (they re-hide on background /
//  relaunch — see EnterSpaceWatchApp scene-phase). The Privacy / passcode-
//  management menu is itself hidden unless no passcode is set yet OR the
//  session is currently unlocked.
//

import SwiftUI

struct WatchRootView: View {
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator
    @EnvironmentObject private var reveal: WatchHiddenReveal
    @EnvironmentObject private var deepLink: WatchDeepLink
    /// Read at the VIEW level (not the App/Scene level, which is unreliable on
    /// watchOS) so leaving the app reliably re-locks hidden items.
    @Environment(\.scenePhase) private var scenePhase

    /// Whether a hidden-content passcode is configured (Keychain-backed).
    /// Tracked as state so the Privacy-menu visibility and the unlock
    /// affordance update after the pad sets/removes a passcode.
    @State private var passcodeConfigured = WatchHiddenPasscodeStore.isConfigured()
    /// Drives the reveal passcode pad presented from the top-level unlock row.
    @State private var showingRevealPad = false

    /// Entries the UI may show given the current reveal state.
    private var visibleEntries: [WatchManifestEntry] {
        store.visibleEntries(revealed: reveal.isRevealed)
    }

    /// PRIORITY 3: visible ONLY when no passcode is set or content is unlocked
    /// (pure logic shared with the unit tests).
    private var showPrivacyMenu: Bool {
        WatchHiddenGate.showPrivacyMenu(
            passcodeConfigured: passcodeConfigured, revealed: reveal.isRevealed)
    }

    /// Visible manifest entries grouped for the Library list.
    ///
    /// - STRUCTURED roots (`browseStructured`) collapse to ONE group keyed by
    ///   their synced ROOT, so the watch shows a single navigable folder for
    ///   the whole recursive sync (drill-down happens inside it).
    /// - FLAT entries keep the historical per-`folder` grouping (one group per
    ///   absolute parent folder).
    private var folders: [WatchLibraryGroup] {
        var groups: [String: WatchLibraryGroup] = [:]
        for entry in visibleEntries {
            let key: String
            let title: String
            let structured: Bool
            // BOTH flat and structured roots collapse to ONE group keyed by the
            // synced root the user marked "Sync to Watch". The difference is only
            // how that group OPENS: structured → a navigable folder tree; flat →
            // a single flat list of everything under it. (Previously flat mode
            // grouped by each nested absolute `folder`, so a recursive flat sync
            // showed one Library row per nested folder instead of flattening into
            // the synced folder's name — the reported bug.)
            key = "root:" + WatchLibraryGrouping.syncedRootKey(for: entry)
            title = WatchLibraryGrouping.syncedRootDisplayName(for: entry)
            structured = entry.browseStructured
            groups[key, default: WatchLibraryGroup(key: key, title: title, structured: structured, entries: [])].entries.append(entry)
        }
        return groups.values.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    private var favorites: [WatchManifestEntry] {
        // Group E: include items favorited on the WATCH as well as phone-tagged
        // favorites, so wrist favorites actually populate this list.
        visibleEntries.filter { store.isFavorite($0) }
    }

    private var recents: [WatchManifestEntry] {
        store.recentEntries.filter { reveal.isRevealed || !$0.hidden }
    }

    /// Recently-PLAYED (resume-position) rows, synced via iCloud and resolved
    /// against the currently-visible entries (so hidden items never surface).
    private var continueRows: [WatchRecentlyPlayed] {
        WatchPlaybackProgressStore.shared.recentlyPlayed(in: visibleEntries)
    }

    var body: some View {
        List {
            // PRIORITY 5: PLAIN-LANGUAGE sync status only ("Synced", "Sending
            // to Watch…", "Waiting for iPhone"). The line self-hides in steady
            // state; the raw WCSession jargon now lives ONLY in the gesture-
            // activated diagnostic. Wrapped so no empty section gap shows when
            // there's nothing to report.
            if coordinator.friendlyStatus != nil {
                Section { WatchSyncStatusLine() }
            }

            // OVERALL sync progress bar — visible whenever there's a synced
            // library, so the user can open the watch app any time and see how
            // far the sync got (and that it's still making progress).
            if let progress = coordinator.syncProgress {
                Section { WatchSyncProgressBar(progress: progress) }
            }

            if let status = coordinator.statusMessage {
                Section {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            // 886: EMPTY-STATE BANNER (replaces the old full-screen overlay that
            // collided with the menu behind it and blocked access to the
            // hidden-content controls). Shown ONLY when there is no NON-HIDDEN
            // media to display — a readable card at the top of Home that leaves
            // every menu row (and the hidden-unlock affordances) reachable below.
            if showEmptyBanner {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "applewatch")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("No Media Yet")
                                .font(.footnote.weight(.semibold))
                            // Never mention hidden content here — the empty state
                            // must not advertise that hidden media exists.
                            Text("Use \u{201C}Sync to Watch\u{201D} on a folder in Enter Space on your iPhone.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(.ultraThinMaterial)
                    )
                    .accessibilityIdentifier("empty-media-banner")
                }
            }

            // 886: there is NO visible "Reveal Hidden Items" row — advertising
            // it defeats the privacy purpose. Hidden content is revealed ONLY by
            // the discreet five-tap on the footer note (see FiveTapReveal). The
            // one affordance we keep is the LOCK button BELOW, shown only once
            // content is already revealed.
            if reveal.isRevealed && store.hasHiddenEntries {
                Section {
                    Button {
                        // Explicit LOCK — re-conceal on demand, in addition to
                        // the auto-conceal on background / relaunch.
                        reveal.lock()
                    } label: {
                        Label("Lock Hidden Items", systemImage: "lock.open.fill")
                    }
                    .accessibilityIdentifier("hidden-revealed-banner")
                    .accessibilityLabel("Lock hidden items")
                }
            }

            // MUSIC: one entry for everything audio: artists, albums, songs
            // and playlists. Always shown, so it is findable before anything
            // is synced; it explains how to add music when there is none.
            Section {
                NavigationLink {
                    WatchMusicView(entries: visibleEntries, playlists: store.manifest?.playlists ?? [])
                } label: {
                    Label("Music", systemImage: "music.note")
                }
                .accessibilityIdentifier("music-library-link")
            }

            if !folders.isEmpty {
                Section("Library") {
                    ForEach(folders) { group in
                        NavigationLink {
                            if group.structured {
                                WatchStructuredFolderView(
                                    rootTitle: group.title, prefix: "", entries: group.entries)
                            } else {
                                WatchFolderView(title: group.title, entries: group.entries)
                            }
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(group.title)
                                        .lineLimit(1)
                                    Text("\(group.entries.count) items")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: group.structured ? "folder.fill" : "folder")
                            }
                        }
                    }
                }
            }

            Section {
                // CONTINUE: recently-played media with resume positions, synced
                // across the user's devices via iCloud. Shown only when there's
                // something to resume; tapping opens the player where they left
                // off. Hidden items never appear (resolved against visibleEntries).
                if !continueRows.isEmpty {
                    NavigationLink {
                        WatchRecentlyPlayedView(entries: visibleEntries)
                    } label: {
                        Label("Continue", systemImage: "play.circle")
                    }
                    .accessibilityIdentifier("continue-playing-link")
                }
                NavigationLink {
                    WatchFolderView(title: "Recents", entries: recents)
                } label: {
                    Label("Recents", systemImage: "clock")
                }
                NavigationLink {
                    WatchFolderView(title: "Favorites", entries: favorites)
                } label: {
                    Label("Favorites", systemImage: "star")
                }
                // The photo complication's "Watch Face" picker is hidden when
                // the complication isn't available — its App Group isn't bound
                // to the watch App ID yet, so the extension is excluded from
                // this build (re-appears automatically once the group binds).
                if WatchComplicationSharing.isAvailable {
                    NavigationLink {
                        WatchComplicationSettingsView()
                    } label: {
                        Label("Watch Face", systemImage: "photo.on.rectangle.angled")
                    }
                }
                NavigationLink {
                    WatchStorageView()
                } label: {
                    Label("Storage", systemImage: "internaldrive")
                }
                // PRIORITY 3: the Privacy / passcode-management menu is shown
                // ONLY when (a) NO passcode is set yet (so the user can set
                // one) OR (b) hidden content is currently unlocked. Otherwise
                // it's hidden entirely — a locked, configured watch shows no
                // passcode UI at all.
                if showPrivacyMenu {
                    NavigationLink {
                        WatchHiddenSettingsView()
                    } label: {
                        Label("Privacy", systemImage: "lock")
                    }
                    .accessibilityIdentifier("privacy-menu-link")
                }
            }

            // 913: Sync is a clean, STATIC button at the bottom of the list —
            // never a spinner that appears/disappears (which made it jump). The
            // watch auto-syncs silently; this just forces a manual refresh. The
            // encrypted-media note below doubles as the DISCREET 5-tap reveal.
            Section {
                Button {
                    coordinator.requestAllMissingOverWC()
                    Task { await coordinator.refresh() }
                } label: {
                    Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("sync-now")
            } footer: {
                Text("Synced media is delivered encrypted and plays offline on your watch.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .modifier(FiveTapReveal { attemptSecretReveal() })
                    .accessibilityIdentifier("reveal-footer")
            }
        }
        .navigationTitle("Enter Space")
        // Photo complication tap → push the player at that photo (binding clears
        // on pop). Resolution is reveal-gated, so it can't expose hidden items.
        .navigationDestination(item: $deepLink.target) { link in
            WatchDeepLinkPhotoView(photoID: link.id)
        }
        // 891: present the passcode pad as a CHROME-FREE OVERLAY — not a sheet /
        // fullScreenCover, both of which add a system close button + reserve top
        // space. Hiding the nav bar lets the overlay own the whole display, so the
        // keypad gets that space and the ONLY close is the pad's bottom-left
        // Cancel.
        .toolbar(showingRevealPad ? .hidden : .automatic, for: .navigationBar)
        .overlay {
            if showingRevealPad {
                WatchPasscodePadView(
                    mode: .verify,
                    onSuccess: { reveal.reveal(); showingRevealPad = false },
                    onClose: { showingRevealPad = false })
                    // .background fills the screen behind WITHOUT expanding the
                    // pad's own safe-area frame — so the form pins to the safe
                    // top (no centering gap) and uses the full height.
                    .background(Color.black.ignoresSafeArea())
                    .transition(.opacity)
            }
        }
        .onAppear { passcodeConfigured = WatchHiddenPasscodeStore.isConfigured() }
        // SECURITY: re-lock hidden items the moment the app is backgrounded or
        // goes inactive — a reveal only lasts the active foreground session.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { reveal.conceal() }
        }
        .onChange(of: reveal.isRevealed) { _, _ in
            // After a set/remove inside the Privacy menu the configured flag
            // can change; re-read it when the reveal state settles.
            passcodeConfigured = WatchHiddenPasscodeStore.isConfigured()
        }
    }

    /// 886: the empty-state banner shows when there is NO non-hidden media to
    /// list (no library folders, recents, or favorites the user can currently
    /// see) and nothing is mid-status. Hidden-but-locked content does NOT count
    /// as visible media, so the banner still appears — with copy that points at
    /// unlocking — while the unlock affordances remain reachable below it.
    private var showEmptyBanner: Bool {
        coordinator.statusMessage == nil
            && folders.isEmpty
            && recents.isEmpty
            && favorites.isEmpty
    }

    /// 886: the discreet five-tap reveal. Only meaningful when there is locked
    /// hidden content and a passcode is set — then it prompts the same passcode
    /// pad as the visible unlock row. A no-op otherwise (nothing to reveal).
    private func attemptSecretReveal() {
        guard store.hasHiddenEntries, passcodeConfigured, !reveal.isRevealed else { return }
        showingRevealPad = true
    }

    /// "Drive:Photos/Vacation" → "Vacation" (keep the remote name for
    /// root-level folders).
    static func folderDisplayName(_ folder: String) -> String {
        if let last = folder.split(separator: "/").last, !last.contains(":") {
            return String(last)
        }
        return folder.hasSuffix(":") ? String(folder.dropLast()) : folder
    }
}

/// 886: a HUMAN-PACED five-tap gesture. SwiftUI's `onTapGesture(count: 5)`
/// demands five taps in a tight ~1.5 s burst, which is near-impossible to land
/// on a watch — that's why every earlier build's secret reveal felt dead. This
/// counts taps manually and only RESETS when more than `window` seconds elapse
/// between taps, so five unhurried taps anywhere on the target trigger the
/// action. The count also resets after a successful fire.
struct FiveTapReveal: ViewModifier {
    let action: () -> Void

    /// Max gap between taps that still counts toward the streak.
    private let window: TimeInterval = 2.0

    @State private var taps = 0
    @State private var lastTap: Date?

    func body(content: Content) -> some View {
        content.onTapGesture {
            let now = Date()
            if let last = lastTap, now.timeIntervalSince(last) > window {
                taps = 0   // too slow — start a fresh streak
            }
            taps += 1
            lastTap = now
            if taps >= 5 {
                taps = 0
                lastTap = nil
                action()
            }
        }
    }
}

/// One row in the watch Library list: either a flat per-folder group or a
/// single structured synced-root group (navigable folder hierarchy).
struct WatchLibraryGroup: Identifiable {
    let key: String
    let title: String
    /// True ⇒ open a navigable folder browser; false ⇒ open the flat folder.
    let structured: Bool
    var entries: [WatchManifestEntry]
    var id: String { key }
}

/// Derives the SYNCED ROOT (the folder the user marked "Sync to Watch") from
/// a manifest entry by removing its `relativePath` tail from the absolute
/// `path`. Used to collapse all of a structured recursive sync into one
/// navigable Library row.
enum WatchLibraryGrouping {

    /// Stable key for the entry's synced root ("remote/rootPath").
    static func syncedRootKey(for entry: WatchManifestEntry) -> String {
        "\(entry.remote)/\(rootPath(for: entry))"
    }

    /// Display name for the synced root — its last path component, or the
    /// remote name when the whole remote is the root.
    static func syncedRootDisplayName(for entry: WatchManifestEntry) -> String {
        let root = rootPath(for: entry)
        if root.isEmpty { return entry.remote }
        return (root as NSString).lastPathComponent
    }

    /// The synced root's remote-relative path: `path` with the `relativePath`
    /// suffix removed. Falls back to the entry's parent folder when the
    /// relative path is absent (pre-relativePath manifest).
    static func rootPath(for entry: WatchManifestEntry) -> String {
        let full = entry.path
        guard let rel = entry.relativePath, !rel.isEmpty else {
            return (full as NSString).deletingLastPathComponent
        }
        if full == rel { return "" }
        if full.hasSuffix("/" + rel) {
            return String(full.dropLast(rel.count + 1))
        }
        // Defensive: relative path not a clean suffix — fall back to parent.
        return (full as NSString).deletingLastPathComponent
    }
}
