//
//  AdvancedSettingsView_macOS.swift
//  EnterSpace
//
//  macOS-specific Advanced Settings UI
//

import SwiftUI
import MediaStream

#if os(macOS)
import AppKit

struct AdvancedSettingsView_macOS: View {
    @Binding var isAdvancedSectionExpanded: Bool
    @Binding var webUsername: String
    @Binding var webPassword: String
    @Binding var startAtLogin: Bool
    @Binding var isRestartingFileProvider: Bool

    /// When true, shows content directly as a full page (for tab view). When false, uses DisclosureGroup.
    var showAsTab: Bool = false

    // Expandable section states (for tab view mode)
    @State private var isServeExpanded = false
    @State private var isAppLockExpanded = false
    @State private var isFileProviderExpanded = false
    @State private var isSystemExpanded = false
    @State private var isWriteRoutingExpanded = false
    @State private var isMediaExpanded = false
    @State private var isOfflineFilesExpanded = false
    @State private var isiCloudExpanded = false
    @State private var isMediaLibrariesExpanded = false
    @State private var isSpotlightExpanded = false
    @State private var isEditorAssistExpanded = false
    @State private var isSensitiveContentExpanded = false
    @State private var isCacheExpanded = false
    @State private var isEnvironmentExpanded = false
    @State private var isConfEncryptionExpanded = false
    @State private var isTVUnlockExpanded = false
    @State private var isVersionInfoExpanded = false

    // Preview mode activation
    @State private var titleTapCount = 0
    @State private var lastTapTime: Date = .distantPast
    @State private var previewModeActive = SharedData.previewModeEnabled
    @State private var rcloneVersion: String = ""
    @State private var isLoadingVersion = false
    @State private var copiedItem: String? = nil

    // Local @State mirrors for SharedData toggles — SwiftUI needs @State to properly
    // track toggle changes in menubar .window style extras. Raw UserDefaults bindings
    // lose visual state on re-render.
    @State private var debugLogging = SharedData.debugModeEnabled
    @State private var fileLockingEnabled = FileLockManager.isEnabled
    @State private var skipExpensiveNetwork = SharedData.skipScheduledSyncsOnExpensiveNetwork
    @State private var skipBatteryPower = SharedData.skipScheduledSyncsOnBatteryPower
    @State private var storageBarsShown: Bool = !SharedData.storageUsageBarHidden
    @State private var storageBarsMonochrome: Bool = SharedData.storageUsageBarMonochrome
    @State private var storageSortMode: StorageSortMode = StorageSortMode.current
    @State private var dailyCap: String = SharedData.bandwidthDailyCap
    @State private var monthlyCap: String = SharedData.bandwidthMonthlyCap
    @State private var showDataUsageChart: Bool = SharedData.showDataUsageChart
    @AppStorage(MenuBarIndicatorKey.banners, store: .appGroup) private var menuBarShowBanners = false
    @AppStorage(MenuBarIndicatorKey.failedSyncs, store: .appGroup) private var menuBarShowFailedSyncs = false
    @AppStorage(MenuBarIndicatorKey.paused, store: .appGroup) private var menuBarShowPaused = false
    @AppStorage(MenuBarIndicatorKey.speed, store: .appGroup) private var menuBarShowSpeed = false
    @AppStorage(MenuBarIndicatorKey.totals24h, store: .appGroup) private var menuBarShowTotals24h = false
    @AppStorage(MenuBarIndicatorKey.uploads, store: .appGroup) private var menuBarShowUploads = true
    @State private var encryptDownloads = SharedData.encryptDownloadedMedia
    @State private var rememberRecentlyPlayed = SharedData.recentlyPlayedEnabled
    @State private var reduceCPU = SharedData.reduceCPUUsage
    @State private var cliCommandCopied = false
    /// Brief inline checkmark when "Reset Dismissed Banners" was just tapped.
    @State private var dismissedBannersResetConfirmation: Bool = false

    @EnvironmentObject var bookmarkManager: BookmarkManager

    let updateWebCredentials: (Bool) -> Void
    let openWebGUI: () -> Void
    let openSSLCertificateWindow: () -> Void
    let grantHomeFolderAccess: () -> Void
    let setStartAtLogin: (Bool) -> Void
    let showFileProviderRestartAlert: () -> Void

