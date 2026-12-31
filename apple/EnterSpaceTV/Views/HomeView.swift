//
//  HomeView.swift
//  EnterSpaceTV
//
//  Home screen with favorites rows and all remotes grid.
//

import SwiftUI
import Combine
import AVFoundation
import MediaStream

struct HomeView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager
    @AppStorage("recentlyPlayedEnabled") private var recentlyPlayedEnabled: Bool = true
    @State private var showHidden: Bool = false
    @State private var addRemoteSession: AddRemoteSession?
    @State private var showingPlans = false
    @State private var editingRemote: EditingRemoteBox?
    @State private var showUnlockSheet: Bool = false
    @State private var unlockPollTick: Int = 0
    /// Presented when the user triggers "Show Hidden Remotes" before
    /// having ever set a TV device name. The name is required so the
    /// iPhone/Mac side can identify this TV in its unlock list (and
    /// later confirm it). Empty TV name → no entry shows up there.
    @State private var showNamePrompt: Bool = false
    @State private var nameDraft: String = ""
    /// Bound navigation path so we can pop everything to root when the
    /// TV gets locked — keeps the user from continuing to view a
    /// hidden remote's file browser or media playback after the
    /// unlock window closed.
    @State private var navigationPath = NavigationPath()
    /// Timer scheduled to fire at the EXACT unlock-expiry moment, not
    /// on a 60s poll. Replaced every time an unlock starts so we have
    /// instant lock at the natural-expiry boundary.
    @State private var expiryTimer: Timer?
    /// Theater library (persisted shelves incl. Continue Watching) — the
    /// Home tab surfaces recently played Theater media so the two ways of
    /// browsing (files/gallery and Theater) tie together.
    @ObservedObject private var theaterLibrary = TheaterLibrary.shared
    @ObservedObject private var libraryGate = TVLibraryGate.shared

    /// Cached snapshot of the hidden-remote name set.
    ///
    /// Building it inline read `SharedData.hiddenRemoteNames` (a UserDefaults
    /// array → fresh `Set`) on EVERY access, and it was accessed once per tile
    /// plus in `displayedRemotes`/`visibleRemotes` on every body pass. Under
    /// the tvOS context-menu preview (which re-renders the card rapidly) that
    /// produced a brand-new Set identity each pass, churning the ForEach diff
    /// and the focused tile — part of the flicker. Cache it and refresh only
    /// at the points where it can actually change.
    @State private var cachedHiddenRemoteSet: Set<String> = []

    /// Identifiable wrapper so .fullScreenCover(item:) can drive both the
    /// presentation flag AND the value with a single atomic state change.
    /// Setting two separate @State props in the same gesture (a Bool flag
    /// plus the Remote) was racing — the cover closure could be evaluated
    /// before the Remote update propagated, so the first click opened an
    /// empty cover.
    struct EditingRemoteBox: Identifiable {
        let id = UUID()
        let remote: Remote
    }

    /// Marker for an Add Remote session. New UUID on every open ensures
    /// SwiftUI treats each presentation as a brand-new view (so internal
    /// @State like selectedProviderName, remoteName, etc. resets cleanly).
    /// Without this, .fullScreenCover(isPresented:) was retaining the
    /// inner view state across show/hide cycles on tvOS, causing the
    /// second presentation to look blank.
    struct AddRemoteSession: Identifiable {
        let id = UUID()
    }

    /// Continue Watching entries from the Theater library (shelf id
    /// "continue" — built live from the roamed watch store).
    private var theaterContinueWatching: [TheaterEntry] {
        // Nothing from Theater on Home while it is hidden or locked here.
        guard libraryGate.isOpen(.theater) else { return [] }
        return theaterLibrary.shelves.first(where: { $0.id == "continue" })?.entries ?? []
    }

    private let gridColumns = [
        GridItem(.adaptive(minimum: 300, maximum: 400), spacing: 40)
    ]

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if !favoritesManager.isReady {
                    // Wait for iCloud KV Store to load before showing content
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 40) {
                            // Continue Watching (Theater) — first shelf, the
                            // "pick up where you left off" landing experience.
                            if !theaterContinueWatching.isEmpty {
                                TVSection(title: "Continue Watching") {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(spacing: 40) {
                                            ForEach(theaterContinueWatching) { entry in
                                                TVContinueWatchingCard(entry: entry,
                                                                       library: theaterLibrary,
                                                                       navigationPath: $navigationPath)
                                            }
                                        }
                                        .padding(.horizontal, 48)
                                        .padding(.vertical, 20)
                                    }
                                }
                            }

                            // Favorite Folders
                            if !visibleFavoriteFolders.isEmpty {
                                TVSection(title: "Favorite Folders") {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(spacing: 40) {
                                            ForEach(visibleFavoriteFolders) { item in
                                                NavigationLink(value: TVNavigationDestination.remoteFiles(remote: item.remoteName, path: item.path)) {
                                                    TVThumbnailCard(
                                                        title: item.name,
                                                        subtitle: item.remoteName,
                                                        systemImage: "folder.fill",
                                                        tint: .blue
                                                    )
                                                }
                                                .buttonStyle(.tvRoundedCard)
                                            }
                                        }
                                        .padding(.horizontal, 48)
                                        .padding(.vertical, 20)
                                    }
                                }
                            }

                            // Favorite Media
                            if !visibleFavoriteMedia.isEmpty {
                                TVSection(title: "Favorite Media") {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(spacing: 40) {
                                            ForEach(visibleFavoriteMedia) { item in
                                                NavigationLink(value: TVNavigationDestination.remoteFiles(remote: item.remoteName, path: parentPath(of: item.path))) {
                                                    TVFavoriteMediaCard(item: item)
                                                }
                                                .buttonStyle(.tvRoundedCard)
                                            }
                                        }
                                        .padding(.horizontal, 48)
                                        .padding(.vertical, 20)
                                    }
                                }
                            }

                            // Recently Played
                            if !recentlyPlayed.isEmpty {
                                TVSection(title: "Recently Played") {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(spacing: 40) {
                                            ForEach(recentlyPlayed) { item in
                                                NavigationLink(value: TVNavigationDestination.remoteFile(remote: item.remote, path: item.parentPath, filename: item.displayName)) {
                                                    TVRecentlyPlayedCard(item: item)
                                                }
                                                .buttonStyle(.tvRoundedCard)
                                                .contextMenu {
                                                    Button(role: .destructive) {
                                                        PlaybackPositionStore.remove(remote: item.remote, path: item.path)
                                                    } label: {
                                                        Label("Remove from Recently Played", systemImage: "xmark.circle")
                                                    }
                                                }
                                            }
                                        }
                                        .padding(.horizontal, 48)
                                        .padding(.vertical, 20)
                                    }
                                }
                            }

                            // All Remotes — grid layout
                            if !displayedRemotes.isEmpty || true {
                                TVSection(title: "Remotes") {
                                    LazyVGrid(columns: gridColumns, spacing: 40) {
                                        ForEach(displayedRemotes, id: \.name) { remote in
                                            remoteTile(for: remote)
                                        }
                                        // Add-remote tile lives at the end of the grid
                                        // so users always have a way to register a new
                                        // remote without going to the Mac/iPhone.
                                        Button {
                                            addRemoteSession = AddRemoteSession()
                                        } label: {
                                            TVThumbnailCard(
                                                title: "Add Remote",
                                                subtitle: "New",
                                                systemImage: "plus.circle.fill",
                                                tint: .green
                                            )
                                        }
                                        .buttonStyle(.tvRoundedCard)
                                    }
                                    .padding(.horizontal, 48)
                                    .padding(.vertical, 20)
                                }
                            }

                            // Empty state
                            if rcloneManager.displayRemotes.isEmpty && favoritesManager.favorites.isEmpty {
                                VStack(spacing: 24) {
                                    Image(systemName: "externaldrive.badge.icloud")
                                        .font(.system(size: 60))
                                        .foregroundStyle(.secondary)
                                    Text("No Remotes Configured")
                                        .font(.title2)
                                    Text("Set up a remote here, or configure one on your iPhone or Mac and it will appear automatically via iCloud Keychain.")
                                        .font(.body)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.center)
                                        .frame(maxWidth: 700)

                                    Button {
                                        addRemoteSession = AddRemoteSession()
                                    } label: {
                                        Label("Add Remote", systemImage: "plus.circle.fill")
                                            .font(.headline)
                                            .padding(.horizontal, 24)
                                            .padding(.vertical, 8)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.green)
                                    .padding(.top, 8)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 80)
                            }

                            // Home only shows once a plan is owned, so this is the quiet
                            // icon. It sits after the shelves: a row above them would
                            // take the first press down from the tab bar.
                            if !AppPlansButton.isHiddenForCapture {
                                HStack {
                                    Spacer()
                                    AppPlansButton { showingPlans = true }
                                }
                                .padding(.horizontal, 48)
                                .focusSection()
                            }
                        }
                        .padding(.vertical, 40)
                    }
                }
            }
            .navigationBarHidden(true)
            // Theater cards on Home push the same detail/player as the
            // Theater tab (shared destination values).
            .navigationDestination(for: TheaterEntry.self) { entry in
                TVTheaterDetailView(entry: entry, navigationPath: $navigationPath)
            }
            .navigationDestination(for: TheaterPlaySession.self) { session in
                TVTheaterPlayerView(queue: session.queue,
                                    startIndex: session.startIndex,
                                    startAt: session.startAt)
            }
            .navigationDestination(for: TVNavigationDestination.self) { destination in
                switch destination {
                case .remoteFiles(let remote, let path):
                    TVRemoteFilesView(remote: remote, initialPath: path)
                case .remoteFile(let remote, let path, let filename):
                    TVRemoteFilesView(remote: remote, initialPath: path, autoOpenFile: filename)
                }
            }
            .onAppear {
                // Screenshot automation: deep-link into a remote's file browser
                // for the files / gallery scenes (other scenes stay on home).
                guard EnterSpaceScreenshotMode.isActive, navigationPath.isEmpty else { return }
                switch EnterSpaceScreenshotMode.scene {
                case "files":
                    navigationPath.append(TVNavigationDestination.remoteFiles(remote: "Home NAS", path: "/Movies"))
                case "gallery":
                    navigationPath.append(TVNavigationDestination.remoteFiles(remote: "Media Library", path: "/Photos"))
                default:
                    break
                }
            }
            // tvOS .sheet defaults to a narrow center column; the
            // Add/Edit form has nested cards that don't fit. .fullScreenCover
            // gives us the entire TV display so content can breathe and
            // pickers/text fields stop hugging the modal edges.
            .fullScreenCover(isPresented: $showingPlans) {
                TVPaywallView(onBack: { showingPlans = false })
            }
            .fullScreenCover(item: $addRemoteSession) { _ in
                TVAddRemoteView()
                    .environmentObject(rcloneManager)
            }
            .fullScreenCover(item: $editingRemote) { box in
                TVEditRemoteView(remote: box.remote)
                    .environmentObject(rcloneManager)
            }
            .fullScreenCover(isPresented: $showUnlockSheet) {
                TVHiddenRemotesUnlockPromptView(onUnlocked: {
                    showHidden = true
                    showUnlockSheet = false
                })
            }
            // First-time "Show Hidden Remotes" with no TV name set:
            // collect a name, persist it + register with the iCloud
            // device registry, then proceed straight into the unlock
            // sheet so the user only sees one back-to-back flow rather
            // than having to dig into Settings to set the name first.
            .alert("Name this Apple TV", isPresented: $showNamePrompt) {
                TextField("e.g. Living Room", text: $nameDraft)
                Button("Continue") {
                    let trimmed = nameDraft.trimmingCharacters(in: .whitespaces)
                    SharedData.tvDeviceName = trimmed.isEmpty ? nil : trimmed
                    TVHiddenRemotesUnlock.registerDevice(
                        id: DeviceIdentifier.shared.id,
                        name: DeviceIdentifier.shared.deviceName
                    )
                    showUnlockSheet = true
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Pick a name your iPhone or Mac will use to identify this Apple TV when granting access to hidden remotes. You'll be asked to confirm it on the other device after you unlock — confirming locks the name on this Apple TV.")
            }
            // Push-driven lock response. When iPhone/Mac calls
            // TVHiddenRemotesUnlock.lock(deviceId:) it writes 0.0 to
            // the KVS expiry key for this device. iCloud propagates
            // the change here within seconds, NSUbiquitousKeyValueStore
            // fires didChangeExternallyNotification, and we lock
            // immediately.
            .onReceive(NotificationCenter.default.publisher(
                for: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default
            )) { _ in
                print("[Lock] HomeView: KVS change observed, re-checking lock state")
                NSUbiquitousKeyValueStore.gatedDefault.synchronize()
                applyLockStateIfChanged()
                refreshHiddenRemoteSetIfChanged()
            }
            // Safety-net poll. KVS didChangeExternallyNotification is
            // best-effort and KVS itself can take 30s+ to propagate
            // cross-device. The CloudKit silent-push path is the
            // primary fast lock signal (sub-5s typically); this
            // poll catches the edge case where the push gets
            // dropped or delayed. 2-second cadence is cheap (one
            // KVS double read) and only runs while showHidden is
            // active.
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
                guard showHidden else { return }
                NSUbiquitousKeyValueStore.gatedDefault.synchronize()
                // applyLockStateIfChanged() only mutates @State when a lock is
                // actually detected; refreshHiddenRemoteSetIfChanged() only
                // assigns when the set genuinely changed. So a routine tick is
                // a no-op for the view tree and never invalidates the open
                // context-menu preview / Remotes grid.
                applyLockStateIfChanged()
                refreshHiddenRemoteSetIfChanged()
            }
            // Schedule a precise-deadline lock when the unlock state
            // flips on, replacing the old "poll every 60s" approach.
            // This way the natural TTL expiry lands the lock the
            // exact second it should, not up to a minute late.
            .onChange(of: showHidden) { _, nowShowing in
                rescheduleExpiryTimer(showing: nowShowing)
                refreshHiddenRemoteSetIfChanged()
            }
            // Keep the cached hidden set in sync when the favorites manager's
            // own hidden-remote cache changes (e.g. another device hides a
            // remote, or the user taps Hide/Show in a tile's context menu).
            .onReceive(favoritesManager.$cachedTVHiddenRemotes) { _ in
                refreshHiddenRemoteSetIfChanged()
            }
            .onAppear {
                // Cover the case where the view appears after an
                // unlock already happened (e.g. tab switch from
                // Search back to Home) — make sure the expiry timer
                // is armed for the in-flight unlock window.
                rescheduleExpiryTimer(showing: showHidden)
                // Seed / refresh the cached hidden-remote snapshot.
                refreshHiddenRemoteSetIfChanged()
            }
            .onDisappear {
                expiryTimer?.invalidate()
                expiryTimer = nil
            }
        }
    }

    /// Re-arm `expiryTimer` for the current unlock window. Called when
    /// `showHidden` flips on (start the timer for the remaining TTL)
    /// and when it flips off (tear the timer down). When the timer
    /// fires it routes through `applyLockStateIfChanged` so the lock
    /// + nav-pop behavior is identical to a push-driven lock.
    private func rescheduleExpiryTimer(showing: Bool) {
        expiryTimer?.invalidate()
        expiryTimer = nil
        guard showing,
              let expiry = TVHiddenRemotesUnlock.currentExpiry(for: DeviceIdentifier.shared.id),
              expiry > Date() else { return }
        let interval = expiry.timeIntervalSinceNow
        expiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            Task { @MainActor in applyLockStateIfChanged() }
        }
    }

    /// Single chokepoint for "lock happened" handling. Re-checks the
    /// authoritative isUnlocked state and, if we're locked, snaps the
    /// UI back to its locked baseline:
    ///
    ///   * `showHidden = false` so the grid re-filters
    ///   * `navigationPath` cleared so the drill-in stack (a hidden
    ///     remote's file browser, etc.) pops back to the home grid
    ///   * `Notification.Name.tvHiddenRemotesLocked` posted so any
    ///     fullScreenCover-hosted view that survives the nav pop
    ///     (TVRemoteFilesView's media player covers the entire window
    ///     scene and isn't a child of the navigation stack on tvOS)
    ///     gets told to tear itself down. Without this, popping the
    ///     nav stack still leaves a video playing on top of the
    ///     locked home grid because the cover lives at a higher
    ///     window-system layer.
    ///
    /// Idempotent — safe to call multiple times from the various
    /// observers (KVS change, exact-expiry timer, on-appear, poll).
    private func applyLockStateIfChanged() {
        let stillUnlocked = TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id)
        print("[Lock] HomeView: applyLockStateIfChanged — showHidden=\(showHidden) stillUnlocked=\(stillUnlocked)")
        guard showHidden, !stillUnlocked else { return }
        print("[Lock] HomeView: LOCK detected — clearing showHidden + nav path, broadcasting")
        showHidden = false
        if !navigationPath.isEmpty {
            navigationPath.removeLast(navigationPath.count)
        }
        NotificationCenter.default.post(name: .tvHiddenRemotesLocked, object: nil)
    }

    /// Snapshot used by all the filtering computed properties below. Reads the
    /// cached @State value so a body pass never re-derives a fresh Set from
    /// UserDefaults. Kept in sync via `refreshHiddenRemoteSetIfChanged()`.
    private var hiddenRemoteSet: Set<String> {
        cachedHiddenRemoteSet
    }

    /// Recompute the authoritative hidden set from its sources and only assign
    /// (invalidating the view) when it ACTUALLY changed. Cheap to call from the
    /// 2s poll, onAppear, and onChange without churning the grid.
    private func refreshHiddenRemoteSetIfChanged() {
        var hidden = favoritesManager.cachedTVHiddenRemotes
        hidden.formUnion(SharedData.hiddenRemoteNames)
        if hidden != cachedHiddenRemoteSet {
            cachedHiddenRemoteSet = hidden
        }
    }

    private var visibleFavoriteFolders: [FavoriteItem] {
        favoritesManager.favoriteFolders.filter {
            !hiddenRemoteSet.contains($0.remoteName)
            && !DeviceIdentifier.isDeviceSpecificRemote($0.remoteName)
        }
    }

    private var visibleFavoriteMedia: [FavoriteItem] {
        favoritesManager.favoriteMedia.filter {
            !hiddenRemoteSet.contains($0.remoteName)
            && !DeviceIdentifier.isDeviceSpecificRemote($0.remoteName)
        }
    }

    private var visibleRemotes: [Remote] {
        rcloneManager.displayRemotes.filter { remote in
            guard let name = remote.name else { return false }
            return !hiddenRemoteSet.contains(name)
        }
    }

    /// Remotes shown in the grid. When the user has flipped "Show Hidden"
    /// from the context menu of any visible tile, we also include hidden
    /// ones (rendered slightly dimmer) so they can be un-hidden.
    private var displayedRemotes: [Remote] {
        if showHidden {
            return rcloneManager.displayRemotes
        } else {
            return visibleRemotes
        }
    }

    /// One tile in the remotes grid. The long-press of the Select button on
    /// the Siri Remote opens a context menu with Edit / Hide / Show / Add.
    @ViewBuilder
    private func remoteTile(for remote: Remote) -> some View {
        let name = remote.name ?? ""
        let isHidden = hiddenRemoteSet.contains(name)
        NavigationLink(value: TVNavigationDestination.remoteFiles(remote: name, path: "/")) {
            TVThumbnailCard(
                title: remote.displayName,
                subtitle: isHidden ? "\(remote.type) · Hidden" : remote.type,
                tint: .accentColor,
                providerType: remote.type
            )
            .opacity(isHidden ? 0.55 : 1.0)
        }
        .buttonStyle(.tvRoundedCard)
        .contextMenu {
            Button {
                editingRemote = EditingRemoteBox(remote: remote)
            } label: {
                Label("Edit Remote", systemImage: "pencil")
            }
            if isHidden {
                Button {
                    favoritesManager.setRemoteHiddenFromTV(name, hidden: false)
                } label: {
                    Label("Show on Apple TV", systemImage: "eye")
                }
            } else {
                Button {
                    favoritesManager.setRemoteHiddenFromTV(name, hidden: true)
                } label: {
                    Label("Hide from Apple TV", systemImage: "eye.slash")
                }
            }
            Button {
                if showHidden {
                    // Explicitly choosing to re-hide here means the user is
                    // done with hidden access on this TV — revoke the
                    // unlock token immediately so any other device or this
                    // one can't peek without re-authenticating from
                    // iPhone/Mac. Re-locking is the user's intent.
                    showHidden = false
                    TVHiddenRemotesUnlock.lock(deviceId: DeviceIdentifier.shared.id)
                } else if TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id) {
                    showHidden = true
                } else if (SharedData.tvDeviceName ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
                    // First time unlocking on this TV and no custom name
                    // set yet. The iPhone/Mac unlock list keys off the
                    // device name, so an empty name would either show
                    // the system's "Apple TV" default (which clashes
                    // with every other untouched TV on the iCloud
                    // account) or the user's nickname for the device,
                    // which they may not recognize. Prompt for an
                    // explicit name first so the unlock flow on the
                    // other side has something to confirm.
                    nameDraft = DeviceIdentifier.shared.deviceName
                    showNamePrompt = true
                } else {
                    showUnlockSheet = true
                }
            } label: {
                Label(showHidden ? "Hide Hidden Remotes & Lock" : "Show Hidden Remotes",
                      systemImage: showHidden
                          ? "eye.slash.circle"
                          : (TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id) ? "eye.circle" : "lock.circle"))
            }
            Button {
                addRemoteSession = AddRemoteSession()
            } label: {
                Label("Add Remote", systemImage: "plus")
            }
        }
    }

    private func parentPath(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().path
    }

    private func mediaIcon(for mimeType: String?) -> String {
        guard let mime = mimeType else { return "doc" }
        if mime.contains("image") { return "photo" }
        if mime.contains("video") { return "play.rectangle.fill" }
        if mime.contains("audio") { return "music.note" }
        return "doc"
    }

    private func mediaIcon(forFilename name: String) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if tvVideoExtensions.contains(ext) {
            return "play.rectangle.fill"
        }
        if tvAudioExtensions.contains(ext) {
            return "music.note"
        }
        return "play.rectangle.fill"
    }

    private var recentlyPlayed: [RecentlyPlayedItem] {
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoRecentlyPlayed() }
        guard recentlyPlayedEnabled else { return [] }
        var hidden = hiddenRemoteSet
        hidden.insert("local") // Local files don't exist on tvOS
        // Device-specific local-folder bookmarks (other iPhones/Macs) can't resolve here.
        return PlaybackPositionStore.recentlyPlayed(hiddenRemotes: hidden)
            .filter { !DeviceIdentifier.isDeviceSpecificRemote($0.remote) }
    }

}

