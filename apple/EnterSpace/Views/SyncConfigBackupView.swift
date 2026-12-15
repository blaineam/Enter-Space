//
//  SyncConfigBackupView.swift
//  Enter Space
//
//  UI for backing up and restoring scheduled sync configurations
//

import SwiftUI

struct SyncConfigBackupView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var rcloneManager: RcloneManager

    @State private var selectedTab: BackupTab = .backup
    @State private var isProcessing = false
    @State private var statusMessage: String?
    @State private var showError = false
    @State private var errorMessage = ""

    // Backup location
    @State private var backupLocationType: LocationType = .local
    @State private var backupPath = ""
    @State private var backupRemoteName: String?
    @State private var backupVolumePath: String?

    // Restore location
    @State private var restoreLocationType: LocationType = .local
    @State private var restorePath = ""
    @State private var restoreRemoteName: String?
    @State private var restoreVolumePath: String?
    @State private var mergeStrategy: SyncConfigBackup.MergeStrategy = .skipExisting

    // Restore result
    @State private var restoreResult: SyncConfigBackup.ImportResult?
    @State private var showRestoreConfirmation = false

    // iCloud backups
    @State private var iCloudBackups: [SyncConfigBackup.ICloudBackupInfo] = []
    @State private var selectedICloudBackup: SyncConfigBackup.ICloudBackupInfo?
    @State private var showICloudRestoreConfirmation = false

    enum BackupTab {
        case backup
        case restore
        case icloud
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Action", selection: $selectedTab) {
                    Text("Backup").tag(BackupTab.backup)
                    Text("Restore").tag(BackupTab.restore)
                    Text("iCloud").tag(BackupTab.icloud)
                }
                .pickerStyle(.segmented)
                .padding(.vertical, 8)

                switch selectedTab {
                case .backup:
                    backupSection
                case .restore:
                    restoreSection
                case .icloud:
                    iCloudBackupsSection
                }

                if let status = statusMessage {
                    Section {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(status)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .frame(minWidth: 400, idealWidth: 450, maxWidth: 500)
            .frame(minHeight: 350)
            #endif
            .navigationTitle("Sync Config Backup")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    switch selectedTab {
                    case .backup:
                        Button("Backup") {
                            performBackup()
                        }
                        .disabled(!isBackupLocationValid || isProcessing)
                    case .restore:
                        Button("Restore") {
                            performRestore()
                        }
                        .disabled(!isRestoreLocationValid || isProcessing)
                    case .icloud:
                        EmptyView()
                    }
                }
            }
            .alert("Error", isPresented: $showError) {
                Button("OK") {}
            } message: {
                Text(errorMessage)
            }
            .alert("Restore Complete", isPresented: $showRestoreConfirmation) {
                Button("OK") {}
            } message: {
                if let result = restoreResult {
                    let source = result.sourceDeviceName.map { " from \($0)" } ?? ""
                    Text("Restored\(source), backup created \(result.backupDate.formatted()).\n\n\(result.summary)")
                }
            }
            .disabled(isProcessing)
            .overlay {
                if isProcessing {
                    ProgressView()
                        .scaleEffect(1.5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.ultraThinMaterial)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 450, maxWidth: 500)
        #endif
    }

    // MARK: - Backup Section

    private var backupSection: some View {
        Section {
            LocationPathPicker(
                label: "",
                locationType: $backupLocationType,
                path: $backupPath,
                remoteName: $backupRemoteName,
                volumePath: $backupVolumePath,
                remotes: rcloneManager.displayRemotes,
                volumes: []
            )
        } header: {
            Text("Backup Location")
        } footer: {
            Text("Select where to save the backup file (enter-space-sync-config.json)")
        }
    }

    // MARK: - Restore Section

    private var restoreSection: some View {
        Group {
            Section {
                LocationPathPicker(
                    label: "",
                    locationType: $restoreLocationType,
                    path: $restorePath,
                    remoteName: $restoreRemoteName,
                    volumePath: $restoreVolumePath,
                    remotes: rcloneManager.displayRemotes,
                    volumes: []
                )
            } header: {
                Text("Restore From")
            } footer: {
                Text("Select the folder containing enter-space-sync-config.json or the file directly")
            }

            Section {
                Picker("If sync already exists", selection: $mergeStrategy) {
                    Text("Skip it").tag(SyncConfigBackup.MergeStrategy.skipExisting)
                    Text("Replace it").tag(SyncConfigBackup.MergeStrategy.replaceExisting)
                    Text("Create copy").tag(SyncConfigBackup.MergeStrategy.createNew)
                }
            } header: {
                Text("Merge Strategy")
            } footer: {
                switch mergeStrategy {
                case .skipExisting:
                    Text("Existing syncs with matching IDs will not be changed")
                case .replaceExisting:
                    Text("Existing syncs will be overwritten with the backup version")
                case .createNew:
                    Text("A new copy will be created with \"(Restored)\" suffix")
                }
            }
        }
    }

    // MARK: - Validation

    private var isBackupLocationValid: Bool {
        switch backupLocationType {
        case .local:
            return !backupPath.isEmpty
        case .externalVolume:
            return backupVolumePath != nil && !backupPath.isEmpty
        case .remote:
            return backupRemoteName != nil // Path can be empty for root
        }
    }

    private var isRestoreLocationValid: Bool {
        switch restoreLocationType {
        case .local:
            return !restorePath.isEmpty
        case .externalVolume:
            return restoreVolumePath != nil && !restorePath.isEmpty
        case .remote:
            return restoreRemoteName != nil // Path can be empty for root
        }
    }

    // MARK: - Actions

    private func performBackup() {
        isProcessing = true
        statusMessage = nil

        Task {
            do {
                switch backupLocationType {
                case .local, .externalVolume:
                    let path = backupVolumePath ?? backupPath
                    try await SyncConfigBackup.shared.saveToLocal(path: path)
                case .remote:
                    guard let remote = backupRemoteName else { return }
                    try await SyncConfigBackup.shared.saveToRemote(remote: remote, path: backupPath)
                }

                await MainActor.run {
                    statusMessage = String(localized: "Backup saved successfully")
                    isProcessing = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showError = true
                    isProcessing = false
                }
            }
        }
    }

    // MARK: - iCloud Backups Section

    private var iCloudBackupsSection: some View {
        Group {
            Section {
                if iCloudBackups.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "icloud.slash")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text("No iCloud backups found")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text("Sync configs are automatically backed up to iCloud whenever they change.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                } else {
                    ForEach(iCloudBackups) { backup in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 4) {
                                    Image(systemName: backup.isCurrentDevice ? "iphone" : "desktopcomputer")
                                        .font(.caption)
                                    Text(backup.deviceName)
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    if backup.isCurrentDevice {
                                        Text("(This Device)")
                                            .font(.caption2)
                                            .foregroundColor(.blue)
                                    }
                                }
                                Text("\(backup.syncCount) sync\(backup.syncCount == 1 ? "" : "s") · \(backup.exportDate.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Restore") {
                                selectedICloudBackup = backup
                                showICloudRestoreConfirmation = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            } header: {
                Text("iCloud Backups")
            } footer: {
                Text("Each device maintains its own backup. Restoring from another device creates new copies of its sync configurations.")
            }

            Section {
                Picker("If sync already exists", selection: $mergeStrategy) {
                    Text("Skip it").tag(SyncConfigBackup.MergeStrategy.skipExisting)
                    Text("Replace it").tag(SyncConfigBackup.MergeStrategy.replaceExisting)
                    Text("Create copy").tag(SyncConfigBackup.MergeStrategy.createNew)
                }
            } header: {
                Text("Merge Strategy")
            }
        }
        .onAppear {
            iCloudBackups = SyncConfigBackup.shared.listICloudBackups()
        }
        .alert("Restore from iCloud Backup?", isPresented: $showICloudRestoreConfirmation) {
            Button("Restore") {
                performICloudRestore()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let backup = selectedICloudBackup {
                Text("Restore \(backup.syncCount) sync configuration\(backup.syncCount == 1 ? "" : "s") from \(backup.deviceName)?")
            }
        }
    }

    // MARK: - Actions

    private func performICloudRestore() {
        guard let backup = selectedICloudBackup else { return }
        isProcessing = true
        statusMessage = nil

        do {
            let result = try SyncConfigBackup.shared.restoreFromICloudBackup(backup, mergeStrategy: mergeStrategy)
            restoreResult = result
            showRestoreConfirmation = true
            isProcessing = false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
            isProcessing = false
        }
    }

    private func performRestore() {
        isProcessing = true
        statusMessage = nil

        Task {
            do {
                let data: Data

                switch restoreLocationType {
                case .local, .externalVolume:
                    let path = restoreVolumePath ?? restorePath
                    data = try SyncConfigBackup.shared.loadFromLocal(path: path)
                case .remote:
                    guard let remote = restoreRemoteName else { return }
                    data = try await SyncConfigBackup.shared.loadFromRemote(remote: remote, path: restorePath)
                }

                let result = try await MainActor.run {
                    try SyncConfigBackup.shared.importSyncs(from: data, mergeStrategy: mergeStrategy)
                }

                await MainActor.run {
                    restoreResult = result
                    showRestoreConfirmation = true
                    isProcessing = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    showError = true
                    isProcessing = false
                }
            }
        }
    }
}

#Preview {
    SyncConfigBackupView()
        .environmentObject(RcloneManager())
}