    var body: some View {
        if showAsTab {
            VStack(alignment: .leading, spacing: 0) {
                settingsContent
            }
            .onAppear {
                previewModeActive = SharedData.previewModeEnabled
                if previewModeActive {
                    loadRcloneVersion()
                }
                // Re-sync toggle state from SharedData when view appears
                // (fixes menubar toggles not reflecting changes until menu is closed and reopened)
                debugLogging = SharedData.debugModeEnabled
                fileLockingEnabled = FileLockManager.isEnabled
                skipExpensiveNetwork = SharedData.skipScheduledSyncsOnExpensiveNetwork
                skipBatteryPower = SharedData.skipScheduledSyncsOnBatteryPower
                encryptDownloads = SharedData.encryptDownloadedMedia
                rememberRecentlyPlayed = SharedData.recentlyPlayedEnabled
                reduceCPU = SharedData.reduceCPUUsage
                dailyCap = SharedData.bandwidthDailyCap
                monthlyCap = SharedData.bandwidthMonthlyCap
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSettingsSection)) { note in
                expandSection(for: note)
            }
        } else {
            DisclosureGroup(isExpanded: $isAdvancedSectionExpanded) {
                settingsContent
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
            } label: {
                Text("Settings")
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleTitleTap()
                    }
            }
            .onAppear {
                previewModeActive = SharedData.previewModeEnabled
                if previewModeActive {
                    loadRcloneVersion()
                }
                // Re-sync toggle state from SharedData when view appears
                // (fixes menubar toggles not reflecting changes until menu is closed and reopened)
                debugLogging = SharedData.debugModeEnabled
                fileLockingEnabled = FileLockManager.isEnabled
                skipExpensiveNetwork = SharedData.skipScheduledSyncsOnExpensiveNetwork
                skipBatteryPower = SharedData.skipScheduledSyncsOnBatteryPower
                encryptDownloads = SharedData.encryptDownloadedMedia
                rememberRecentlyPlayed = SharedData.recentlyPlayedEnabled
                reduceCPU = SharedData.reduceCPUUsage
                dailyCap = SharedData.bandwidthDailyCap
                monthlyCap = SharedData.bandwidthMonthlyCap
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSettingsSection)) { note in
                expandSection(for: note)
            }
        }
    }

    /// Widget deep-link: expand the section the tapped widget points at.
    /// "bandwidth" → System (the Data Usage Cap controls live there); "sync" →
    /// Offline Files (scheduled sync + offline pins). The Apple-Watch section is
    /// iOS-only, so macOS lands on Offline Files for the Sync widget.
    private func expandSection(for note: Notification) {
        let section = (note.userInfo?["section"] as? String) ?? ""
        withAnimation {
            isAdvancedSectionExpanded = true   // no-op in tab mode
            switch section {
            case "bandwidth":
                isSystemExpanded = true
            case "sync":
                isOfflineFilesExpanded = true
            default:
                break
            }
        }
    }

    @ViewBuilder
    private var settingsContent: some View {
        if showAsTab {
            // Collapsible sections for tab mode
            // Note: No ScrollView here - parent macOSSettingsTabContent provides scrolling
            VStack(alignment: .leading, spacing: 12) {
                // Wizard entry used to live here but settings is for
                // configuring things, not for guides. The wizard moved to
                // the Help tab (see HelpTabContent) where it sits alongside
                // documentation and other educational surfaces.
                DisclosureGroup(isExpanded: $isAppLockExpanded) {
                    VStack(alignment: .leading, spacing: 16) {
                        MacAppLockSettingsSection()
                        Divider()
                        Text("Lockdown")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        RemoteLockdownSettingsSection()
                    }
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("App Lock", systemImage: "lock")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isAppLockExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isServeExpanded) {
                    serveSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label(PlanText.paid(String(localized: "Serve")), systemImage: "server.rack")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isServeExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isFileProviderExpanded) {
                    fileProviderSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("File Locking", systemImage: "lock.doc")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isFileProviderExpanded.toggle() }
                        }
                }

                Divider()

                // Write routing — now that macOS Settings is its own real window
                // (not the menu-bar popover), the form embeds INLINE as a
                // DisclosureGroup, matching iOS and the other sections here. No
                // more separate window. The trailing summary on the label shows
                // the current destination at a glance while collapsed.
                DisclosureGroup(isExpanded: $isWriteRoutingExpanded) {
                    WriteRoutingSettingsView()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    HStack(spacing: 8) {
                        Label("Files App: Save to Enter Space", systemImage: "arrow.triangle.branch")
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        // Compact summary, hard-locked to one line.
                        if SharedData.writeRoutingEnabled, let remote = SharedData.writeRoutingRemote, !remote.isEmpty {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark.circle.fill")
                                Text(remote)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .font(.caption)
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: false, vertical: false)
                        } else {
                            Text("Off")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        handleCategoryTap { isWriteRoutingExpanded.toggle() }
                    }
                }

                Divider()

                DisclosureGroup(isExpanded: $isSystemExpanded) {
                    systemSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("System", systemImage: "gearshape.2")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isSystemExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isMediaExpanded) {
                    mediaSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Media", systemImage: "play.circle")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isMediaExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isiCloudExpanded) {
                    iCloudSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("iCloud Sync", systemImage: "icloud")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isiCloudExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isMediaLibrariesExpanded) {
                    MediaLibraryCardsSettingsSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Media Libraries", systemImage: "square.stack.3d.up.fill")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isMediaLibrariesExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isSpotlightExpanded) {
                    SpotlightSettingsSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Spotlight", systemImage: "magnifyingglass")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isSpotlightExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isEditorAssistExpanded) {
                    EditorAssistSettingsSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Code Editor Assist", systemImage: "sparkles")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isEditorAssistExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isSensitiveContentExpanded) {
                    SensitiveContentSettingsSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Sensitive Content", systemImage: "eye.slash")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isSensitiveContentExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isOfflineFilesExpanded) {
                    OfflineFilesSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Offline Files", systemImage: "arrow.down.circle")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isOfflineFilesExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isCacheExpanded) {
                    cacheManagementSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Cache & Maintenance", systemImage: "externaldrive")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isCacheExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isEnvironmentExpanded) {
                    RcloneEnvironmentSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Environment", systemImage: "terminal")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isEnvironmentExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isConfEncryptionExpanded) {
                    RcloneConfEncryptionSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Config Encryption", systemImage: "lock.shield")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isConfEncryptionExpanded.toggle() }
                        }
                }

                Divider()

                DisclosureGroup(isExpanded: $isTVUnlockExpanded) {
                    TVHiddenRemotesUnlockSectionContent()
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Apple TV Hidden Remotes", systemImage: "appletv")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isTVUnlockExpanded.toggle() }
                        }
                }

                // Version info — always present but COLLAPSIBLE like every
                // other category. A slow tap expands/collapses; 5 rapid taps
                // on the label toggle developer mode (handleCategoryTap
                // implements both behaviors).
                Divider()
                DisclosureGroup(isExpanded: $isVersionInfoExpanded) {
                    versionInfoSection
                        .padding(.top, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onAppear { loadRcloneVersion() }
                } label: {
                    Label("Version Info", systemImage: "info.circle")
                        .font(.headline)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            handleCategoryTap { isVersionInfoExpanded.toggle() }
                        }
                }
            }
            .padding(.vertical, 8)
        } else {
            // Flat view for DisclosureGroup mode (non-tab)
            VStack(alignment: .leading, spacing: 16) {
                MacAppLockSettingsSection()
                Divider()
                RemoteLockdownSettingsSection()
                Divider()
                serveSection
                Divider()
                fileProviderSection
                Divider()
                systemSection
                Divider()
                mediaSection
                Divider()
                iCloudSection
                Divider()
                Label("Spotlight", systemImage: "magnifyingglass")
                    .font(.headline)
                SpotlightSettingsSectionContent()
                Divider()
                Label("Code Editor Assist", systemImage: "sparkles")
                    .font(.headline)
                EditorAssistSettingsSectionContent()
                Divider()
                Label("Sensitive Content", systemImage: "eye.slash")
                    .font(.headline)
                SensitiveContentSettingsSectionContent()
                Divider()
                cacheManagementSection
                Divider()
                RcloneEnvironmentSectionContent()
                Divider()
                Text("Config Encryption")
                    .font(.headline)
                RcloneConfEncryptionSectionContent()
                Divider()
                Label("Version Info", systemImage: "info.circle")
                    .font(.headline)
                    .contentShape(Rectangle())
                    .onTapGesture { handleTitleTap() }
                versionInfoSection
            }
            .onAppear { loadRcloneVersion() }
        }
    }

    private func handleTitleTap() {
        let now = Date()
        let timeSinceLastTap = now.timeIntervalSince(lastTapTime)

        if timeSinceLastTap > 1.0 {
            // Too slow, reset counter
            titleTapCount = 1
        } else {
            titleTapCount += 1
        }
        lastTapTime = now

        if previewModeActive {
            // Triple tap to deactivate
            if titleTapCount >= 3 {
                previewModeActive = false
                SharedData.previewModeEnabled = false
                NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                titleTapCount = 0
            }
        } else {
            // 5 taps to activate
            if titleTapCount >= 5 {
                previewModeActive = true
                SharedData.previewModeEnabled = true
                NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                titleTapCount = 0
                loadRcloneVersion()
            }
        }
    }

    private func handleCategoryTap(toggle: () -> Void) {
        let now = Date()
        let timeSinceLastTap = now.timeIntervalSince(lastTapTime)

        if timeSinceLastTap > 0.6 {
            // Slow tap - toggle the category and reset counter
            titleTapCount = 1
            withAnimation {
                toggle()
            }
        } else {
            // Rapid tap - increment counter, don't toggle
            titleTapCount += 1

            // Check for developer mode activation/deactivation on rapid taps
            if previewModeActive {
                if titleTapCount >= 3 {
                    previewModeActive = false
                    SharedData.previewModeEnabled = false
                    NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                    titleTapCount = 0
                }
            } else {
                if titleTapCount >= 5 {
                    previewModeActive = true
                    SharedData.previewModeEnabled = true
                    NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                    titleTapCount = 0
                    loadRcloneVersion()
                }
            }
        }
        lastTapTime = now
    }

    private func loadRcloneVersion() {
        guard rcloneVersion.isEmpty else { return }
        isLoadingVersion = true

        struct VersionResponse: Decodable {
            let version: String?
            let goVersion: String?
            let os: String?
            let arch: String?
        }

        Rclone.getInstance().request(
            queryString: "core/version",
            jsonData: nil,
            timeout: 5,
            decodeAs: VersionResponse.self
        ) { (result: VersionResponse?, error) in
            DispatchQueue.main.async {
                isLoadingVersion = false
                if let result = result, let version = result.version {
                    rcloneVersion = version
                } else {
                    rcloneVersion = "Unknown"
                }
            }
        }
    }

    private var versionInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                // App version
                HStack {
                    Text("Enter Space")
                        .foregroundColor(.secondary)
                    Spacer()
                    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                    let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    Text("\(appVersion) (\(buildNumber))")
                        .foregroundColor(.primary)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
                    let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("Enter Space \(appVersion) (\(buildNumber))", forType: .string)
                    showCopiedFeedback(String(localized: "App Version Copied!"))
                }

                // Rclone version
                HStack {
                    Text("Rclone")
                        .foregroundColor(.secondary)
                    Spacer()
                    if isLoadingVersion {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Text(rcloneVersion)
                            .foregroundColor(.primary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if !rcloneVersion.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("Rclone \(rcloneVersion)", forType: .string)
                        showCopiedFeedback(String(localized: "Rclone Version Copied!"))
                    }
                }
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            // Centered copied feedback
            if let feedback = copiedItem {
                Text(feedback)
                    .font(.caption)
                    .foregroundColor(.green)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .transition(.opacity)
            }

            // Developer-mode-only controls. The version DETAILS above are
            // always available; these two appear only while developer mode is
            // active (5 rapid taps on the Version Info header enables it) and
            // disappear — along with hidden storage / hidden syncs everywhere —
            // when Disable Developer Mode is clicked.
            // Debug logging is the opt-in for a full log: available to
            // everyone, since without it the log holds problems only, with
            // names removed.
            Toggle("Debug Logging", isOn: $debugLogging)
                .onChange(of: debugLogging) { _, _ in
                    SharedData.debugModeEnabled = debugLogging
                    NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)
                }
                .tint(.orange)

            Text("Writes everything the app does to its log, including the names of your files and folders. Leave it off to keep the log short and safe to share: only problems are recorded, with names removed.")
                .font(.caption)
                .foregroundColor(.secondary)

            if previewModeActive {

                Button(action: {
                    previewModeActive = false
                    SharedData.previewModeEnabled = false
                    // Tell every dev-gated surface (hidden storage rows,
                    // hidden scheduled syncs, Home favorites/recently-played
                    // filtering, web debug UI) to re-read the flag.
                    NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                }) {
                    Label("Disable Developer Mode", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .glassEffect()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .developerModeChanged)) { _ in
            // Stay in sync when dev mode is toggled from another surface.
            previewModeActive = SharedData.previewModeEnabled
        }
    }

    private func showCopiedFeedback(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            copiedItem = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) {
                copiedItem = nil
            }
        }
    }

    // MARK: - Serve Section (replaces Web Access + Platform Integration)

    private var serveSection: some View {
        ServeSettingsSectionContent(
            webUsername: $webUsername,
            webPassword: $webPassword,
            updateWebCredentials: updateWebCredentials,
            openWebGUI: openWebGUI,
            openSSLCertificateWindow: openSSLCertificateWindow
        )
    }

    private var fileProviderSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Enable File Locking", isOn: $fileLockingEnabled)
                .onChange(of: fileLockingEnabled) { _, _ in
                    FileLockManager.isEnabled = fileLockingEnabled
                }

            Text("When enabled, files opened via Finder create a lock on the remote to prevent conflicts with other Enter Space devices.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if fileLockingEnabled {
                HStack {
                    Text("Lock Timeout:")
                    Picker("", selection: Binding(
                        get: { FileLockManager.lockTimeoutMinutes },
                        set: { FileLockManager.lockTimeoutMinutes = $0 }
                    )) {
                        Text("15 min").tag(15)
                        Text("30 min").tag(30)
                        Text("1 hour").tag(60)
                        Text("2 hours").tag(120)
                        Text("4 hours").tag(240)
                    }
                    .frame(width: 100)
                }
            }

            Button(action: {
                clearMyLocks()
            }) {
                HStack(spacing: 4) {
                    if isClearingLocks {
                        ProgressView()
                            .scaleEffect(0.6)
                    }
                    Text(isClearingLocks ? "Clearing..." : "Clear My Lock Files")
                        .foregroundStyle(.orange)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect()
            .disabled(isClearingLocks)

            Text("Removes all lock files you created on remotes. Use if locks weren't cleaned up properly.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Start at Login", isOn: $startAtLogin)
                .onChange(of: startAtLogin) { oldValue, newValue in
                    setStartAtLogin(newValue)
                }

            Divider()
                .padding(.vertical, 4)

            Text("Storage")
                .font(.subheadline)
                .fontWeight(.semibold)

            Toggle("Show Storage Usage Bars", isOn: $storageBarsShown)
                .onChange(of: storageBarsShown) { _, newValue in
                    SharedData.storageUsageBarHidden = !newValue
                }

            Text("Shows a thin used/free capacity bar under each storage location. Turn off to use plain row separators instead.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("Monochrome Usage Bars", isOn: $storageBarsMonochrome)
                .onChange(of: storageBarsMonochrome) { _, newValue in
                    SharedData.storageUsageBarMonochrome = newValue
                }
                .disabled(!storageBarsShown)

            Text("Uses a single neutral color for the bars instead of green / orange / red based on how full each location is.")
                .font(.caption)
                .foregroundColor(.secondary)

            Picker("Sort Storage By", selection: $storageSortMode) {
                ForEach(StorageSortMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.systemImage).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .onChange(of: storageSortMode) { _, newValue in
                SharedData.storageSortModeRaw = newValue.rawValue
                NotificationCenter.default.post(name: .storageSortModeChanged, object: nil)
            }

            Text("Order of the storage locations in the Storage list.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.vertical, 4)

            Text("Home Folder Access")
                .font(.subheadline)
                .fontWeight(.semibold)

            HStack {
                Image(systemName: bookmarkManager.hasHomeFolderAccess ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundColor(bookmarkManager.hasHomeFolderAccess ? .green : .secondary)
                Text("Grant the app permanent access to your home folder to avoid permission issues.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 8) {
                if !bookmarkManager.hasHomeFolderAccess {
                    Button {
                        grantHomeFolderAccess()
                    } label: {
                        Text("Grant Access")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .glassEffect()
                } else {
                    Button {
                        bookmarkManager.revokeHomeFolderAccess()
                    } label: {
                        Text("Revoke Access")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .glassEffect()
                }
            }

            Divider()
                .padding(.vertical, 4)

            Text("Scheduled Syncs")
                .font(.subheadline)
                .fontWeight(.semibold)

            Toggle("Skip on Expensive Networks", isOn: $skipExpensiveNetwork)
                .onChange(of: skipExpensiveNetwork) { _, _ in
                    SharedData.skipScheduledSyncsOnExpensiveNetwork = skipExpensiveNetwork
                }

            Text("Prevents scheduled syncs from running on cellular, personal hotspot, or other expensive connections. To skip syncs on a WiFi network like Starlink, enable Low Data Mode for that network in system settings.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("Skip on Battery Power", isOn: $skipBatteryPower)
                .onChange(of: skipBatteryPower) { _, _ in
                    SharedData.skipScheduledSyncsOnBatteryPower = skipBatteryPower
                }

            Text("Prevents scheduled syncs from running when the Mac is not connected to power. Manual syncs will still run.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.vertical, 4)

            // MARK: Backups

            Text("Backups")
                .font(.subheadline)
                .fontWeight(.semibold)

            HStack {
                Button {
                    BackupHealthSnooze.clearAll()
                    // The Recovery Confidence badge keeps its own state-based
                    // dismissal rather than a 14-day snooze, so it needs clearing
                    // too — otherwise "Reset Dismissed Banners" would visibly miss one.
                    RecoveryConfidenceBadgeDismissal.clearAll()
                    // Same notification pattern as iOS — the Home-tab banner
                    // section observes this and recomputes immediately.
                    NotificationCenter.default.post(name: .backupHealthBannersReset, object: nil)
                    dismissedBannersResetConfirmation = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        dismissedBannersResetConfirmation = false
                    }
                } label: {
                    Label("Reset Dismissed Banners", systemImage: "arrow.uturn.backward")
                }
                if dismissedBannersResetConfirmation {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
                Spacer()
            }
            .animation(.easeInOut(duration: 0.2), value: dismissedBannersResetConfirmation)

            Text("Re-shows any backup-health banners you've dismissed from the Home tab. Banners normally re-appear automatically after 14 days; use this to bring them back sooner.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.vertical, 4)

            Text("Resource Usage")
                .font(.subheadline)
                .fontWeight(.semibold)

            Toggle("Reduce CPU Usage", isOn: $reduceCPU)
                .onChange(of: reduceCPU) { _, newValue in
                    SharedData.reduceCPUUsage = newValue
                    Thread.current.qualityOfService = newValue ? .utility : .default
                    applyCPULimit(enabled: newValue)
                }

            Text("Further reduces parallel operations for minimal CPU usage. Drops transfers to 1 and checkers to 2. Requires a restart for full effect.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.vertical, 4)

            Text("Security")
                .font(.subheadline)
                .fontWeight(.semibold)

            sshKeysRow
            clientCertificatesRow

            Divider()
                .padding(.vertical, 4)

            Text("Bandwidth Limit")
                .font(.subheadline)
                .fontWeight(.semibold)

            RcloneValuePicker(
                label: "",
                type: .size,
                value: Binding(
                    get: { UserDefaults.appGroup.string(forKey: "bandwidthLimit") ?? "" },
                    set: { newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespaces)
                        if trimmed.isEmpty {
                            UserDefaults.appGroup.removeObject(forKey: "bandwidthLimit")
                            applyBandwidthLimit(rate: "off")
                        } else {
                            UserDefaults.appGroup.set(trimmed, forKey: "bandwidthLimit")
                            applyBandwidthLimit(rate: trimmed)
                        }
                    }
                ),
                placeholder: "Off"
            )

            Divider()
                .padding(.vertical, 4)

            Text("Data Usage Cap")
                .font(.subheadline)
                .fontWeight(.semibold)

            RcloneValuePicker(
                label: "Daily Cap",
                type: .size,
                value: Binding(
                    get: { dailyCap },
                    set: { newValue in
                        dailyCap = newValue
                        SharedData.bandwidthDailyCap = newValue
                    }
                ),
                placeholder: "Off"
            )

            RcloneValuePicker(
                label: "Monthly Cap",
                type: .size,
                value: Binding(
                    get: { monthlyCap },
                    set: { newValue in
                        monthlyCap = newValue
                        SharedData.bandwidthMonthlyCap = newValue
                    }
                ),
                placeholder: "Off"
            )

            Text("Pauses all automatic scheduled syncs when the cap is reached. Manual syncs always run regardless.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("Show Data Usage Chart", isOn: $showDataUsageChart)
                .onChange(of: showDataUsageChart) { _, newValue in
                    SharedData.showDataUsageChart = newValue
                }

            Divider()
                .padding(.vertical, 4)

            Text("Menu Bar Icon")
                .font(.subheadline)
                .fontWeight(.semibold)

            Text("Optional status shown next to the menu bar icon. Pending uploads is on by default; the rest are off.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("Banners needing attention", isOn: $menuBarShowBanners)
            Toggle("Recent sync failed", isOn: $menuBarShowFailedSyncs)
            Toggle("Syncs paused", isOn: $menuBarShowPaused)
            Toggle("Transfer speed (up / down)", isOn: $menuBarShowSpeed)
            Toggle("Data moved in the last 24 hours", isOn: $menuBarShowTotals24h)
            Toggle("Files still uploading from the volume", isOn: $menuBarShowUploads)

            Text("Speed and 24-hour totals count network traffic while Enter Space syncs are running. Pending uploads turns the icon while files you copied to the volume are still uploading, and shows a warning if one keeps failing.")
                .font(.caption)
                .foregroundColor(.secondary)

            Divider()
                .padding(.vertical, 4)

            Text("Rclone CLI Setup")
                .font(.subheadline)
                .fontWeight(.semibold)

            Text("Use the rclone command-line tool with Enter Space's configuration. Copy the command below and paste it into your terminal to set the config path for the current shell session. Add it to your shell profile (~/.zshrc) to make it permanent.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let cmd = ServeManager.rcloneCLISetupCommand() {
                HStack {
                    Text(cmd)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(2)
                        .foregroundColor(.primary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(cmd, forType: .string)
                        cliCommandCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            cliCommandCopied = false
                        }
                    } label: {
                        Image(systemName: cliCommandCopied ? "checkmark" : "doc.on.doc")
                            .foregroundColor(cliCommandCopied ? .green : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(Color.primary.opacity(0.05))
                .cornerRadius(6)

                if ServeManager.rcloneCLIConfigIsEncrypted() {
                    Text("This rclone.conf is encrypted with the config password set in Settings › Config Encryption, so rclone will ask for it. To use the CLI without one, clear the config password there; the file is then saved unencrypted.")
                        .font(.caption)
                        .foregroundColor(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 4) {
                Text("Requires rclone installed separately.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Installation Guide")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                    .onTapGesture {
                        if let url = URL(string: "https://rclone.org/install/") {
                            NSWorkspace.shared.open(url)
                        }
                    }
            }
        }
    }

    // MARK: - SSH Keys
    @Environment(\.openWindow) private var openWindow

    private var sshKeysRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("SSH Keys")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Manage SSH keys used for SFTP remotes and git operations.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                // First-class window — far more useful than a settings sheet for
                // a long-running activity like generating + copying public keys.
                openWindow(id: "ssh-keys-window")
            } label: {
                Text("Manage SSH Keys")
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
        }
    }

    private var clientCertificatesRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Client Certificates")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Import certificates for servers that require mutual TLS (mTLS), then choose one per remote.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button {
                openWindow(id: "client-certificates-window")
            } label: {
                Text("Manage Certificates")
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
        }
    }

    // MARK: - Lock Management State
    @State private var isClearingLocks = false

    // MARK: - iCloud Sync
    private var iCloudSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Sync via iCloud", isOn: $iCloudSyncOn)
                .toggleStyle(.checkbox)
                .onChange(of: iCloudSyncOn) { _, newValue in
                    SharedData.iCloudSyncEnabled = newValue
                    SharedData.iCloudChoiceMade = true
                }

            Text("When on, every password Enter Space stores — rclone remote credentials, serve passwords, SSH keys, Personal Access Tokens — replicates via iCloud Keychain across your Apple devices, and recently-played positions sync via iCloud Key-Value Store. Turning this off keeps NEW writes on this Mac only; existing iCloud entries remain accessible until you clear them.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "appletv")
                    .foregroundColor(.secondary)
                Text("Apple TV is read-only — it gets your rclone configuration via iCloud sync. Turning this off means the TV won't see any of the remotes you've added to Enter Space and the tvOS app won't be able to function. If you'd rather scope what the TV sees per-remote, use the context menu on a remote in the list and choose “Hide from Apple TV” instead of disabling iCloud entirely.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Clear button only when sync is OFF — gives the user a way
            // to wipe data they no longer want syncing without leaving
            // it in iCloud forever.
            if !iCloudSyncOn {
                Button {
                    // SwiftUI .alert dies inside the MenuBarExtra
                    // popover — use the AppKit-backed helper that
                    // presents an app-modal NSAlert that survives the
                    // popover dismissing on focus loss.
                    MenuBarAlert.confirm(
                        title: "Clear iCloud Synced Data?",
                        message: "This removes every synced password (rclone configs, serve passwords, SSH keys, Personal Access Tokens) and playback position from iCloud — and from your other Apple devices. Items written after iCloud sync was turned off remain on this Mac.",
                        confirmLabel: "Clear",
                        destructive: true
                    ) {
                        let summary = SharedData.clearAllICloudData()
                        let plural1 = summary.keychainItems == 1 ? "" : "s"
                        let plural2 = summary.kvsKeys == 1 ? "y" : "ies"
                        MenuBarAlert.info(
                            title: "Done",
                            message: "Removed \(summary.keychainItems) Keychain item\(plural1) and \(summary.kvsKeys) playback entr\(plural2) from iCloud."
                        )
                    }
                } label: {
                    Text("Clear iCloud Synced Data")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .foregroundColor(.red)
                }
                .buttonStyle(.plain)
                .glassEffect()
            }
        }
    }

    @State private var iCloudSyncOn: Bool = SharedData.iCloudSyncEnabled
    @State private var showingClearICloudConfirm = false
    @State private var showingClearedICloudResult = false
    @State private var clearedICloudSummary = ""

    // MARK: - Cache Management State
    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Encrypt Downloaded Files", isOn: $encryptDownloads)
                .onChange(of: encryptDownloads) { _, _ in
                    SharedData.encryptDownloadedMedia = encryptDownloads
                    MediaStreamConfiguration.encryptDownloads = encryptDownloads
                    MediaStreamConfiguration.backgroundAudioEnabled = true
                    MediaPlaybackService.shared.reconfigureAudioSession()
                    Task {
                        await MediaDownloadManager.shared.migrateEncryption(encrypt: encryptDownloads)
                    }
                }

            Text("When on, media files downloaded for offline playback are encrypted using your rolling app password. Encryption prevents background audio playback but protects downloaded files from being accessed outside the app.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("Remember Recently Played", isOn: $rememberRecentlyPlayed)
                .onChange(of: rememberRecentlyPlayed) { _, _ in
                    SharedData.recentlyPlayedEnabled = rememberRecentlyPlayed
                }
            .toggleStyle(.checkbox)

            Button {
                PlaybackPositionStore.clearAll()
            } label: {
                Text("Clear Recently Played")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect()
        }
    }

    @State private var isClearingCaches = false
    @State private var showingCacheAlert = false
    @State private var cacheAlertMessage = ""

    private var cacheManagementSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                if !isRestartingFileProvider {
                    showFileProviderRestartAlert()
                }
            } label: {
                Text(isRestartingFileProvider ? "Restarting..." : "Restart File Provider")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect()
            .disabled(isRestartingFileProvider)

            Button(action: {
                clearAllCaches()
            }) {
                HStack(spacing: 4) {
                    if isClearingCaches {
                        ProgressView()
                            .scaleEffect(0.6)
                    }
                    Text(isClearingCaches ? "Clearing..." : "Clear All Caches")
                        .foregroundStyle(.red)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect()
            .disabled(isClearingCaches)
            .help("Clears media thumbnails, metadata cache, and all rclone filesystem caches")

            Text("Clears media cache and rclone caches")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func clearAllCaches() {
        isClearingCaches = true

        Task {
            let stats = await CacheManager.shared.clearAllCaches()

            await MainActor.run {
                isClearingCaches = false

                // Build result message
                var messages: [String] = []
                if stats.webViewCacheCleared {
                    messages.append(String(localized: "Browser data cleared"))
                }
                if stats.mediaStreamCacheCleared {
                    messages.append(String(localized: "Media cache cleared"))
                }
                if stats.rcloneFSCacheCleared {
                    messages.append(String(localized: "File system cache cleared"))
                }
                if stats.rcloneRemotesCacheCleared > 0 {
                    messages.append("Remote caches cleared (\(stats.rcloneRemotesCacheCleared))")
                }
                if stats.scryptCacheCleared > 0 {
                    messages.append("Encryption key cache cleared (\(stats.scryptCacheCleared) key\(stats.scryptCacheCleared == 1 ? "" : "s"))")
                }

                let resultMessage: String
                if stats.errors.isEmpty {
                    resultMessage = messages.joined(separator: "\n")
                } else {
                    resultMessage = messages.joined(separator: "\n") + "\n\nErrors:\n" + stats.errors.joined(separator: "\n")
                }

                #if os(macOS)
                MenuBarAlert.info(title: "Cache Cleared", message: resultMessage)
                #else
                cacheAlertMessage = resultMessage
                showingCacheAlert = true
                #endif
            }
        }
    }

    private func clearMyLocks() {
        isClearingLocks = true

        Task {
            // Get all configured remotes
            let remotes = SharedData.enabledRemotes
            let clearedCount = await FileLockManager.shared.clearAllMyLocks(remotes: remotes)

            await MainActor.run {
                isClearingLocks = false
                let resultMessage = clearedCount > 0
                    ? "Cleared \(clearedCount) lock file\(clearedCount == 1 ? "" : "s")"
                    : "No lock files found"
                #if os(macOS)
                MenuBarAlert.info(title: "Cache Cleared", message: resultMessage)
                #else
                cacheAlertMessage = resultMessage
                showingCacheAlert = true
                #endif
            }
        }
    }


    private func applyCPULimit(enabled: Bool) {
        struct Empty: Decodable {}
        let transfers = enabled ? 1 : 2
        // Never drop Checkers below 4 — rclone's fs/walk degenerates into an
        // unbounded goroutine accumulator at low checker counts. See the
        // Checkers floor in Rclone.startRclone.
        let checkers = 4
        let optionsJSON: [String: Any] = ["main": ["Transfers": transfers, "Checkers": checkers]]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: optionsJSON) else { return }
        Rclone.getInstance().request(queryString: "options/set", jsonData: jsonData, timeout: 5, decodeAs: Empty.self) { (_, error) in
            if let error = error {
                print("⚡ CPU limit: failed to set options: \(error)")
            } else {
                print("⚡ CPU limit: Transfers=\(transfers), Checkers=\(checkers) applied")
            }
        }
    }

    private func applyBandwidthLimit(rate: String) {
        struct BwlimitRequest: Encodable {
            let rate: String
        }

        struct BwlimitResponse: Decodable {
            let bytesPerSecond: Int64?
            let rate: String?
        }

        let request = BwlimitRequest(rate: rate)
        guard let jsonData = try? JSONEncoder().encode(request) else {
            print("❌ Failed to encode bandwidth limit request")
            return
        }

        Rclone.getInstance().request(
            queryString: "core/bwlimit",
            jsonData: jsonData,
            timeout: 5,
            decodeAs: BwlimitResponse.self
        ) { (result: BwlimitResponse?, error) in
            if let error = error {
                print("❌ Failed to set bandwidth limit: \(error)")
            } else if let result = result {
                print("✅ Bandwidth limit set: \(result.rate ?? "off") (\(result.bytesPerSecond ?? 0) bytes/sec)")
            }
        }
    }
}
#endif