// MARK: - Navigation

enum TVNavigationDestination: Hashable {
    case remoteFiles(remote: String, path: String)
    case remoteFile(remote: String, path: String, filename: String)
}

// MARK: - Rounded Card Button Style

/// Custom card button style with rounded corners, scale, and tint on focus.
/// Uses padding in the label to prevent clipping of the focus border/scale effect.
struct TVRoundedCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        TVRoundedCardButtonContent(configuration: configuration)
    }
}

private struct TVRoundedCardButtonContent: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color.accentColor, lineWidth: isFocused ? 4 : 0)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.primary.opacity(isFocused ? 0.08 : 0))
            )
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .shadow(color: .black.opacity(isFocused ? 0.4 : 0), radius: isFocused ? 12 : 0, y: isFocused ? 6 : 0)
            .animation(.easeInOut(duration: 0.2), value: isFocused)
    }
}

extension ButtonStyle where Self == TVRoundedCardButtonStyle {
    static var tvRoundedCard: TVRoundedCardButtonStyle { TVRoundedCardButtonStyle() }
}

// MARK: - Section Header

/// Looks a static English title up in the String Catalog. Titles that reach a
/// view as a `String` (section/shelf headers, feature lists) bypass SwiftUI's
/// LocalizedStringKey path and would otherwise render in English everywhere.
/// Unknown keys (user-named folders/remotes) come back unchanged.
func tvLocalized(_ s: String) -> String {
    Bundle.main.localizedString(forKey: s, value: s, table: nil)
}

