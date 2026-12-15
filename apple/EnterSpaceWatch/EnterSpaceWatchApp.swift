//
//  EnterSpaceWatchApp.swift
//  EnterSpaceWatch
//
//  Media-first Apple Watch companion: browse the synced library
//  (delivered encrypted through the user's private iCloud), play
//  photos / video / audio fully offline and phone-free, and stream
//  originals from the phone's Keep Offline mirrors when it's nearby.
//

import SwiftUI

@main
struct EnterSpaceWatchApp: App {
    @StateObject private var store = WatchLibraryStore.shared
    @StateObject private var coordinator = WatchSyncCoordinator.shared
    /// Session-only reveal of hidden (hidden-remote-sourced) items. Starts
    /// concealed on every launch and re-conceals whenever the app leaves the
    /// foreground — no persistent unlock (mirrors the TV's time-limited one).
    @StateObject private var reveal = WatchHiddenReveal.shared
    /// Owns the watch-face image complication's folder choice + App-Group
    /// snapshot; refreshed whenever the synced library or reveal changes.
    @StateObject private var complications = WatchComplicationManager.shared
    /// Routes a photo-complication tap (`respace://photo?id=…`) to the player.
    @StateObject private var deepLink = WatchDeepLink.shared
    @Environment(\.scenePhase) private var scenePhase

    /// Push the current visible library into the complication snapshot.
    private func refreshComplications() {
        complications.refresh(
            entries: store.visibleEntries(revealed: reveal.isRevealed),
            revealedHidden: reveal.isRevealed,
            rev: store.manifest?.rev ?? 0)
    }

    init() {
        // App Store screenshot runs only (-ESScreenshotScene …): install
        // the PII-free demo library. No-op in production.
        WatchScreenshotDemo.install(store: WatchLibraryStore.shared)
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if let scene = WatchScreenshotDemo.scene {
                    WatchDemoSceneView(scene: scene)
                } else {
                    WatchRootView()
                }
            }
            .environmentObject(store)
            .environmentObject(coordinator)
            .environmentObject(reveal)
            .environmentObject(complications)
            .environmentObject(deepLink)
            // Photo complication tap → open that photo in the player.
            .onOpenURL { deepLink.handle($0) }
            .task {
                // Screenshot scenes are fully local — never touch CloudKit.
                guard !WatchScreenshotDemo.isActive else { return }
                await coordinator.refresh()
                refreshComplications()
            }
            .onChange(of: store.manifest?.rev) { _, _ in refreshComplications() }
            .onChange(of: reveal.isRevealed) { _, _ in refreshComplications() }
            // Rebuild the face when a sync pass settles: the downloaded-photo set
            // grows during sync without a manifest-rev change, so newly-arrived
            // photos only enter the complication rotation once we re-snapshot here.
            .onChange(of: coordinator.isRefreshing) { _, refreshing in
                if !refreshing { refreshComplications() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Re-hide revealed items the moment the app leaves the
            // foreground. A correct passcode only reveals for the active
            // session; backgrounding or relaunching starts concealed.
            if phase != .active {
                reveal.conceal()
            }
        }
    }
}
