//
//  RemoteVersioningView.swift
//  Enter Space
//
//  Settings view for per-remote file versioning configuration
//

import SwiftUI

/// Target for opening Versioning Settings window on macOS
struct VersioningSettingsTarget: Hashable, Codable, Identifiable {
    let remoteName: String
    var id: String { remoteName }
}

// Date format presets for versioning (matches ScheduledSync)
enum VersioningDateFormatPreset: String, CaseIterable, Identifiable {
    case iso8601 = "yyyy-MM-dd_HH-mm-ss"
    case iso8601Compact = "yyyyMMdd-HHmmss"
    case localeShort = "locale_short"
    case localeMedium = "locale_medium"
    case dateOnly = "yyyy-MM-dd"
    case monthDayYear = "MM-dd-yyyy_HH-mm"
    case dayMonthYear = "dd-MM-yyyy_HH-mm"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .iso8601: return "ISO 8601 (2024-01-15_14-30-00)"
        case .iso8601Compact: return "Compact (20240115-143000)"
        case .localeShort: return "Locale Short"
        case .localeMedium: return "Locale Medium"
        case .dateOnly: return "Date Only (2024-01-15)"
        case .monthDayYear: return "US Format (01-15-2024_14-30)"
        case .dayMonthYear: return "EU Format (15-01-2024_14-30)"
        }
    }

    func formatString(locale: Locale = .current) -> String {
        switch self {
        case .localeShort:
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            return formatter.dateFormat
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .replacingOccurrences(of: " ", with: "_")
        case .localeMedium:
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.dateStyle = .medium
            formatter.timeStyle = .medium
            return formatter.dateFormat
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: ",", with: "")
        default:
            return rawValue
        }
    }

    static func from(formatString: String) -> VersioningDateFormatPreset? {
        for preset in allCases {
            if preset.rawValue == formatString {
                return preset
            }
        }
        let shortFormat = VersioningDateFormatPreset.localeShort.formatString()
        let mediumFormat = VersioningDateFormatPreset.localeMedium.formatString()
        if formatString == shortFormat {
            return .localeShort
        }
        if formatString == mediumFormat {
            return .localeMedium
        }
        return nil
    }
}

struct RemoteVersioningView: View {
    let remoteName: String

    @State private var config: RemoteVersioningConfig
    @State private var selectedDateFormatPreset: VersioningDateFormatPreset = .iso8601
    @State private var previewDate = Date()
    @Environment(\.dismiss) private var dismiss