struct TVSection<Content: View>: View {
    let title: String
    let content: () -> Content

    init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: tvLocalized(title))
                .font(.title3)
                .fontWeight(.semibold)
                .padding(.horizontal, 48)
            content()
        }
    }
}

// MARK: - Recently Played Card with Thumbnail

/// Card that loads a video thumbnail at the saved playback position
struct TVRecentlyPlayedCard: View {
    let item: RecentlyPlayedItem

    @State private var thumbnail: UIImage?

    private var subtitle: String {
        if item.position > 5 {
            return "\(item.remote) — \(formatPosition(item.position))"
        }
        return item.remote
    }

    var body: some View {
        TVThumbnailCard(
            title: item.displayName,
            subtitle: subtitle,
            systemImage: mediaIcon(forFilename: item.displayName),
            tint: .orange,
            thumbnailImage: thumbnail,
            vrDetectFilename: item.displayName
        )
        .task(id: item.id) {
            // Capture @MainActor-isolated values here (View's .task runs on MainActor)
            let rclone = Rclone.getInstance()
            let password = rclone.sharedPassword
            let port = rclone.httpsPort
            thumbnail = await RecentlyPlayedThumbnailCache.shared.thumbnail(
                for: item, user: defaultUser, password: password, port: port
            )
        }
    }

