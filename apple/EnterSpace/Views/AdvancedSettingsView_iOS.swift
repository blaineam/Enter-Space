//
//  AdvancedSettingsView_iOS.swift
//  EnterSpace
//
//  iOS-specific Advanced Settings UI
//

import SwiftUI
import WebKit
import MediaStream

#if os(iOS)

struct AdvancedSettingsView_iOS: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @Binding var isAdvancedSectionExpanded: Bool
    @Binding var webUsername: String
    @Binding var webPassword: String

    /// When true, shows content directly as a full page (for tab view). When false, uses DisclosureGroup.
    var showAsTab: Bool = false

    // Expandable section states (for tab view mode)
    @State private var isServeExpanded = false
    @State private var isFileLockingExpanded = false
    @State private var isWriteRoutingExpanded = false
    @State private var isSystemExpanded = false
    @State private var isMediaExpanded = false
    @State private var isMediaLibrariesExpanded = false
    @State private var isSpotlightExpanded = false
    @State private var isEditorAssistExpanded = false
    @State private var isSensitiveContentExpanded = false
    @State private var isCarPlayExpanded = false
    @State private var isOfflineFilesExpanded = false
    @State private var isWatchSyncExpanded = false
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
    @State private var copiedFeedback: String? = nil
    @State private var showSubscriptionDetails = false

    let updateWebCredentials: (Bool) -> Void
    let openWebGUI: () -> Void
    let clearWebViewCache: () -> Void
    var showScheduledSyncs: (() -> Void)? = nil

    var body: some View {
        Group {
            if showAsTab {
                settingsContent
                    .onAppear {
                        previewModeActive = SharedData.previewModeEnabled
                        if previewModeActive {
                            loadRcloneVersion()
                        }
                    }
            } else {
                DisclosureGroup(isExpanded: $isAdvancedSectionExpanded) {
                    settingsContent
                        .padding(.vertical, 8)
                        .padding(.leading, -20)
                } label: {
                    Label("Settings", systemImage: "gearshape")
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
                }
            }
        }
        .sheet(isPresented: $showSubscriptionDetails) {
            PaywallView()
        }
        .sheet(isPresented: $showingClientCertsSheet) {
            NavigationStack {
                ClientCertificateManagerView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingClientCertsSheet = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showingSSHKeysSheet) {
            NavigationStack {
                SSHKeyManagerView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingSSHKeysSheet = false }
                        }
                    }
            }
        }
        // Widget deep-link: expand the section the tapped widget points at.
        // "bandwidth" → System (Data Usage Cap lives in systemSectionContent);
        // "sync" → Offline Files + Apple Watch (scheduled sync + offline pins).
        .onReceive(NotificationCenter.default.publisher(for: .openSettingsSection)) { note in
            let section = (note.userInfo?["section"] as? String) ?? ""
            withAnimation {
                isAdvancedSectionExpanded = true   // no-op in tab mode
                switch section {
                case "bandwidth":
                    isSystemExpanded = true
                case "sync":
                    isOfflineFilesExpanded = true
                    isWatchSyncExpanded = true
                default:
                    break
                }
            }
        }
    }

    /// Drives the SSH Key Manager modal presented from the Security row.
    @State private var showingSSHKeysSheet = false
    @State private var showingClientCertsSheet = false

    // Bandwidth cap local state (synced to SharedData)
    @State private var dailyCap: String = SharedData.bandwidthDailyCap
    @State private var monthlyCap: String = SharedData.bandwidthMonthlyCap
    @State private var showDataUsageChart: Bool = SharedData.showDataUsageChart
    @State private var storageBarsShown: Bool = !SharedData.storageUsageBarHidden
    @State private var storageBarsMonochrome: Bool = SharedData.storageUsageBarMonochrome
    @State private var storageSortMode: StorageSortMode = StorageSortMode.current
    /// Local mirror of SharedData.keepDisplayAwake. A Binding straight onto the
    /// defaults-backed property never invalidated the view, so the switch did
    /// not move when tapped (the setting changed, the control did not).
    @State private var keepDisplayAwake: Bool = SharedData.keepDisplayAwake
    @State private var debugLogging: Bool = SharedData.debugModeEnabled

    /// Drives the iCloud-clear confirm + result alerts in iCloudSection.
    @State private var iCloudSyncOn: Bool = SharedData.iCloudSyncEnabled
    @State private var showingClearICloudConfirm = false
    @State private var showingClearedICloudResult = false
    @State private var clearedICloudSummary = ""

    /// Brief inline confirmation that "Reset Dismissed Banners" was just
    /// tapped — fades out a couple seconds later. We use this instead of an
    /// alert because the action is trivially reversible (banners just
    /// reappear; no data loss) so a modal would be overkill.
    @State private var dismissedBannersResetConfirmation: Bool = false

    @ViewBuilder
    private var settingsContent: some View {
        if showAsTab {
            // Simple list view for tab mode - no complex generics
            List {
                // Plans and subscription management
                if SubscriptionManager.shared.status != .loading {
                    Section {
                        Button {
                            showSubscriptionDetails = true
                        } label: {
                            HStack {
                                // Match siblings (Scheduled Syncs etc.) which
                                // use .accentColor for their leading icon.
                                Image(systemName: "creditcard")
                                    .foregroundColor(.accentColor)
                                Text(SubscriptionManager.shared.status.isUnlocked
                                     ? LocalizedStringKey("Subscription Details") : LocalizedStringKey("Paid Plans"))
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                            }
                        }
                    }
                }

                SuitePlansSettingsSection()

                // Scheduled Syncs at top of settings
                if let showScheduledSyncs = showScheduledSyncs {
                    Section {
                        Button(action: showScheduledSyncs) {
                            HStack {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.accentColor)
                                Text("Scheduled Syncs")
                                    .foregroundColor(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                            }
                        }
                    }
                }

                // Wizard entry used to live here. Moved to the Help tab (see
                // HelpTabContent) — Settings is for configuring things, Help
                // is for guides. Banner remains the canonical entry point.

                Section {
                    DisclosureGroup(isExpanded: $isServeExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            ServeSettingsSectionContent(
                                webUsername: $webUsername,
                                webPassword: $webPassword,
                                updateWebCredentials: updateWebCredentials,
                                openWebGUI: openWebGUI,
                                openSSLCertificateWindow: nil
                            )
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label(PlanText.paid(String(localized: "Serve")), systemImage: "server.rack")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isFileLockingExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            fileLockingSectionContent
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("File Locking", systemImage: "lock")
                    }
                }
                .listRowSeparator(.hidden)

                // Write routing — opt-in feature that lets the Enter Space FPE
                // accept saves from other apps at root and redirect them into a
                // user-chosen folder on a real remote. See WriteRoutingSettingsView
                // for the explanation surface; the model lives in
                // EnterSpaceShared/WriteRoutingConfig.swift.
                Section {
                    DisclosureGroup(isExpanded: $isWriteRoutingExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            WriteRoutingSettingsView()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Files App: Save to Enter Space", systemImage: "arrow.triangle.branch")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isSystemExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            systemSectionContent
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("System", systemImage: "gearshape.2")
                            .contentShape(Rectangle())
                            .onTapGesture {
                                handleSystemTap()
                            }
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isMediaExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            mediaSectionContent
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Media", systemImage: "play.circle")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isMediaLibrariesExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            MediaLibraryCardsSettingsSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Media Libraries", systemImage: "square.stack.3d.up.fill")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isSpotlightExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            SpotlightSettingsSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Spotlight", systemImage: "magnifyingglass")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isEditorAssistExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            EditorAssistSettingsSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Code Editor Assist", systemImage: "sparkles")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isSensitiveContentExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            SensitiveContentSettingsSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Sensitive Content", systemImage: "eye.slash")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isCarPlayExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            CarPlaySettingsSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("CarPlay", systemImage: "car")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isOfflineFilesExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            OfflineFilesSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Offline Files", systemImage: "arrow.down.circle")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isWatchSyncExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            WatchSyncSectionContent()
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        // Bug A: the watch-sync area was a dead entry — tapping
                        // "Apple Watch" never expanded the disclosure, so the
                        // user never reached the sync controls or any progress.
                        // Inside a List row a bare DisclosureGroup label only
                        // hit-tests on the chevron/text glyphs; the surrounding
                        // row whitespace fell through and the toggle never
                        // fired. Give the label a full-width hit target and an
                        // explicit tap that flips the expansion state, and tag
                        // it so live UI tests can drive it deterministically.
                        Label("Apple Watch", systemImage: "applewatch")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation { isWatchSyncExpanded.toggle() }
                            }
                            .accessibilityIdentifier("settings.appleWatch.disclosure")
                            .accessibilityAddTraits(.isButton)
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isCacheExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            cacheSectionContent
                        }
                        .padding(.top, 8)
                        .padding(.leading, -20)
                    } label: {
                        Label("Cache & Maintenance", systemImage: "externaldrive")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isEnvironmentExpanded) {
                        RcloneEnvironmentSectionContent()
                            .padding(.top, 8)
                            .padding(.leading, -20)
                    } label: {
                        Label("Environment", systemImage: "terminal")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isConfEncryptionExpanded) {
                        RcloneConfEncryptionSectionContent()
                            .padding(.top, 8)
                            .padding(.leading, -20)
                    } label: {
                        Label("Config Encryption", systemImage: "lock.shield")
                    }
                }
                .listRowSeparator(.hidden)

                Section {
                    DisclosureGroup(isExpanded: $isTVUnlockExpanded) {
                        TVHiddenRemotesUnlockSectionContent()
                            .padding(.top, 8)
                            .padding(.leading, -20)
                    } label: {
                        Label("Apple TV Hidden Remotes", systemImage: "appletv")
                    }
                }
                .listRowSeparator(.hidden)

                // Version info — always present but COLLAPSIBLE. A slow tap
                // expands/collapses; 5 rapid taps toggle developer mode.
                Section {
                    DisclosureGroup(isExpanded: $isVersionInfoExpanded) {
                        VStack(alignment: .leading, spacing: 12) {
                            versionInfoContent
                        }
                        .padding(.top, 8)
                        .onAppear { loadRcloneVersion() }
                    } label: {
                        Label("Version Info", systemImage: "info.circle")
                            .contentShape(Rectangle())
                            .onTapGesture {
                                handleCategoryTap { isVersionInfoExpanded.toggle() }
                            }
                    }
                }
                .listRowSeparator(.hidden)
            }
            .listStyle(.insetGrouped)
            .listRowSeparator(.hidden)
            .environment(\.defaultMinListRowHeight, 10)
            .confirmationDialog("Clear All Caches?", isPresented: $showingCacheConfirmation, titleVisibility: .visible) {
                Button("Clear All Caches", role: .destructive) {
                    clearAllCaches()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("This will clear WebView browser data, media thumbnails, metadata cache, and all rclone filesystem caches. This action cannot be undone.")
            }
            .alert("Cache Cleared", isPresented: $showingCacheAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(cacheAlertMessage)
            }
        } else {
            // Flat view for DisclosureGroup mode
            VStack(alignment: .leading, spacing: 16) {
                serveSection
                Divider()
                filesIntegrationResetSection
                Divider()
                fileLockingSection
                Divider()
                systemSection
                Divider()
                mediaSection
                Divider()
                spotlightSection

                Divider()

                sensitiveContentSection
                Divider()
                iCloudSection
                Divider()
                cacheManagementSection
                Divider()
                RcloneEnvironmentSectionContent()
                Divider()
                Label("Version Info", systemImage: "info.circle")
                    .contentShape(Rectangle())
                    .onTapGesture { handleTitleTap() }
                versionInfoSection
            }
            .onAppear { loadRcloneVersion() }
        }
    }

    /// Category-label tap handler: a slow tap toggles the section open or
    /// closed; rapid consecutive taps count toward the developer-mode
    /// activate (5 taps) / deactivate (3 taps) sequence without fluttering
    /// the disclosure. Mirrors the macOS implementation.
    private func handleCategoryTap(toggle: () -> Void) {
        let now = Date()
        let timeSinceLastTap = now.timeIntervalSince(lastTapTime)

        if timeSinceLastTap > 0.6 {
            titleTapCount = 1
            withAnimation {
                toggle()
            }
        } else {
            titleTapCount += 1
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

    private func handleTitleTap() {
        let now = Date()
        let timeSinceLastTap = now.timeIntervalSince(lastTapTime)

        if timeSinceLastTap > 0.5 {
            // Too slow for multi-tap, reset counter and toggle expansion
            titleTapCount = 1
            withAnimation {
                isAdvancedSectionExpanded.toggle()
            }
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
                // Haptic feedback
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
            }
        } else {
            // 5 taps to activate
            if titleTapCount >= 5 {
                previewModeActive = true
                SharedData.previewModeEnabled = true
                NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                titleTapCount = 0
                loadRcloneVersion()
                // Haptic feedback
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)
            }
        }
    }

    private func handleSystemTap() {
        let now = Date()
        let timeSinceLastTap = now.timeIntervalSince(lastTapTime)

        if timeSinceLastTap > 0.4 {
            // Too slow for multi-tap, reset counter and toggle section
            titleTapCount = 1
            withAnimation {
                isSystemExpanded.toggle()
            }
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
                // Haptic feedback
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
            }
        } else {
            // 5 taps to activate
            if titleTapCount >= 5 {
                previewModeActive = true
                SharedData.previewModeEnabled = true
                NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                titleTapCount = 0
                loadRcloneVersion()
                // Haptic feedback
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)
            }
        }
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

    private func showCopiedFeedback(_ message: String) {
        withAnimation {
            copiedFeedback = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation {
                copiedFeedback = nil
            }
        }
    }

    private var versionInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Version Info")
                .font(.headline)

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
                    UIPasteboard.general.string = "Enter Space \(appVersion) (\(buildNumber))"
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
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
                        UIPasteboard.general.string = "Rclone \(rcloneVersion)"
                        let generator = UIImpactFeedbackGenerator(style: .light)
                        generator.impactOccurred()
                        showCopiedFeedback(String(localized: "Rclone Version Copied!"))
                    }
                }
            }
            .padding()
            .background(Color(.secondarySystemBackground))
            .cornerRadius(10)

            if let feedback = copiedFeedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundColor(.green)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .transition(.opacity)
            }

            // Disable developer mode button (dev-mode only)
            if previewModeActive {
            Label("Disable Developer Mode", systemImage: "xmark.circle")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .foregroundStyle(.orange)
                .contentShape(Rectangle())
                .glassEffect()
                .onTapGesture {
                    previewModeActive = false
                    SharedData.previewModeEnabled = false
                    NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                }
            }
        }
    }

    // MARK: - Lock Management State
    @State private var isClearingLocks = false

    // MARK: - Cache Management State
    @State private var isClearingCaches = false
    @State private var showingCacheAlert = false
    @State private var cacheAlertMessage = ""
    @State private var showingCacheConfirmation = false

    // MARK: - Serve Section (replaces Web Access)

    private var serveSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(PlanText.paid(String(localized: "Serve")), systemImage: "server.rack")
                .font(.headline)

            ServeSettingsSectionContent(
                webUsername: $webUsername,
                webPassword: $webPassword,
                updateWebCredentials: updateWebCredentials,
                openWebGUI: openWebGUI,
                openSSLCertificateWindow: nil
            )
        }
    }

    @State private var isRestartingFilesIntegration = false
    @State private var showFilesRestartConfirm = false

    /// Rebuilds the Files integration when the system's own state for it is
    /// stuck (permanently "Paused", a root that keeps showing disabled
    /// remotes, downloads that fail instantly).
    private var filesIntegrationResetSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Files Integration", systemImage: "arrow.triangle.2.circlepath")
                .font(.headline)

            Button(role: .destructive) {
                showFilesRestartConfirm = true
            } label: {
                HStack {
                    Text("Reset Files Integration")
                    if isRestartingFilesIntegration {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .buttonStyle(.borderless)   // a plain Button inside a Form row does not receive taps
            .contentShape(Rectangle())
            .disabled(isRestartingFilesIntegration)

            Text("Removes Enter Space from the Files app and adds it back. Use this if Files says syncing is paused, shows remotes you turned off, or won't download. Downloads in progress are interrupted.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            FilesDiagnosticsView()
        }
        .confirmationDialog("Reset Files Integration", isPresented: $showFilesRestartConfirm, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                isRestartingFilesIntegration = true
                Task { @MainActor in
                    defer { isRestartingFilesIntegration = false }
                    do {
                        try await RcloneManager.restartFileProviderDomains(rcloneManager)
                    } catch {
                        print("⚠️ Files integration reset failed: \(error)")
                    }
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Enter Space will be removed from the Files app and added back. Any file operations in progress are interrupted.")
        }
    }

    private var fileLockingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("File Locking", systemImage: "lock")
                .font(.headline)

            Toggle("Enable File Locking", isOn: Binding(
                get: { FileLockManager.isEnabled },
                set: { FileLockManager.isEnabled = $0 }
            ))

            Text("When enabled, files opened via Files app create a lock on the remote to prevent conflicts with other Enter Space devices. Locks auto-expire after the timeout period.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if FileLockManager.isEnabled {
                HStack {
                    Text("Lock Timeout")
                    Spacer()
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
                    .pickerStyle(.menu)
                }

                Text("Locks automatically expire after this period if not released. Longer timeouts are useful for extended editing sessions.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if isClearingLocks {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text("Clearing...")
                } else {
                    Label("Clear My Lock Files", systemImage: "lock.open")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundColor(isClearingLocks ? .secondary : .orange)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture {
                if !isClearingLocks {
                    clearMyLocks()
                }
            }
        }
    }

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("System", systemImage: "gearshape.2")
                .font(.headline)
                .contentShape(Rectangle())
                .onTapGesture {
                    handleSystemTap()
                }

            Text("Display")
                .font(.subheadline)
                .fontWeight(.semibold)

            keepDisplayAwakeToggle

            Text("Prevents the device from sleeping while the app is open. Automatically allows sleep after 1 hour.")
                .font(.caption)
                .foregroundColor(.secondary)

            BiometricSettingsView()
            RemoteLockdownSettingsSection()

            Text("Security")
                .font(.subheadline)
                .fontWeight(.semibold)
                .padding(.top, 8)

            Button {
                showingClientCertsSheet = true
            } label: {
                HStack {
                    Image(systemName: "lock.shield.fill")
                        .foregroundColor(.accentColor)
                    Text("Client Certificates")
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            Button {
                showingSSHKeysSheet = true
            } label: {
                HStack {
                    Image(systemName: "key.horizontal.fill")
                        .foregroundColor(.accentColor)
                    Text("SSH Keys")
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("Manage SSH keys used for SFTP remotes and (later) git operations from the in-app code editor.")
                .font(.caption)
                .foregroundColor(.secondary)

            Text("Scheduled Syncs")
                .font(.subheadline)
                .fontWeight(.semibold)
                .padding(.top, 8)

            PersistedToggle("Skip on Expensive Networks",
                            get: { SharedData.skipScheduledSyncsOnExpensiveNetwork },
                            set: { SharedData.skipScheduledSyncsOnExpensiveNetwork = $0 })

            Text("Prevents scheduled syncs from running on cellular, personal hotspot, or other expensive connections. To skip syncs on a WiFi network like Starlink, enable Low Data Mode for that network in iOS Settings → Wi-Fi.")
                .font(.caption)
                .foregroundColor(.secondary)

            PersistedToggle("Skip on Battery Power",
                            get: { SharedData.skipScheduledSyncsOnBatteryPower },
                            set: { SharedData.skipScheduledSyncsOnBatteryPower = $0 })

            Text("Prevents scheduled syncs from running when the device is not connected to power. Manual syncs will still run.")
                .font(.caption)
                .foregroundColor(.secondary)

            Text("Bandwidth Limit")
                .font(.subheadline)
                .fontWeight(.semibold)
                .padding(.top, 8)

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

            bandwidthCapContent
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


    private var mediaSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Media", systemImage: "play.circle")
                .font(.headline)

            mediaSectionContent
        }
    }

    private var spotlightSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Spotlight", systemImage: "magnifyingglass")
                .font(.headline)

            SpotlightSettingsSectionContent()
        }
    }

    private var sensitiveContentSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Sensitive Content", systemImage: "eye.slash")
                .font(.headline)

            SensitiveContentSettingsSectionContent()
        }
    }

    private var iCloudSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("iCloud Sync", systemImage: "icloud")
                .font(.headline)

            Toggle("Sync via iCloud", isOn: $iCloudSyncOn)
                .onChange(of: iCloudSyncOn) { _, newValue in
                    SharedData.iCloudSyncEnabled = newValue
                    SharedData.iCloudChoiceMade = true
                }

            Text("When on, every password Enter Space stores — rclone remote credentials, serve passwords, SSH keys, Personal Access Tokens — replicates via iCloud Keychain across your Apple devices, and recently-played positions sync via iCloud Key-Value Store. Turning this off keeps NEW writes on this device only; existing iCloud entries remain accessible.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Label {
                Text("Apple TV is read-only — it gets your rclone configuration via iCloud sync. Turning this off means the TV won't see any of the remotes you've added to Enter Space and the tvOS app won't be able to function. If you'd rather scope what the TV sees per-remote, use the context menu on a remote in the list and tap “Hide from Apple TV” instead of disabling iCloud entirely.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "appletv")
                    .foregroundStyle(.secondary)
            }

            // Only relevant when iCloud is OFF — then the user has
            // synced data they may want gone for good. Hidden when ON
            // so we don't tempt anyone into wiping data they're still
            // syncing across devices.
            if !iCloudSyncOn {
                Label("Clear iCloud Synced Data", systemImage: "trash")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .foregroundStyle(.red)
                    .contentShape(Rectangle())
                    .glassEffect()
                    .onTapGesture {
                        showingClearICloudConfirm = true
                    }
            }
        }
        .alert("Clear iCloud Synced Data?", isPresented: $showingClearICloudConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) {
                let summary = SharedData.clearAllICloudData()
                clearedICloudSummary = "Removed \(summary.keychainItems) Keychain item\(summary.keychainItems == 1 ? "" : "s") and \(summary.kvsKeys) playback entr\(summary.kvsKeys == 1 ? "y" : "ies") from iCloud."
                showingClearedICloudResult = true
            }
        } message: {
            Text("This removes every synced password (rclone configs, serve passwords, SSH keys, Personal Access Tokens) and playback position from iCloud — and from your other Apple devices. Items written after iCloud sync was turned off remain on this device.")
        }
        .alert("Done", isPresented: $showingClearedICloudResult) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(clearedICloudSummary)
        }
    }

    @ViewBuilder
    private var mediaSectionContent: some View {
        PersistedToggle("Remember Recently Played",
                        get: { SharedData.recentlyPlayedEnabled },
                        set: { SharedData.recentlyPlayedEnabled = $0 })

        Label("Clear Recently Played", systemImage: "clock.arrow.circlepath")
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture {
                PlaybackPositionStore.clearAll()
            }

        PersistedToggle("Encrypt Downloaded Files",
            get: { SharedData.encryptDownloadedMedia },
            set: { newValue in
                SharedData.encryptDownloadedMedia = newValue
                MediaStreamConfiguration.encryptDownloads = newValue
                MediaStreamConfiguration.backgroundAudioEnabled = true
                MediaPlaybackService.shared.reconfigureAudioSession()
                // Migrate existing downloaded files to match the new encryption state
                Task {
                    await MediaDownloadManager.shared.migrateEncryption(encrypt: newValue)
                }
            })

        Text("When on, media files downloaded for offline playback are encrypted using your rolling app password. Existing downloads will be re-encrypted on the next password rotation.\n\nEncryption prevents background audio playback, mini player, and lock screen controls, but protects downloaded files from being accessed outside the app.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var cacheManagementSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Cache & Maintenance", systemImage: "externaldrive")
                .font(.headline)

            Label("Clear In-App Web Browser Data", systemImage: "trash")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .foregroundStyle(.orange)
                .contentShape(Rectangle())
                .glassEffect()
                .onTapGesture {
                    clearWebViewCache()
                }

            HStack {
                if isClearingCaches {
                    ProgressView()
                        .scaleEffect(0.8)
                    Text("Clearing...")
                } else {
                    Label("Clear All Caches", systemImage: "trash.fill")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundColor(isClearingCaches ? .secondary : .red)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture {
                if !isClearingCaches {
                    showingCacheConfirmation = true
                }
            }
        }
        .confirmationDialog("Clear All Caches?", isPresented: $showingCacheConfirmation, titleVisibility: .visible) {
            Button("Clear All Caches", role: .destructive) {
                clearAllCaches()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will clear WebView browser data, media thumbnails, metadata cache, and all rclone filesystem caches. This action cannot be undone.")
        }
        .alert("Cache Cleared", isPresented: $showingCacheAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(cacheAlertMessage)
        }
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
                    messages.append(String(localized: "Remote caches cleared (\(stats.rcloneRemotesCacheCleared))"))
                }
                if stats.scryptCacheCleared > 0 {
                    messages.append(String(localized: "Encryption key cache cleared (\(stats.scryptCacheCleared) key\(stats.scryptCacheCleared == 1 ? "" : "s"))"))
                }

                if stats.errors.isEmpty {
                    cacheAlertMessage = messages.joined(separator: "\n")
                } else {
                    cacheAlertMessage = messages.joined(separator: "\n") + "\n\nErrors:\n" + stats.errors.joined(separator: "\n")
                }

                showingCacheAlert = true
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
                cacheAlertMessage = clearedCount > 0
                    ? "Cleared \(clearedCount) lock file\(clearedCount == 1 ? "" : "s")"
                    : "No lock files found"
                showingCacheAlert = true
            }
        }
    }

    // MARK: - Content-Only Section Views (for expandable cards)

    @ViewBuilder
    private var fileLockingSectionContent: some View {
        Toggle("Enable File Locking", isOn: Binding(
            get: { FileLockManager.isEnabled },
            set: { FileLockManager.isEnabled = $0 }
        ))

        Text("When enabled, files opened via Files app create a lock on the remote to prevent conflicts with other Enter Space devices. Locks auto-expire after the timeout period.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if FileLockManager.isEnabled {
            HStack {
                Text("Lock Timeout")
                Spacer()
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
                .pickerStyle(.menu)
            }

            Text("Locks automatically expire after this period if not released. Longer timeouts are useful for extended editing sessions.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
            if isClearingLocks {
                ProgressView()
                    .scaleEffect(0.8)
                Text("Clearing...")
            } else {
                Label("Clear My Lock Files", systemImage: "lock.open")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .foregroundColor(isClearingLocks ? .secondary : .orange)
        .contentShape(Rectangle())
        .glassEffect()
        .onTapGesture {
            if !isClearingLocks {
                clearMyLocks()
            }
        }
    }

    private var keepDisplayAwakeToggle: some View {
        Toggle("Keep Display Awake", isOn: $keepDisplayAwake)
            .onChange(of: keepDisplayAwake) { _, newValue in
                SharedData.keepDisplayAwake = newValue
                DisplayAwakeManager.shared.updateAwakeState()
            }
    }

    @ViewBuilder
    private var systemSectionContent: some View {
        filesIntegrationResetSection
        Divider()
        Text("Display")
            .font(.subheadline)
            .fontWeight(.semibold)

        keepDisplayAwakeToggle

        Text("Prevents the device from sleeping while the app is open. Automatically allows sleep after 1 hour.")
            .font(.caption)
            .foregroundColor(.secondary)

        Text("Storage")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

        Toggle("Show Storage Usage Bars", isOn: $storageBarsShown)
            .onChange(of: storageBarsShown) { _, newValue in
                SharedData.storageUsageBarHidden = !newValue
            }

        Text("Shows a thin used/free capacity bar under each storage location in the Storage tab. Turn off to use plain row separators instead.")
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
        .onChange(of: storageSortMode) { _, newValue in
            SharedData.storageSortModeRaw = newValue.rawValue
            NotificationCenter.default.post(name: .storageSortModeChanged, object: nil)
        }

        Text("Order of the storage locations in the Storage tab.")
            .font(.caption)
            .foregroundColor(.secondary)

        BiometricSettingsView()
        RemoteLockdownSettingsSection()

        Text("Security")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

        // Plain text row to match the rest of the System section's
        // controls (Toggle, plain labels). The previous key.horizontal
        // icon + accent color stood out and looked like a different
        // visual language than every other System item.
        Button {
            showingClientCertsSheet = true
        } label: {
            HStack {
                Text("Client Certificates")
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)

        Button {
            showingSSHKeysSheet = true
        } label: {
            HStack {
                Text("SSH Keys")
                    .foregroundColor(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        Text("Manage SSH keys used for SFTP remotes and git operations from the in-app code editor.")
            .font(.caption)
            .foregroundColor(.secondary)

        Text("Scheduled Syncs")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

        PersistedToggle("Skip on Expensive Networks",
                        get: { SharedData.skipScheduledSyncsOnExpensiveNetwork },
                        set: { SharedData.skipScheduledSyncsOnExpensiveNetwork = $0 })

        Text("Prevents scheduled syncs from running on cellular, personal hotspot, or other expensive connections. To skip syncs on a WiFi network like Starlink, enable Low Data Mode for that network in iOS Settings → Wi-Fi.")
            .font(.caption)
            .foregroundColor(.secondary)

        // MARK: Backups

        Text("Backups")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

        // Reset all Home-tab backup-health banner dismissals so previously
        // snoozed recommendations reappear. The banner snooze window is 14
        // days (see BackupHealthSnooze) — this is the explicit "I want to
        // see them again sooner" escape hatch.
        Button {
            BackupHealthSnooze.clearAll()
            // The Recovery Confidence badge keeps its own state-based
            // dismissal rather than a 14-day snooze, so it needs clearing
            // too — otherwise "Reset Dismissed Banners" would visibly miss one.
            RecoveryConfidenceBadgeDismissal.clearAll()
            // Notify the Home-tab banner section to recompute now — it
            // observes this and bumps its snoozeTick so previously-snoozed
            // banners reappear without the user navigating away and back.
            NotificationCenter.default.post(name: .backupHealthBannersReset, object: nil)
            dismissedBannersResetConfirmation = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                dismissedBannersResetConfirmation = false
            }
        } label: {
            HStack {
                Label("Reset Dismissed Banners", systemImage: "arrow.uturn.backward")
                    .foregroundColor(.primary)
                Spacer()
                if dismissedBannersResetConfirmation {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.2), value: dismissedBannersResetConfirmation)

        Text("Re-shows any backup-health banners you've dismissed from the Home tab. Banners normally re-appear automatically after 14 days; use this to bring them back sooner.")
            .font(.caption)
            .foregroundColor(.secondary)

        Text("Bandwidth Limit")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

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

        bandwidthCapContent
    }

    @ViewBuilder
    private var bandwidthCapContent: some View {
        Text("Data Usage Cap")
            .font(.subheadline)
            .fontWeight(.semibold)
            .padding(.top, 8)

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

        Text("Pauses all automatic scheduled syncs when the cap is reached. Manual syncs always run regardless. Stats reset at midnight (daily) and on the 1st of each month.")
            .font(.caption)
            .foregroundColor(.secondary)

        Toggle("Show Data Usage Chart", isOn: $showDataUsageChart)
            .onChange(of: showDataUsageChart) { _, newValue in
                SharedData.showDataUsageChart = newValue
            }
    }

    @ViewBuilder
    private var cacheSectionContent: some View {
        Label("Clear In-App Web Browser Data", systemImage: "trash")
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture {
                clearWebViewCache()
            }

        HStack {
            if isClearingCaches {
                ProgressView()
                    .scaleEffect(0.8)
                Text("Clearing...")
            } else {
                Label("Clear All Caches", systemImage: "trash.fill")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .foregroundColor(isClearingCaches ? .secondary : .red)
        .contentShape(Rectangle())
        .glassEffect()
        .onTapGesture {
            if !isClearingCaches {
                showingCacheConfirmation = true
            }
        }
    }

    @ViewBuilder
    private var versionInfoContent: some View {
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
                UIPasteboard.general.string = "Enter Space \(appVersion) (\(buildNumber))"
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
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
                    UIPasteboard.general.string = "Rclone \(rcloneVersion)"
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred()
                    showCopiedFeedback(String(localized: "Rclone Version Copied!"))
                }
            }
        }

        if let feedback = copiedFeedback {
            Text(feedback)
                .font(.caption)
                .foregroundColor(.green)
                .frame(maxWidth: .infinity, alignment: .center)
                .transition(.opacity)
        }

        // Developer-mode-only controls: the version details above are always
        // available; these appear only while developer mode is active (5 rapid
        // taps on the Version Info header) and hide when it's disabled.
        // Debug logging is the opt-in for a full log: available to everyone,
        // since without it the log holds problems only, with names removed.
        Toggle("Debug Logging", isOn: $debugLogging)
        .onChange(of: debugLogging) { _, newValue in
            SharedData.debugModeEnabled = newValue
            // Restart the rclone RC server so RCLONE_LOG_LEVEL takes effect immediately
            NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)
        }
        .tint(.orange)

        Text("Writes everything the app does to its log, including the names of your files and folders. Leave it off to keep the log short and safe to share: only problems are recorded, with names removed.")
            .font(.caption)
            .foregroundColor(.secondary)

        if previewModeActive {

        // Disable developer mode button
        Label("Disable Developer Mode", systemImage: "xmark.circle")
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture {
                previewModeActive = false
                SharedData.previewModeEnabled = false
                // Propagate to every dev-gated surface (hidden storage rows,
                // hidden scheduled syncs, Home favorites/recently-played
                // filtering, web debug UI).
                NotificationCenter.default.post(name: .developerModeChanged, object: nil)
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
            }
        }
    }
}
/// A Toggle over a defaults-backed `SharedData` property. A plain
/// `Binding(get:set:)` onto such a property never invalidates the view, so the
/// switch did not move when tapped even though the setting changed. This keeps
/// a local `@State` mirror and writes through on change.
struct PersistedToggle: View {
    private let title: LocalizedStringKey
    private let write: (Bool) -> Void
    @State private var isOn: Bool

    init(_ title: LocalizedStringKey, get: () -> Bool, set: @escaping (Bool) -> Void) {
        self.title = title
        self.write = set
        _isOn = State(initialValue: get())
    }

    var body: some View {
        Toggle(title, isOn: $isOn)
            .onChange(of: isOn) { _, newValue in write(newValue) }
    }
}
#endif