    init(remoteName: String) {
        self.remoteName = remoteName
        let existingConfig = SharedData.versioningConfig(for: remoteName)
        _config = State(initialValue: existingConfig ?? RemoteVersioningConfig(remoteName: remoteName))
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            // Title bar
            HStack {
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Text("Versioning: \(remoteName)")
                    .font(.headline)
                Spacer()
                Button("Save") {
                    saveConfig()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    // Enable/Disable Toggle Section
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Enable File Versioning", isOn: $config.enabled)

                        Text("When enabled, previous versions of files are automatically saved when they are modified or deleted.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    if config.enabled {
                        Divider()

                        // Date Format Section
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Timestamp Format", systemImage: "calendar.badge.clock")
                                .font(.headline)

                            HStack {
                                Text("Date Format")
                                    .foregroundColor(.secondary)
                                Spacer()
                                Picker("", selection: $selectedDateFormatPreset) {
                                    ForEach(VersioningDateFormatPreset.allCases) { preset in
                                        Text(preset.displayName).tag(preset)
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                                .onChange(of: selectedDateFormatPreset) { _, newValue in
                                    config.dateFormat = newValue.formatString()
                                }
                            }

                            Text("Example: \(getDateFormatPreview())")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Divider()

                        // Size Limit Section
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Storage Limit", systemImage: "externaldrive")
                                .font(.headline)

                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: Binding(
                                    get: { config.sizeLimit ?? "" },
                                    set: { config.sizeLimit = $0.isEmpty ? nil : $0 }
                                ),
                                placeholder: "Unlimited"
                            )

                            Text("Maximum total size for all backup versions. Leave empty for unlimited.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Divider()

                        // Retention Section
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Retention", systemImage: "calendar")
                                .font(.headline)

                            RcloneValuePickerCompact(
                                type: .time,
                                value: Binding(
                                    get: { retentionDaysToRcloneValue(config.retentionDays) },
                                    set: { config.retentionDays = rcloneValueToRetentionDays($0) }
                                ),
                                placeholder: "Forever"
                            )

                            Text("Automatically delete versions older than this. Leave empty to keep all versions.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Divider()

                        // Root Limitation Warning
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text("Root folder versioning is not supported. Versioning only works for subfolders.")
                                .font(.callout)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 420, idealWidth: 450, minHeight: 200, idealHeight: 420)
        .onAppear {
            initializePreset()
        }
        #else
        NavigationStack {
            Form {
                // Enable/Disable Toggle
                Section {
                    Toggle("Enable File Versioning", isOn: $config.enabled)
                } header: {
                    Text("Versioning")
                } footer: {
                    Text("When enabled, previous versions of files are automatically saved when they are modified or deleted.")
                }

                if config.enabled {
                    // Date Format
                    Section {
                        Picker("Date Format", selection: $selectedDateFormatPreset) {
                            ForEach(VersioningDateFormatPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        .onChange(of: selectedDateFormatPreset) { _, newValue in
                            config.dateFormat = newValue.formatString()
                        }

                        Text("Example: \(getDateFormatPreview())")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } header: {
                        Text("Timestamp Format")
                    }

                    // Size Limit
                    Section {
                        RcloneValuePicker(
                            label: "",
                            type: .size,
                            value: Binding(
                                get: { config.sizeLimit ?? "" },
                                set: { config.sizeLimit = $0.isEmpty ? nil : $0 }
                            ),
                            placeholder: "10"
                        )
                    } header: {
                        Text("Storage Limits")
                    } footer: {
                        Text("Maximum total size for all backup versions. Leave empty for unlimited.")
                    }

                    // Retention
                    Section {
                        RcloneValuePickerCompact(
                            type: .time,
                            value: Binding(
                                get: { retentionDaysToRcloneValue(config.retentionDays) },
                                set: { config.retentionDays = rcloneValueToRetentionDays($0) }
                            ),
                            placeholder: "30"
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } header: {
                        Text("Retention")
                    } footer: {
                        Text("Automatically delete versions older than this. Leave empty to keep all versions.")
                    }

                    // Root Limitation Warning
                    Section {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.yellow)
                            Text("Root folder versioning is not supported")
                                .font(.callout)
                        }
                    } footer: {
                        Text("Versioning only works for subfolders, not the remote root.")
                    }
                }
            }
            .navigationTitle("Versioning: \(remoteName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveConfig()
                    }
                }
            }
            .onAppear {
                initializePreset()
            }
        }
        #endif
    }

    private func initializePreset() {
        if let preset = VersioningDateFormatPreset.from(formatString: config.dateFormat) {
            selectedDateFormatPreset = preset
        }
    }

    private func getDateFormatPreview() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = config.dateFormat
        return formatter.string(from: previewDate)
    }

    private func saveConfig() {
        let previous = SharedData.versioningConfig(for: remoteName)
        SharedData.setVersioningConfig(config)
        // If retention shrank or was newly set, run cleanup right now so the
        // user's new policy is enforced without waiting for the next backup.
        if shouldEnforceImmediately(previous: previous, current: config) {
            let toEnforce = config
            // Maintenance manager pulls in the rclone-side cleanup
            // pipeline; the FileProvider extension target doesn't link
            // it. Guarding here so the view still compiles for that
            // target even though this code path is host-app-only.
            #if !FILE_PROVIDER_EXTENSION
            Task.detached {
                await VersioningMaintenanceManager.shared.performMaintenanceForRemote(
                    remoteName: toEnforce.remoteName,
                    config: toEnforce
                )
            }
            #endif
        }
        dismiss()
    }

    private func shouldEnforceImmediately(previous: RemoteVersioningConfig?, current: RemoteVersioningConfig) -> Bool {
        guard current.enabled else { return false }
        guard let previous, previous.enabled else {
            // Newly enabled — run once so any pre-existing backups respect the policy
            return current.retentionDays != nil || current.sizeLimit != nil
        }
        // Retention days dropped or newly set
        switch (previous.retentionDays, current.retentionDays) {
        case (nil, let new?) where new > 0: return true
        case (let old?, let new?) where new > 0 && new < old: return true
        default: break
        }
        // Size limit shrank
        if let newLimit = current.sizeLimit, !newLimit.isEmpty {
            let newBytes = current.sizeLimitBytes ?? Int64.max
            let oldBytes = previous.sizeLimitBytes ?? Int64.max
            if newBytes < oldBytes { return true }
        }
        return false
    }

    /// Convert retention days to rclone time value (e.g., 30 -> "30d")
    private func retentionDaysToRcloneValue(_ days: Int?) -> String {
        guard let days = days, days > 0 else { return "" }
        return "\(days)d"
    }

    /// Convert rclone time value to retention days (e.g., "30d" -> 30, "4w" -> 28)
    private func rcloneValueToRetentionDays(_ value: String) -> Int? {
        guard !value.isEmpty,
              let parsed = RcloneParsedValue.parse(value, type: .time),
              let unit = parsed.timeUnit else { return nil }

        let num = parsed.numericValue
        switch unit {
        case .milliseconds: return max(1, Int(num / (24 * 60 * 60 * 1000)))
        case .seconds: return max(1, Int(num / (24 * 60 * 60)))
        case .minutes: return max(1, Int(num / (24 * 60)))
        case .hours: return max(1, Int(num / 24))
        case .days: return Int(num)
        case .weeks: return Int(num * 7)
        case .months: return Int(num * 30)
        case .years: return Int(num * 365)
        }
    }
}

// MARK: - Preview

#Preview {
    RemoteVersioningView(remoteName: "B2")
}

// MARK: - Remote Settings Integration

struct VersioningSettingsRow: View {
    let remoteName: String
    @State private var showingVersioningSheet = false

    var isEnabled: Bool {
        SharedData.isVersioningEnabled(for: remoteName)
    }

    var body: some View {
        Button {
            showingVersioningSheet = true
        } label: {
            HStack {
                Label("File Versioning", systemImage: "clock.arrow.circlepath")
                Spacer()
                if isEnabled {
                    Text("Enabled")
                        .foregroundColor(.green)
                } else {
                    Text("Disabled")
                        .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showingVersioningSheet) {
            RemoteVersioningView(remoteName: remoteName)
        }
    }
}
