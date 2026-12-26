//
//  SettingsView.swift
//  EnterSpaceTV
//
//  Minimal read-only settings for the tvOS app.
//

import SwiftUI
import StoreKit
import MediaStream

struct SettingsView: View {
    @ObservedObject private var libraryGate = TVLibraryGate.shared
    @State private var showingLibraryUnlock = false
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager
    @State private var cacheStats: (memoryMB: Double, diskMB: Double, thumbnailCount: Int)?
    @State private var showSubscriptionDetails = false
    @State private var showingTerms = false
    @State private var showingLicenses = false
    @State private var syncStatus: String?
    @State private var isSyncing = false
    @State private var addRemoteSession: AddRemoteSession?
    @State private var tvName: String = SharedData.tvDeviceName ?? ""
    @State private var rememberRecentlyPlayed: Bool = SharedData.recentlyPlayedEnabled

    /// Fresh UUID per open so .fullScreenCover(item:) re-creates the
    /// inner view with clean @State each time — same workaround as
    /// HomeView's add-remote presentation, which is the only reliable
    /// way to avoid stale internal state on tvOS fullScreenCovers.
    struct AddRemoteSession: Identifiable {
        let id = UUID()
    }

    var body: some View {
        NavigationStack {
            List {
                if SubscriptionManager.shared.status.isUnlocked {
                    Section("Subscription") {
                        Button("Subscription Details") {
                            showSubscriptionDetails = true
                        }
                    }
                }

                Section("Cache") {
                    infoRow("Memory Cache", value: cacheStats.map { String(format: "%.1f MB", $0.memoryMB) } ?? "—")
                    infoRow("Disk Cache", value: cacheStats.map { String(format: "%.1f MB", $0.diskMB) } ?? "—")
                    infoRow("Cached Thumbnails", value: cacheStats.map { "\($0.thumbnailCount)" } ?? "—")
                    Button("Clear Cache") {
                        MediaStreamCache.clearAll()
                        loadCacheStats()
                    }
                }

                Section("Playback") {
                    // Local @State mirror: a Binding straight onto the
                    // defaults-backed property never invalidated the view, so
                    // the switch did not move when selected.
                    Toggle("Remember Recently Played", isOn: $rememberRecentlyPlayed)
                        .onChange(of: rememberRecentlyPlayed) { _, newValue in
                            SharedData.recentlyPlayedEnabled = newValue
                        }
                    Button("Clear Recently Played") {
                        PlaybackPositionStore.clearAll()
                    }
                }

                Section("Favorites") {
                    infoRow("Saved Favorites", value: "\(favoritesManager.favorites.count)")
                }

                Section("Remotes") {
                    infoRow("Visible on Apple TV", value: "\(visibleRemoteCount)")
                    Button {
                        addRemoteSession = AddRemoteSession()
                    } label: {
                        Label("Add Remote", systemImage: "plus.circle")
                    }
                    Button(isSyncing ? "Syncing…" : "Sync from iCloud") {
                        syncFromICloud()
                    }
                    .disabled(isSyncing)
                    if let syncStatus {
                        Text(syncStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .focusable()
                    }
                }

                Section("Libraries") {
                    if libraryGate.deviceUnlocked {
                        ForEach(TVLibraryAccess.librariesOnAppleTV) { library in
                            Picker(selection: Binding(
                                get: { libraryGate.mode(library) },
                                set: { libraryGate.setMode($0, for: library) }
                            )) {
                                ForEach(TVLibraryAccess.Mode.allCases) { mode in
                                    Text(verbatim: tvLocalized(mode.title)).tag(mode)
                                }
                            } label: {
                                Label(tvLocalized(library.title), systemImage: library.systemImage)
                            }
                            .accessibilityIdentifier("tv-library-\(library.rawValue)")
                        }
                        Text("Shown: the library has a tab. Locked: its tab stays closed until this Apple TV is unlocked from your iPhone or Mac. Hidden: no tab, and nothing from it in Search or on Home.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(TVLibraryAccess.librariesOnAppleTV) { library in
                            HStack {
                                Label(tvLocalized(library.title), systemImage: library.systemImage)
                                Spacer()
                                Text(verbatim: tvLocalized(libraryGate.mode(library).title))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            showingLibraryUnlock = true
                        } label: {
                            Label("Unlock to Change", systemImage: "lock.open")
                        }
                        Text("Which libraries this Apple TV shows can be changed here once it is unlocked from Enter Space on your iPhone or Mac, or from there at any time.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Device Name") {
                    // Once an iPhone/Mac has confirmed this TV's name,
                    // the field locks until the user re-unlocks hidden
                    // remotes — the unlock proves device-owner intent
                    // and prevents a co-located attacker from impersonating
                    // another TV's name in the iCloud-synced registry.
                    let isConfirmed = TVHiddenRemotesUnlock.isNameConfirmed(deviceId: DeviceIdentifier.shared.id)
                    let isUnlocked = TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id)
                    let locked = isConfirmed && !isUnlocked

                    if locked {
                        HStack {
                            Image(systemName: "lock.fill")
                                .foregroundStyle(.secondary)
                            Text(tvName.isEmpty ? "Apple TV" : tvName)
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        Text("Name is confirmed and locked. Unlock hidden remotes from your iPhone or Mac to change it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("Apple TV Name", text: $tvName)
                            .onSubmit { applyTVName() }
                            .onChange(of: tvName) { _, newValue in applyTVName(newValue) }
                        if isConfirmed && isUnlocked {
                            Text("Editing this name will mark it as unconfirmed — your iPhone or Mac will be asked to re-confirm on the next unlock.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Text("This name appears in the per-device unlock list on your iPhone or Mac. They'll be asked to confirm it the first time you unlock hidden remotes — confirming it locks the name on this Apple TV.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("About") {
                    infoRow("App Version", value: appVersion)
                    infoRow("Build", value: buildNumber)
                    Button("Terms of Use") { showingTerms = true }
                    Button("Open source licenses") { showingLicenses = true }
                }

                Section {
                    Text("Long-press the Select button on any remote tile to Edit, Hide, or Add another. Remotes that require browser-based sign-in (Google Drive, Dropbox, OneDrive, Box, pCloud, etc.) must be set up on iPhone or Mac — they'll sync here automatically once added.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .focusable()
                }
            }
            .listStyle(.grouped)
            .navigationBarHidden(true)
            .onAppear { loadCacheStats() }
            .sheet(isPresented: $showSubscriptionDetails) {
                TVPaywallView()
            }
            .fullScreenCover(isPresented: $showingTerms) {
                TVLegalTextView(title: "Terms of Use", text: LegalText.terms())
            }
            .fullScreenCover(isPresented: $showingLicenses) {
                TVLegalTextView(title: "Open source licenses", text: LegalText.notices())
            }
            .fullScreenCover(item: $addRemoteSession) { _ in
                TVAddRemoteView()
                    .environmentObject(rcloneManager)
            }
            .fullScreenCover(isPresented: $showingLibraryUnlock) {
                TVHiddenRemotesUnlockPromptView(
                    title: "Unlock This Apple TV",
                    message: "To change which libraries this Apple TV shows, open Enter Space on your iPhone or Mac and unlock this Apple TV.",
                    onUnlocked: {
                        showingLibraryUnlock = false
                        libraryGate.refresh()
                    })
            }
        }
    }

    /// Plain text info row — focusable for scrolling but not styled as a button
    private func infoRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
        }
        .focusable()
    }

    private func loadCacheStats() {
        cacheStats = MediaStreamCache.stats
    }

    /// Force-pull rclone.conf from iCloud KVS / Keychain right now. Useful
    /// when iCloud's lazy sync hasn't propagated a freshly-added remote yet
    /// and the user doesn't want to wait for the 30s background refresh.
    private func syncFromICloud() {
        isSyncing = true
        syncStatus = "Pulling latest config from iCloud…"
        let beforeCount = visibleRemoteCount
        Task { @MainActor in
            // A few rapid syncs with a short delay each — KVS sometimes
            // needs multiple ticks for the daemon to commit new values.
            for _ in 0..<3 {
                NSUbiquitousKeyValueStore.gatedDefault.synchronize()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            rcloneManager.forceReloadConfig()
            try? await Task.sleep(nanoseconds: 500_000_000)
            let after = visibleRemoteCount
            isSyncing = false
            if after > beforeCount {
                syncStatus = "Loaded \(after) remotes (added \(after - beforeCount))"
            } else if after == 0 {
                syncStatus = "No remotes found yet — make sure you're signed in to the same iCloud account as your iPhone or Mac."
            } else {
                syncStatus = "Up to date — \(after) remotes loaded"
            }
        }
    }

    /// Count only remotes that the TV actually shows. When hidden remotes
    /// are unlocked we include those too, so the number matches what the
    /// user is currently seeing on the Home screen.
    private var visibleRemoteCount: Int {
        let hiddenSet = favoritesManager.cachedTVHiddenRemotes
            .union(SharedData.hiddenRemoteNames)
        if TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id) {
            return rcloneManager.displayRemotes.count
        }
        return rcloneManager.displayRemotes.filter { remote in
            guard let name = remote.name else { return false }
            return !hiddenSet.contains(name)
        }.count
    }

    private func applyTVName(_ name: String? = nil) {
        let value = name ?? tvName
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        SharedData.tvDeviceName = trimmed.isEmpty ? nil : trimmed
        TVHiddenRemotesUnlock.registerDevice(
            id: DeviceIdentifier.shared.id,
            name: DeviceIdentifier.shared.deviceName
        )
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}