    private func formatPosition(_ seconds: Double) -> String {
        let hrs = Int(seconds) / 3600
        let mins = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60
        if hrs > 0 {
            return "\(hrs):\(String(format: "%02d", mins)):\(String(format: "%02d", secs))"
        }
        return "\(mins):\(String(format: "%02d", secs))"
    }

    private func mediaIcon(forFilename name: String) -> String {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if tvVideoExtensions.contains(ext) {
            return "play.rectangle.fill"
        }
        if tvAudioExtensions.contains(ext) {
            return "music.note"
        }
        return "play.rectangle.fill"
    }
}

/// Favorite Media card that shows the item's real poster instead of a flat
/// purple placeholder. Loads embedded artwork / a video frame through the
/// shared `RecentlyPlayedThumbnailCache` (which, in screenshot mode, returns
/// the bundled DemoMedia art for the path) so favorites match Recently Played.
struct TVFavoriteMediaCard: View {
    let item: FavoriteItem

    @State private var thumbnail: UIImage?

    var body: some View {
        TVThumbnailCard(
            title: item.name,
            subtitle: item.remoteName,
            systemImage: mediaIcon(for: item.mimeType),
            tint: .purple,
            thumbnailImage: thumbnail,
            vrDetectFilename: item.name
        )
        .task(id: item.id) {
            // Bridge to the shared poster loader via a position-0 RecentlyPlayedItem.
            let probe = RecentlyPlayedItem(
                id: "\(item.remoteName):\(item.path)",
                remote: item.remoteName, path: item.path,
                position: 0, lastPlayedDate: item.dateAdded)
            let rclone = Rclone.getInstance()
            let password = rclone.sharedPassword
            let port = rclone.httpsPort
            thumbnail = await RecentlyPlayedThumbnailCache.shared.thumbnail(
                for: probe, user: defaultUser, password: password, port: port)
        }
    }

