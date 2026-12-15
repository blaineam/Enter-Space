//
//  TVContentView.swift
//  EnterSpaceTV
//
//  Root navigation with TabView for the tvOS app.
//

import SwiftUI

struct TVContentView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager
    @StateObject private var libraryGate = TVLibraryGate.shared
    @State private var isLoading = true
    @State private var configRefreshTimer: Timer?
    @State private var loadingMessage = "Starting…"
    // Screenshot automation: land on the tab named by the screenshot scene
    // (search / settings); home is the default (and hosts files/gallery deep-links).
    @State private var selectedTab: Int = {
        #if DEBUG
        // Perf measurement: the synthetic Photos library opens on its tab.
        if TVPhotosCoordinator.synthEnabled { return 2 }
        #endif
        guard EnterSpaceScreenshotMode.isActive else { return 0 }
        switch EnterSpaceScreenshotMode.scene {
        case "theater": return 1
        case "photos": return 2
        case "music": return 5
        case "search": return 3
        case "settings": return 4
        default: return 0
        }
    }()

    var body: some View {
        Group {
            if isLoading {
                ZStack {
                    RadialGradient(
                        gradient: Gradient(colors: [
                            Color(red: 0.216, green: 0.404, blue: 1.0),   // #3767FF
                            Color(red: 0.08, green: 0.12, blue: 0.35)     // Darker shade
                        ]),
                        center: .topLeading,
                        startRadius: 0,
                        endRadius: 1200
                    )
                    .ignoresSafeArea()
                    VStack(spacing: 24) {
                        Image("SplashScreenLogo")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 120, height: 120)
                        Text("Enter Space")
                            .font(.title)
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                        ProgressView()
                            .tint(.white.opacity(0.7))
                        Text(loadingMessage)
                            .font(.callout)
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(maxWidth: 540)
                            .multilineTextAlignment(.center)
                    }
                }
            } else {
                TabView(selection: $selectedTab) {
                    HomeView()
                        .tabItem {
                            Label("Home", systemImage: "house")
                        }
                        .tag(0)

                    // Theater, Photos and Music follow this Apple TV's library
                    // settings: Shown, Locked (tab with an unlock screen)
                    // or Hidden (no tab).
                    if libraryGate.presentation(.theater) != .absent {
                        Group {
                            if libraryGate.isOpen(.theater) {
                                TVTheaterHomeView()
                            } else {
                                TVLibraryLockedView(library: .theater, gate: libraryGate)
                            }
                        }
                        .tabItem {
                            Label("Theater", systemImage: "film")
                        }
                        .tag(1)
                    }

                    if libraryGate.presentation(.photos) != .absent {
                        Group {
                            if libraryGate.isOpen(.photos) {
                                TVPhotosHomeView()
                            } else {
                                TVLibraryLockedView(library: .photos, gate: libraryGate)
                            }
                        }
                        .tabItem {
                            Label("Photos", systemImage: "photo.on.rectangle")
                        }
                        .tag(2)
                    }

                    if libraryGate.presentation(.music) != .absent {
                        Group {
                            if libraryGate.isOpen(.music) {
                                TVMusicHomeView()
                            } else {
                                TVLibraryLockedView(library: .music, gate: libraryGate)
                            }
                        }
                        .tabItem {
                            Label("Music", systemImage: "music.note")
                        }
                        .tag(5)
                    }

                    SearchView()
                        .tabItem {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                        .tag(3)

                    SettingsView()
                        .tabItem {
                            Label("Settings", systemImage: "gear")
                        }
                        .tag(4)
                }
            }
        }
        .task {
            // Screenshot automation: skip iCloud/config wait + RC server; the
            // Rclone interception serves fictional remotes/files directly.
            if EnterSpaceScreenshotMode.isActive {
                rcloneManager.loadRemotes()
                isLoading = false
                return
            }
            #if DEBUG
            // Perf measurement: the synthetic Photos library needs no remotes
            // and no rclone server.
            if TVPhotosCoordinator.synthEnabled {
                isLoading = false
                return
            }
            #endif
            await launchStartup()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            // iCloud KVS changed externally — reload config without full
            // restart. This fires for ANY KVS key change (media-index pokes,
            // playback positions, echoes of our own writes…), so the reload
            // MUST be idempotent: Rclone.updateConfig's generation fast-path
            // makes it a no-op unless the synced conf actually moved —
            // without that gate this observer was one edge of the tvOS
            // config-reload feedback loop.
            Rclone.getInstance().noteConfigReloadTrigger("tv-kvs-external-change")
            rcloneManager.reloadConfig()
        }
        .onAppear {
            // Screenshot automation: never touch iCloud (it triggers an
            // Apple Account sign-in prompt on a signed-out device).
            if EnterSpaceScreenshotMode.isActive { return }
            // Sync iCloud KVS on launch
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()

            // Periodic config refresh every 30 seconds to pick up new
            // remotes. Cheap at idle: the reconcile no-ops on unchanged tier
            // generations (no Keychain read, no writes, no Go reload).
            configRefreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
                NSUbiquitousKeyValueStore.gatedDefault.synchronize()
                Rclone.getInstance().noteConfigReloadTrigger("tv-30s-refresh-timer")
                rcloneManager.reloadConfig()
            }
        }
        .onChange(of: libraryGate.modes) {
            // The tab being looked at was just hidden: go Home.
            if selectedTab == 1, libraryGate.presentation(.theater) == .absent { selectedTab = 0 }
            if selectedTab == 2, libraryGate.presentation(.photos) == .absent { selectedTab = 0 }
            if selectedTab == 5, libraryGate.presentation(.music) == .absent { selectedTab = 0 }
            stopMusicIfClosed()
        }
        // An unlock running out closes a locked Music library too.
        .onChange(of: libraryGate.deviceUnlocked) { stopMusicIfClosed() }
        .onDisappear {
            configRefreshTimer?.invalidate()
            configRefreshTimer = nil
        }
    }

    /// Music that is hidden or locked on this Apple TV does not keep
    /// playing from another tab.
    private func stopMusicIfClosed() {
        guard !libraryGate.isOpen(.music), MusicPlayer.shared.isActive else { return }
        MusicPlayer.shared.pause()
    }

    /// First-launch flow: wait for the rclone.conf to arrive via iCloud
    /// before standing up the RC server, then hand off to setupServer().
    /// On subsequent launches the config is already cached locally and
    /// the wait is a no-op.
    @MainActor
    private func launchStartup() async {
        await waitForConfigIfNeeded()
        loadingMessage = "Starting rclone…"
        await rcloneManager.setupServer()
        isLoading = false
    }

    /// If we have no local Keychain or KVS config yet, poll iCloud KVS
    /// aggressively (every 2s for up to ~45s, then continue polling in
    /// the background) so a fresh tvOS install picks up the config that
    /// already exists on the user's iPhone or Mac. Without this the
    /// remote list shows empty for ~30s until the periodic refresh
    /// timer ticks, and many users assume sync is broken.
    @MainActor
    private func waitForConfigIfNeeded() async {
        // Already have a config locally — nothing to wait for.
        if hasUsableConfig() {
            loadingMessage = "Loading remotes…"
            return
        }

        loadingMessage = "Waiting for remotes to sync from iCloud…"
        let pollIntervalNs: UInt64 = 2_000_000_000   // 2 seconds
        let initialBudgetTicks = 22                  // ~44 seconds of foreground polling

        for tick in 0..<initialBudgetTicks {
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()
            try? await Task.sleep(nanoseconds: pollIntervalNs)
            if hasUsableConfig() {
                loadingMessage = "Loading remotes…"
                return
            }
            if tick == 5 {
                loadingMessage = "Still waiting for iCloud sync — make sure you're signed in to the same iCloud account as your iPhone or Mac."
            } else if tick == 15 {
                loadingMessage = "iCloud sync is slow — Enter Space will keep trying in the background once you continue."
            }
        }

        // Budget exhausted — let the user enter the app anyway. The
        // periodic 30s refresh will keep pulling, and any external KVS
        // change notification will trigger an immediate reload.
        loadingMessage = "Continuing without remotes — they'll appear automatically once iCloud finishes syncing."
        try? await Task.sleep(nanoseconds: 1_500_000_000)
    }

    private func hasUsableConfig() -> Bool {
        // Either side of the sync is enough to bootstrap.
        if let kc = KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfigKey),
           !kc.isEmpty { return true }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault.string(forKey: "enter-space-user-rclone.conf")
        return kvs?.isEmpty == false
    }
}