    private func mediaIcon(for mimeType: String?) -> String {
        guard let mt = mimeType?.lowercased() else { return "doc.fill" }
        if mt.hasPrefix("video") { return "play.rectangle.fill" }
        if mt.hasPrefix("audio") { return "music.note" }
        if mt.hasPrefix("image") { return "photo.fill" }
        return "doc.fill"
    }
}

// MARK: - Thumbnail Cache

/// Generates and caches video thumbnails at saved playback positions
actor RecentlyPlayedThumbnailCache {
    static let shared = RecentlyPlayedThumbnailCache()

    private var cache: [String: UIImage] = [:]
    private var inProgress: Set<String> = []

    func thumbnail(for item: RecentlyPlayedItem, user: String, password: String, port: UInt16) async -> UIImage? {
        // Screenshot automation: serve the bundled demo art instead of pulling a
        // real frame over rclone.
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoImage(forPath: item.path) }
        // Return cached if available
        if let cached = cache[item.id] {
            return cached
        }

        // Don't start duplicate loads
        guard !inProgress.contains(item.id) else { return nil }
        inProgress.insert(item.id)
        defer { inProgress.remove(item.id) }

        // Auth via Authorization header below — embedding user:pw in
        // the URL breaks AVPlayer's resource-loader path on tvOS.
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/[\(item.remote):]/\(item.path)"

        guard let url = components.url else {
            print("[ThumbnailCache] Failed to build URL for \(item.id)")
            return nil
        }

        let loginString = "\(user):\(password)"
        guard let loginData = loginString.data(using: .utf8) else { return nil }
        let headers = ["Authorization": "Basic \(loginData.base64EncodedString())"]

        let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])

        // Try embedded artwork first (movie posters, cover art) to avoid spoilers.
        // Uses the shared extractor which understands iTunes / QuickTime
        // user-data / ID3 atoms in addition to .commonMetadata, so .m4v
        // cover art is actually found instead of always falling through to
        // frame extraction (which is slow over USB-NAS-over-WiFi).
        if let artworkImage = await TVRemoteFileMediaItem.extractArtwork(from: asset) {
            cache[item.id] = artworkImage
            return artworkImage
        }

        // Fall back to video frame at playback position
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 360)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 10, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 10, preferredTimescale: 600)

        let time = CMTime(seconds: item.position, preferredTimescale: 600)

        do {
            let (cgImage, _) = try await generator.image(at: time)
            let image = UIImage(cgImage: cgImage)
            cache[item.id] = image
            return image
        } catch {
            print("⚠️ [ThumbnailCache] Failed at position \(item.position)s for \(item.id): \(error.localizedDescription)")
            // Fallback: try frame at time 0
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                let image = UIImage(cgImage: cgImage)
                cache[item.id] = image
                return image
            } catch {
                print("⚠️ [ThumbnailCache] Fallback also failed for \(item.id): \(error.localizedDescription)")
                return nil
            }
        }
    }
}
