//
//  AddScheduledSyncView.swift
//  Enter Space
//
//  View for adding new scheduled syncs
//

import SwiftUI
import UniformTypeIdentifiers
import Photos
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct AddScheduledSyncView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var syncManager = ScheduledSyncManager.shared
    @EnvironmentObject var rcloneManager: RcloneManager
    #if os(macOS)
    @StateObject private var volumeManager = VolumeManager.shared
    #endif

    let editingSync: ScheduledSync?

    @State private var name = ""
    @State private var sourcePath = ""
    @State private var sourceRemote: String?
    /// `sourcePath` names one file. Set by the picker from what was actually
    /// chosen, and editable — a remote path typed by hand has no filesystem to
    /// ask, and someone re-pointing an existing job needs to be able to say so.
    @State private var sourceIsFile = false
    /// "Save as" for a single-file sync. Empty means "keep the source's name",
    /// which is what the field's placeholder shows.
    @State private var singleFileDestinationName = ""
    @State private var sourceVolume: String? // Path to external volume (e.g., "/Volumes/Ark")
    @State private var destinationPath = ""
    @State private var destinationRemote: String?
    @State private var destinationVolume: String? // Path to external volume
    @State private var syncType: ScheduledSync.SyncType = .sync
    @State private var triggers: [SyncTrigger] = []
    @State private var notifyOnSuccess = true
    @State private var notifyOnFailure = true
    @State private var filters: [SyncFilter] = []
    @State private var defaultFilterAction: DefaultFilterAction? = nil

    // Age and size filters (single value per type - cannot have multiples)
    @State private var maxAge: String = ""
    @State private var minAge: String = ""
    @State private var maxSize: String = ""
    @State private var minSize: String = ""

    // Incremental backup options
    @State private var applyDefaultExcludes: Bool = true
    @State private var skipSparseFiles: Bool = true
    /// nil = follow the destination rule; see `ScheduledSync.autoVerifyEnabled`.
    @State private var autoVerifyRestores: Bool? = nil

    /// What the toggle shows when the user has not chosen explicitly.
    ///
    /// Mirrors `ScheduledSync.autoVerifyEnabled`'s rule against the destination
    /// being edited RIGHT NOW, so switching the destination from a remote to an
    /// external drive flips the default under the user before they save.
    private var defaultAutoVerify: Bool {
        let external = (destinationRemote == nil || destinationRemote?.isEmpty == true)
            && destinationPath.hasPrefix("/Volumes/")
        return !external
    }
    @State private var showDefaultExcludes: Bool = false
    /// Non-nil while the destination-cleanup sheet is up. Holds the SAVED sync it acts on.
    @State private var cleanupSync: ScheduledSync?
    @State private var backupDirEnabled: Bool = false
    @State private var backupDirPath: String = "previous-versions"
    @State private var backupDirUseDateSuffix: Bool = true
    @State private var backupDirSizeLimit: String = ""
    @State private var backupDirDateFormat: String = "yyyy-MM-dd_HH-mm-ss"
    @State private var backupDirRetentionDays: String = ""
    @State private var backupDirRetentionPeriod: String = "" // RcloneValuePicker format (e.g., "30d")

    // Delete guard (BackupDeleteGuard). Two knobs only — on/off and the
    // threshold — because a guard with a settings screen is a guard people
    // misconfigure. Everything else stays at BackupDeleteGuardPolicy.default.
    @StateObject private var ackGate = DestructiveTaskGate()
    @State private var deleteGuardEnabled: Bool = true
    @State private var deleteGuardPercent: Int = 25
    // Backup dir browser states now handled by LocationPathPicker
    @State private var formOpenedDate: Date = Date()

    // BiSync-specific options
    @State private var bisyncMaxDelete: String = ""
    @State private var bisyncCheckSync: Bool = true
    @State private var bisyncResilient: Bool = false
    @State private var bisyncBackupDir1Enabled: Bool = false
    @State private var bisyncBackupDir1Path: String = ""
    @State private var bisyncBackupDir1SizeLimit: String = ""
    @State private var bisyncBackupDir1RetentionPeriod: String = ""
    @State private var bisyncBackupDir2Enabled: Bool = false
    @State private var bisyncBackupDir2Path: String = ""
    @State private var bisyncBackupDir2SizeLimit: String = ""
    @State private var bisyncBackupDir2RetentionPeriod: String = ""
    // BiSync backup dir browser states now handled by LocationPathPicker

    // Photos Backup options
    @State private var photosIncludePhotos: Bool = true
    @State private var photosIncludeVideos: Bool = true
    @State private var photosBackupOriginals: Bool = true
    @State private var photosBackupEdited: Bool = true
    @State private var photosExportMetadata: Bool = true
    @State private var photosSkipSizeCheck: Bool = true  // Default to true for better reliability
    @State private var photosSyncDeletions: Bool = false  // Default to false for safety

    @State private var photosAuthorizationStatus: PHAuthorizationStatus = .notDetermined

    // File change trigger debounce duration (RcloneValuePicker format, e.g. "5m")
    @State private var fileChangeDebounce: String = "5m"

    // Performance / behavior tuning (rclone)
    @State private var useFastList: Bool = false
    @State private var deleteExcluded: Bool = false
    @State private var useSizeOnly: Bool = false
    @State private var modifyWindow: String = "1s"
    @State private var ignoreChecksum: Bool = false
    @State private var createEmptyDirs: Bool = false

    // Rate-limit tuning (rclone) — for backends like pCloud with dynamic limits.
    // Stored as strings for the text fields; parsed to Int on save ("" / non-numeric = 0).
    @State private var tpsLimit: String = ""
    @State private var lowLevelRetries: String = ""
    @State private var rateLimitAbortStrikes: String = "8"

    // Source-walk safety / link behaviour
    @State private var oneFileSystem: Bool = false
    @State private var linksMode: ScheduledSync.LinksMode = .rcloneDefault
    @State private var honorExcludeFromBackupAttr: Bool = false
    @State private var followExternalSymlinks: Bool = false
    @State private var evictMaterializedICloudFiles: Bool = false

    // Remote capability advisor — detects crypt/pCloud/precision issues and surfaces recommendations
    @StateObject private var advisor = SyncRemoteAdvisor()

    // Date format presets
    enum DateFormatPreset: String, CaseIterable, Identifiable {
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
            case .iso8601: return "ISO 8601 (2024-12-27_14-30-00)"
            case .iso8601Compact: return "Compact (20241227-143000)"
            case .localeShort: return "Locale Short"
            case .localeMedium: return "Locale Medium"
            case .dateOnly: return "Date Only (2024-12-27)"
            case .monthDayYear: return "US Style (12-27-2024_14-30)"
            case .dayMonthYear: return "EU Style (27-12-2024_14-30)"
            }
        }

        func formatString(for locale: Locale = .current) -> String {
            switch self {
            case .localeShort:
                let formatter = DateFormatter()
                formatter.locale = locale
                formatter.dateStyle = .short
                formatter.timeStyle = .short
                // Convert to safe filename format (replace / and : with -)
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

        static func from(formatString: String) -> DateFormatPreset? {
            // Check exact matches first
            for preset in allCases {
                if preset.rawValue == formatString {
                    return preset
                }
            }
            // Check locale formats
            let shortFormat = DateFormatPreset.localeShort.formatString()
            let mediumFormat = DateFormatPreset.localeMedium.formatString()
            if formatString == shortFormat {
                return .localeShort
            }
            if formatString == mediumFormat {
                return .localeMedium
            }
            return nil
        }
    }

    @State private var selectedDateFormatPreset: DateFormatPreset = .iso8601

    // Source/destination browser states now handled by LocationPathPicker
    @State private var showingTriggerPicker = false
    @State private var editingTriggerIndex: Int? = nil
    @State private var showingFilePicker: FilePickerType? = nil
    @State private var activeFilePickerType: FilePickerType? = nil
    // Filter picker state now handled by LocationPathPicker
    @State private var hasInitialized = false
    @State private var sourceBookmarkData: Data? = nil
    @State private var destinationBookmarkData: Data? = nil
    @State private var previousSourceRemote: String? = nil
    @State private var previousDestinationRemote: String? = nil
    #if os(iOS)
    @State private var showingBookmarkWarning = false
    @State private var bookmarkWarningMessage = ""
    #endif

    enum LocationType: Hashable {
        case local
        case externalVolume(path: String)
        case remote(name: String)
    }

    enum FilePickerType: Identifiable, Equatable {
        case source
        case destination
        case remoteSource(remote: String)

        var id: String {
            switch self {
            case .source: return "source"
            case .destination: return "destination"
            case .remoteSource(let remote): return "remoteSource-\(remote)"
            }
        }

        static func == (lhs: FilePickerType, rhs: FilePickerType) -> Bool {
            return lhs.id == rhs.id
        }
    }

    // Computed property to get current source location type (internal enum)
    private var sourceLocationType: LocationType {
        if let remote = sourceRemote {
            return .remote(name: remote)
        } else if let volume = sourceVolume {
            return .externalVolume(path: volume)
        } else {
            return .local
        }
    }

    // Computed property to get current destination location type (internal enum)
    private var destinationLocationType: LocationType {
        if let remote = destinationRemote {
            return .remote(name: remote)
        } else if let volume = destinationVolume {
            return .externalVolume(path: volume)
        } else {
            return .local
        }
    }

    // Converted to global LocationType for LocationPathPicker
    private var sourceLocationTypeConverted: LocationPathPicker.LocationTypeAlias {
        if let remote = sourceRemote {
            return .remote(name: remote)
        } else if let volume = sourceVolume {
            return .externalVolume(path: volume)
        } else {
            return .local
        }
    }

    private var destinationLocationTypeConverted: LocationPathPicker.LocationTypeAlias {
        if let remote = destinationRemote {
            return .remote(name: remote)
        } else if let volume = destinationVolume {
            return .externalVolume(path: volume)
        } else {
            return .local
        }
    }

    // Setters for LocationPathPicker bindings
    private func setSourceLocationFromPicker(_ location: LocationPathPicker.LocationTypeAlias) {
        switch location {
        case .local:
            sourceRemote = nil
            sourceVolume = nil
        case .externalVolume(let path):
            sourceRemote = nil
            sourceVolume = path
        case .remote(let name):
            sourceRemote = name
            sourceVolume = nil
        }
    }

    private func setDestinationLocationFromPicker(_ location: LocationPathPicker.LocationTypeAlias) {
        switch location {
        case .local:
            destinationRemote = nil
            destinationVolume = nil
        case .externalVolume(let path):
            destinationRemote = nil
            destinationVolume = path
        case .remote(let name):
            destinationRemote = name
            destinationVolume = nil
        }
    }

    // Bookmark handlers for LocationPathPicker
    private func handleSourceBookmark(url: URL, isDirectory: Bool) {
        #if os(iOS)
        createIOSBookmark(from: url, isSource: true)
        #else
        createBookmarkForPath(url.path, isSource: true)
        #endif
    }

    private func handleDestinationBookmark(url: URL, isDirectory: Bool) {
        #if os(iOS)
        createIOSBookmark(from: url, isSource: false)
        #else
        createBookmarkForPath(url.path, isSource: false)
        #endif
    }

    #if os(iOS)
    /// Creates a security-scoped bookmark on iOS from the original URL returned by UIDocumentPickerViewController.
    /// Must be called while the picker-granted security scope is still valid (i.e. synchronously in the callback).
    private func createIOSBookmark(from url: URL, isSource: Bool) {
        print("📚 iOS: Creating bookmark for \(isSource ? "source" : "destination"): \(url.path)")

        // Start security-scoped access so we can create a persistent bookmark.
        // For iCloud/ubiquity paths this may return false (app already has access), but
        // bookmarkData() still works because the URL came directly from the document picker.
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            // On iOS, empty options produce a security-scoped bookmark automatically when
            // the source URL is a picker-granted security-scoped URL.
            let bookmarkData = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            print("📚 iOS: Created bookmark data of size: \(bookmarkData.count) bytes")

            if isSource {
                sourceBookmarkData = bookmarkData
            } else {
                destinationBookmarkData = bookmarkData
            }
            print("✅ iOS: Bookmark saved for \(isSource ? "source" : "destination"): \(url.path)")
        } catch {
            print("❌ iOS: Failed to create bookmark: \(error.localizedDescription)")
        }
    }
    #endif

    // Helper to set source location
    private func setSourceLocation(_ location: LocationType) {
        switch location {
        case .local:
            sourceRemote = nil
            sourceVolume = nil
        case .externalVolume(let path):
            sourceRemote = nil
            sourceVolume = path
        case .remote(let name):
            sourceRemote = name
            sourceVolume = nil
        }
    }

    // Helper to set destination location
    private func setDestinationLocation(_ location: LocationType) {
        switch location {
        case .local:
            destinationRemote = nil
            destinationVolume = nil
        case .externalVolume(let path):
            destinationRemote = nil
            destinationVolume = path
        case .remote(let name):
            destinationRemote = name
            destinationVolume = nil
        }
    }

    // Binding helpers for Pickers
    private func makeSourceLocationBinding() -> Binding<LocationType> {
        return Binding(
            get: { self.sourceLocationType },
            set: { newValue in
                self.setSourceLocation(newValue)
                self.sourcePath = ""
                self.sourceBookmarkData = nil
            }
        )
    }

    private func makeDestinationLocationBinding() -> Binding<LocationType> {
        return Binding(
            get: { self.destinationLocationType },
            set: { newValue in
                let oldLocationType = self.destinationLocationType
                self.setDestinationLocation(newValue)
                self.destinationPath = ""
                self.destinationBookmarkData = nil
                // Reset backup directory when destination location type changes
                if oldLocationType != newValue {
                    self.backupDirPath = "previous-versions"
                    print("📝 Destination location type changed - resetting backup dir to default")
                }
            }
        )
    }

    // MARK: - Form Sections (broken up for compiler performance)

    @ViewBuilder
    private var syncDetailsSection: some View {
        Section {
            TextField("Name", text: $name)
                .textContentType(.name)

            Picker("Sync Type", selection: $syncType) {
                ForEach(ScheduledSync.SyncType.allCases, id: \.self) { type in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(type.rawValue)
                        Text(type.description)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .tag(type)
                }
            }
        } header: {
            Text("Sync Details")
        }
    }

    @ViewBuilder
    private var sourceSection: some View {
        Section {
            LocationPathPicker(
                label: "",
                locationType: Binding(
                    get: { self.sourceLocationTypeConverted },
                    set: { newValue in
                        self.setSourceLocationFromPicker(newValue)
                        self.sourcePath = ""
                        self.sourceIsFile = false
                        self.singleFileDestinationName = ""
                        self.sourceBookmarkData = nil
                    }
                ),
                path: $sourcePath,
                remoteName: $sourceRemote,
                volumePath: $sourceVolume,
                remotes: rcloneManager.displayRemotes,
                volumes: {
                    #if os(macOS)
                    return volumeManager.externalVolumes
                    #else
                    return []
                    #endif
                }(),
                showLocationPicker: true,
                allowsFiles: supportsSingleFileSource,
                onBookmarkCreated: { url, isDirectory in
                    handleSourceBookmark(url: url, isDirectory: isDirectory)
                },
                onPathPicked: { _, isDirectory in
                    sourceIsFile = supportsSingleFileSource && !isDirectory
                }
            )

            if supportsSingleFileSource {
                Toggle(isOn: $sourceIsFile) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Source is a single file")
                        Text(sourceIsFile
                             ? "Runs rclone \(syncType == .move ? "moveto" : "copyto") on this one file. No folder is listed and filters don't apply."
                             : "Treat the source as a folder and copy its contents.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text(syncType == .bisync ? "Path 1" : "Source")
        }
    }

    /// What actually gets stored for "Save as".
    ///
    /// nil whenever the sync isn't a single-file job or the field is empty, so
    /// turning the toggle off can't leave a rename behind on a folder sync that
    /// would reappear if it were switched back on.
    private var composedSingleFileDestinationName: String? {
        guard supportsSingleFileSource, sourceIsFile else { return nil }
        return ScheduledSync.sanitizedFileName(singleFileDestinationName)
    }

    /// Only a one-way copy or move can name a single file.
    ///
    /// Sync and BiSync are directory MIRRORS — "sync one file" would mean
    /// "delete everything else at the destination", which is not what anyone
    /// ticking a box called "single file" is asking for. Photos Backup has no
    /// filesystem source at all.
    private var supportsSingleFileSource: Bool {
        syncType == .copy || syncType == .move
    }

    @ViewBuilder
    private var destinationSection: some View {
        Section {
            LocationPathPicker(
                label: "",
                locationType: Binding(
                    get: { self.destinationLocationTypeConverted },
                    set: { newValue in
                        let oldLocationType = self.destinationLocationTypeConverted
                        self.setDestinationLocationFromPicker(newValue)
                        self.destinationPath = ""
                        self.destinationBookmarkData = nil
                        // Reset backup directory when destination location type changes
                        if oldLocationType != newValue {
                            self.backupDirPath = "previous-versions"
                        }
                    }
                ),
                path: $destinationPath,
                remoteName: $destinationRemote,
                volumePath: $destinationVolume,
                remotes: rcloneManager.remotes,
                volumes: {
                    #if os(macOS)
                    return volumeManager.externalVolumes
                    #else
                    return []
                    #endif
                }(),
                showLocationPicker: true,
                onBookmarkCreated: { url, isDirectory in
                    handleDestinationBookmark(url: url, isDirectory: isDirectory)
                }
            )

            // "Save as", not a destination FILE picker. The destination stays a
            // folder because that is what the security-scoped bookmark grants
            // and what the pre-flight write probe checks — and an open panel
            // could only ever point at a file that already exists, which is the
            // opposite of the usual case here.
            if supportsSingleFileSource && sourceIsFile {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Save as")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    #if os(iOS)
                    TextField("", text: $singleFileDestinationName,
                              prompt: Text(sourceFileNamePlaceholder).foregroundColor(.secondary))
                        .textFieldStyle(CapsuleInputStyle())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    #else
                    TextField(sourceFileNamePlaceholder, text: $singleFileDestinationName)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                    #endif
                    if singleFileDestinationName.contains("/") {
                        Text("A name, not a path — remove the “/”.")
                            .font(.caption)
                            .foregroundColor(.red)
                    } else {
                        Text("Leave empty to keep the source file's name.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.top, 4)
            }
        } header: {
            Text(syncType == .bisync ? "Path 2" : "Destination")
        }
    }

    /// The source file's own name, shown as the "Save as" placeholder so the
    /// default is visible rather than implied.
    private var sourceFileNamePlaceholder: String {
        let name = ScheduledSync.splitParent(sourcePath).name
        return name.isEmpty ? String(localized: "File name") : name
    }

    @ViewBuilder
    private var bisyncIncrementalBackupsSection: some View {
        Section {
            // Path 1 Backup
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Enable for Path 1", isOn: $bisyncBackupDir1Enabled)

                if bisyncBackupDir1Enabled {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Path 1 Backup Directory")
                            .font(.subheadline)
                            .fontWeight(.medium)

                        LocationPathPicker(
                            label: "",
                            locationType: .constant(sourceLocationTypeConverted),
                            path: $bisyncBackupDir1Path,
                            remoteName: .constant(sourceRemote),
                            volumePath: .constant(sourceVolume),
                            remotes: [],
                            volumes: [],
                            showLocationPicker: false
                        )

                        if bisyncBackupDir1Path.isEmpty {
                            Text("Path on same location as Path 1 but outside Path 1 directory")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Size limit for Path 1
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "externaldrive.fill")
                            .foregroundColor(.purple)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Size Limit")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: $bisyncBackupDir1SizeLimit,
                                placeholder: "10"
                            )
                        }
                    }

                    // Retention period for Path 1
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "calendar")
                            .foregroundColor(.orange)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Retention Period")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .time,
                                value: $bisyncBackupDir1RetentionPeriod,
                                placeholder: "30"
                            )
                        }
                    }
                }
            }
            .padding(.vertical, 4)

            // Path 2 Backup
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Enable for Path 2", isOn: $bisyncBackupDir2Enabled)

                if bisyncBackupDir2Enabled {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Path 2 Backup Directory")
                            .font(.subheadline)
                            .fontWeight(.medium)

                        LocationPathPicker(
                            label: "",
                            locationType: .constant(destinationLocationTypeConverted),
                            path: $bisyncBackupDir2Path,
                            remoteName: .constant(destinationRemote),
                            volumePath: .constant(destinationVolume),
                            remotes: [],
                            volumes: [],
                            showLocationPicker: false
                        )

                        if bisyncBackupDir2Path.isEmpty {
                            Text("Path on same location as Path 2 but outside Path 2 directory")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Size limit for Path 2
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "externaldrive.fill")
                            .foregroundColor(.purple)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Size Limit")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: $bisyncBackupDir2SizeLimit,
                                placeholder: "10"
                            )
                        }
                    }

                    // Retention period for Path 2
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "calendar")
                            .foregroundColor(.orange)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Retention Period")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .time,
                                value: $bisyncBackupDir2RetentionPeriod,
                                placeholder: "30"
                            )
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Incremental Backups")
        } footer: {
            Text("When enabled, files that would be overwritten or deleted during sync are saved to backup directories, allowing you to restore previous versions.")
        }
    }

    // MARK: - Delete guard

    /// Thresholds offered in the UI. Deliberately coarse: the value only has to
    /// separate "normal churn" from "the source came back empty", and a free
    /// text field invites someone to type 1 and then wonder why their backups
    /// stopped running.
    private static let deleteGuardPercentOptions = [10, 25, 50, 75]

    /// The policy the form will save. Off maps to the fully-disarmed policy so
    /// an opted-out sync behaves exactly like a pre-guard build.
    private var composedDeleteGuardPolicy: BackupDeleteGuardPolicy {
        guard deleteGuardEnabled else { return .disabled }
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeleteFraction = Double(deleteGuardPercent) / 100.0
        return policy
    }

    @ViewBuilder
    private var deleteGuardSection: some View {
        Section {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Stop Runs That Delete Too Much", isOn: $deleteGuardEnabled)

                    if deleteGuardEnabled {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Deletion Limit", selection: $deleteGuardPercent) {
                                ForEach(Self.deleteGuardPercentOptions, id: \.self) { percent in
                                    Text("\(percent)% of destination").tag(percent)
                                }
                            }
                            Text("A run that would remove more than this share of what's at the destination stops instead, and tells you why. The check is skipped for small destinations, where a big percentage means nothing.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        Label("This sync will mirror deletions with no limit.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                .padding(.vertical, 4)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: deleteGuardEnabled ? "shield.lefthalf.filled" : "shield.slash")
                        .foregroundColor(deleteGuardEnabled ? .green : .orange)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Delete Guard")
                        Text(deleteGuardEnabled ? "On — stops at \(deleteGuardPercent)%" : "Off")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } footer: {
            Text("Sync mirrors the source, so a source that reads as empty — an unplugged drive, an expired folder permission, an entirely offloaded iCloud folder — would otherwise delete everything at the destination. This stops the run before that happens.")
        }
    }

    @ViewBuilder
    private var regularIncrementalBackupsSection: some View {
        Section {
            Toggle("Enable Incremental Backups", isOn: $backupDirEnabled)

            if backupDirEnabled {
                VStack(alignment: .leading, spacing: 12) {
                    // Backup directory path - uses destination's location type (locked/hidden)
                    LocationPathPicker(
                        label: "",
                        locationType: .constant(destinationLocationTypeConverted),
                        path: $backupDirPath,
                        remoteName: .constant(destinationRemote),
                        volumePath: .constant(destinationVolume),
                        remotes: [],
                        volumes: [],
                        showLocationPicker: false
                    )

                    // Validate backup path is not within destination
                    if !backupDirPath.isEmpty {
                        let normalizedDestPath = destinationPath.hasSuffix("/") ? String(destinationPath.dropLast()) : destinationPath
                        let normalizedBackupPath = backupDirPath.hasSuffix("/") ? String(backupDirPath.dropLast()) : backupDirPath
                        let isWithinDestination = normalizedBackupPath.hasPrefix(normalizedDestPath + "/") || normalizedBackupPath == normalizedDestPath

                        if isWithinDestination {
                            Label("Backup path cannot be within the destination path", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                    } else {
                        Text("Path on same remote/filesystem but outside destination")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    // Date suffix toggle
                    Toggle("Append Date/Time to Path", isOn: $backupDirUseDateSuffix)

                    if backupDirUseDateSuffix {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Date Format", selection: $selectedDateFormatPreset) {
                                ForEach(DateFormatPreset.allCases) { preset in
                                    Text(preset.displayName).tag(preset)
                                }
                            }
                            .onChange(of: selectedDateFormatPreset) { _, newValue in
                                backupDirDateFormat = newValue.formatString()
                            }

                            // Live preview with form opened date
                            let previewPath = backupDirPath.isEmpty ? ".backups" : backupDirPath
                            Text("Example: \(previewPath)/\(getDateFormatPreview())")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.top, 4)
                        }
                    }

                    // Size limit
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "externaldrive.fill")
                            .foregroundColor(.purple)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Size Limit")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: $backupDirSizeLimit,
                                placeholder: "10"
                            )
                            Text("Oldest backups deleted to stay within limit")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Retention period
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "calendar")
                            .foregroundColor(.orange)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Retention Period")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            RcloneValuePicker(
                                label: "",
                                type: .time,
                                value: $backupDirRetentionPeriod,
                                placeholder: "30"
                            )
                            Text("Delete backups older than this period")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Incremental Backups")
        } footer: {
            if backupDirEnabled {
                Text("When enabled, files that would be overwritten or deleted during sync are saved to the backup directory, allowing you to restore previous versions.")
            }
        }
    }

    // MARK: - Performance section

    /// True when current settings don't satisfy all advisor recommendations.
    private var hasSuboptimalSettings: Bool {
        !advisor.recommendation.isOptimal(
            modifyWindow: modifyWindow,
            useSizeOnly: useSizeOnly,
            ignoreChecksum: ignoreChecksum
        ) && advisor.recommendation.hasRecommendations
    }

    /// True when the advisor has confirmed the two crypts use different
    /// plaintext passwords (deobscured via `RcloneObscure`). Drives the
    /// red key-slash escalation in the Performance header / footer.
    private var hasDifferentKeyWarning: Bool {
        advisor.recommendation.warnings.contains { $0.category == .cryptToCryptDifferentKey }
    }

    @ViewBuilder
    private var performanceSection: some View {
        // Recommendations panel — only shown when the advisor has found issues
        if advisor.isLoading {
            Section {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("Checking remote capabilities…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("Performance")
            }
        } else if !advisor.recommendation.warnings.isEmpty {
            Section {
                ForEach(advisor.recommendation.warnings) { warning in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: warning.iconName)
                            .foregroundColor(warningColor(warning.iconColor))
                            .font(.body)
                            .frame(width: 20)
                        Text(warning.message)
                            .font(.caption)
                            .foregroundColor(.primary)
                    }
                    .padding(.vertical, 2)
                }

                if hasSuboptimalSettings {
                    Button {
                        applyRecommendedSettings()
                    } label: {
                        Label("Apply Recommended Settings", systemImage: "wand.and.stars")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .padding(.top, 4)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("Settings are optimized for these remotes.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                HStack {
                    Text("Performance")
                    Spacer()
                    // Escalate the header badge to a red key-slash when
                    // we've confirmed the two crypts use *different*
                    // passwords — that's a config concern worth surfacing
                    // before the sync runs, separately from the generic
                    // "settings are suboptimal" triangle.
                    if hasDifferentKeyWarning {
                        Image(systemName: "key.slash")
                            .foregroundColor(.red)
                            .font(.caption)
                    } else if hasSuboptimalSettings {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                    }
                }
            } footer: {
                if hasDifferentKeyWarning {
                    Text("These two crypts use different encryption passwords. Rclone can still sync them (decrypting and re-encrypting through this device), but if you expected them to share a key, double-check the configuration.")
                        .font(.caption)
                } else if hasSuboptimalSettings {
                    Text("Current settings may cause unnecessary bandwidth usage. Tap \"Apply Recommended Settings\" to use the optimal configuration for these remotes.")
                        .font(.caption)
                }
            }
        }

        // Crypt-to-crypt encrypted blob optimization offer. This section
        // now only renders when the deobscured plaintext passwords on both
        // crypts match — the earlier obscured-ciphertext check was
        // unreliable and led to broken syncs of mismatched-password crypts.
        if advisor.recommendation.encryptedBlobSyncAvailable {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Same encryption key detected", systemImage: "checkmark.seal.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.green)
                    Text("Both remotes' passwords decrypt to the same plaintext (verified via rclone Reveal), so the underlying encrypted blobs are interchangeable. Syncing the underlying remotes directly skips decrypt and re-encrypt entirely — files transfer as opaque chunks without touching their content on this device.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Button {
                    applyEncryptedBlobSync()
                } label: {
                    Label(
                        "Switch to Encrypted Blob Sync",
                        systemImage: "externaldrive.connected.to.line.below"
                    )
                }
                .buttonStyle(.bordered)
            } header: {
                Text("Encrypted Blob Optimization")
            } footer: {
                if let src = advisor.recommendation.blobSourceRemote,
                   let dst = advisor.recommendation.blobDestRemote {
                    Text("Would sync: \(src):\(advisor.recommendation.blobSourcePath ?? "") → \(dst):\(advisor.recommendation.blobDestPath ?? "")")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }

        // Settings controls
        Section {
            // Modify Window
            VStack(alignment: .leading, spacing: 6) {
                Picker("Modify Window", selection: $modifyWindow) {
                    Text("Off").tag("")
                    Text("1 second — pCloud, Dropbox, Box, FTP").tag("1s")
                    Text("2 seconds").tag("2s")
                    if !["", "1s", "2s"].contains(modifyWindow) {
                        Text(modifyWindow).tag(modifyWindow)
                    }
                }
                Text("--modify-window: treat modtime differences smaller than this value as equal. Set to 1s for remotes that store times at second-level precision to prevent re-transferring unchanged files.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if modifyWindow.isEmpty && !advisor.recommendation.modifyWindow.isEmpty {
                    suboptimalNote("Recommended: \(advisor.recommendation.modifyWindow)")
                }
            }

            // Size Only
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Size Only Comparison", isOn: $useSizeOnly)
                Text("--size-only: compare files by size only, skipping modtime and checksum. Useful for crypt-to-crypt syncs and remotes with unreliable modification times.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !useSizeOnly && advisor.recommendation.useSizeOnly {
                    suboptimalNote("Recommended: enabled for crypt-to-crypt syncs.")
                }
            }

            // Ignore Checksum
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Ignore Checksum", isOn: $ignoreChecksum)
                Text("--ignore-checksum: skip hash verification when comparing files. Recommended for pCloud and other remotes where hash lookups are expensive per-file API calls.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !ignoreChecksum && advisor.recommendation.ignoreChecksum {
                    suboptimalNote("Recommended: this remote requires per-file API calls for hash checks.")
                }
            }

            // Empty directories
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Keep Empty Folders", isOn: $createEmptyDirs)
                Text("--create-empty-src-dirs: also create folders that contain no files at the destination. Off by default; rclone skips empty folders otherwise.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Rate-limit tuning (pCloud and other backends with dynamic limits)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("TPS Limit")
                    Spacer()
                    TextField("0", text: $tpsLimit)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .textFieldStyle(.roundedBorder)
                }
                Text("--tpslimit: cap requests per second so a backend with a dynamic rate limit (e.g. pCloud) doesn't start rejecting them. 0 = unlimited.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Low-Level Retries")
                    Spacer()
                    TextField("10", text: $lowLevelRetries)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .textFieldStyle(.roundedBorder)
                }
                Text("--low-level-retries: how many times rclone retries a rate-limited chunk before it counts as an error. Higher rides out brief limits. 0 = rclone default (10).")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Abort After (rate-limit strikes)")
                    Spacer()
                    TextField("8", text: $rateLimitAbortStrikes)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .textFieldStyle(.roundedBorder)
                }
                Text("If the destination keeps rate-limiting for this many checks in a row (~20s each), the sync aborts with a message instead of hammering forever. 0 = never auto-abort.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Fast List
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Use Fast List", isOn: $useFastList)
                Text("--fast-list: list whole directory tree at once. Faster on remotes that support it (S3, B2, GCS); uses more memory.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Delete Excluded
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Delete Excluded", isOn: $deleteExcluded)
                Text("--delete-excluded: also delete files at the destination that match exclude filters. Use with caution.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Advanced")
        }

        // ── Source-walk safety / link behaviour ──
        // These flags decide what rclone does at the source walk before any transfer
        // happens. Default Home Backup template flips them all on; for other sync
        // shapes the safer defaults are .rcloneDefault / off so existing syncs are
        // byte-identical to their pre-update behaviour.
        Section {
            // One File System — single biggest safety net
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Don't Cross Mount Boundaries", isOn: $oneFileSystem)
                Text("--one-file-system: rclone won't descend into any filesystem mounted inside the source. Strongly recommended for whole-home backups — without this, rclone can walk into a mounted cloud (including Enter Space's own mount of your remote) and try to back the cloud up onto itself.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Links mode
            VStack(alignment: .leading, spacing: 6) {
                Picker("Symlinks", selection: $linksMode) {
                    Text("Default — rclone skips symlinks").tag(ScheduledSync.LinksMode.rcloneDefault)
                    Text("Preserve as .rclonelink").tag(ScheduledSync.LinksMode.preserve)
                    Text("Follow — copy target data").tag(ScheduledSync.LinksMode.follow)
                    Text("Skip — silently ignore").tag(ScheduledSync.LinksMode.skip)
                }
                Text("How symlinks (and macOS aliases) in the source are handled. \"Preserve\" stores the link itself as a tiny .rclonelink sidecar — recoverable, and the linked data is not duplicated. \"Follow\" copies the target's actual data and loses the link.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Honor exclude-from-backup attribute (Apple's per-file flag)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Honor \"Exclude from Backup\" flag", isOn: $honorExcludeFromBackupAttr)
                Text("Before each run, scan the source and skip files / folders that have been marked with the Apple kCFURLIsExcludedFromBackupKey attribute. This is the same flag Time Machine and Arq respect — app developers use it to mark their throwaway directories.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Follow external symlink targets
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Back Up Linked Data Outside Source", isOn: $followExternalSymlinks)
                Text("If a symlink or alias inside the source points to a location OUTSIDE the source tree (and nothing else is backing that location up), back up the linked data once into a side directory at the destination so the link is fully recoverable.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // Re-evict iCloud files the backup itself pulled down
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Free Up iCloud Files After Backup", isOn: $evictMaterializedICloudFiles)
                Text("Reading an offloaded iCloud file downloads it, so backing up an iCloud folder can pull the whole thing onto this \(DeviceIdentifier.kindName). With this on, the pre-run scan notes which files were offloaded and puts exactly those back afterwards. Files you deliberately keep downloaded are never evicted.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Source Walk & Links")
        } footer: {
            Text("These options control what gets considered for transfer in the first place. They are the difference between a clean home backup and rclone walking into mounted cloud storage and queueing the entire remote.")
                .font(.caption)
        }
    }

    @ViewBuilder
    private func suboptimalNote(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.caption2)
            Text(message)
                .font(.caption2)
                .foregroundColor(.orange)
        }
    }

    /// Map the advisor's color-name string to a SwiftUI Color. Kept as a
    /// helper here rather than on PerformanceWarning so the model layer
    /// stays UI-framework-agnostic.
    private func warningColor(_ name: String) -> Color {
        switch name {
        case "green": return .green
        case "red": return .red
        default: return .orange
        }
    }

    private func applyRecommendedSettings() {
        let rec = advisor.recommendation
        if !rec.modifyWindow.isEmpty { modifyWindow = rec.modifyWindow }
        if rec.useSizeOnly { useSizeOnly = true }
        if rec.ignoreChecksum { ignoreChecksum = true }
    }

    /// Switch the form from "two crypt remotes" to "their underlying
    /// remotes" so rclone can transfer the encrypted blobs directly. Only
    /// reachable when `encryptedBlobSyncAvailable` is true, which is now
    /// gated on `RcloneObscure.reveal`-verified key match — so callers
    /// don't have to ask the user to confirm.
    private func applyEncryptedBlobSync() {
        let rec = advisor.recommendation
        guard let srcRemote = rec.blobSourceRemote,
              let dstRemote = rec.blobDestRemote else { return }

        // Capture current user paths before switching remotes.
        let currentSourcePath = sourcePath
        let currentDestPath = destinationPath
        let currentSourceCryptRemote = sourceRemote
        let currentDestCryptRemote = destinationRemote
        let srcUnderlyingPath = advisor.sourceInfo?.cryptUnderlyingPath
        let dstUnderlyingPath = advisor.destInfo?.cryptUnderlyingPath

        sourceRemote = srcRemote
        destinationRemote = dstRemote
        useSizeOnly = true
        ignoreChecksum = true

        // Set base paths immediately; refine with the encrypted equivalents
        // once `backend/command encode` returns.
        sourcePath = srcUnderlyingPath ?? ""
        destinationPath = dstUnderlyingPath ?? ""

        Task {
            var newSrcPath = srcUnderlyingPath ?? ""
            var newDstPath = dstUnderlyingPath ?? ""

            if let cryptRemote = currentSourceCryptRemote, !currentSourcePath.isEmpty {
                if let encrypted = await advisor.encryptPathPublic(currentSourcePath, cryptRemote: cryptRemote) {
                    newSrcPath = [srcUnderlyingPath, encrypted]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: "/")
                }
            }

            if let cryptRemote = currentDestCryptRemote, !currentDestPath.isEmpty {
                if let encrypted = await advisor.encryptPathPublic(currentDestPath, cryptRemote: cryptRemote) {
                    newDstPath = [dstUnderlyingPath, encrypted]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: "/")
                }
            }

            await MainActor.run {
                sourcePath = newSrcPath
                destinationPath = newDstPath
            }
        }
    }

    var body: some View {
        planContent.requiresPlan(.automation)
    }

    @ViewBuilder
    private var planContent: some View {
        NavigationStack {
            Form {
                syncDetailsSection

                // Only show Source section for sync types that use a source path
                if syncType.usesSourcePath {
                    sourceSection
                }

                destinationSection

                // Photos Backup specific options
                if syncType == .photosBackup {
                    // Photos Library Access section
                    Section {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Photos Library Access")
                                    .font(.headline)
                                Text(photosAuthorizationStatusText)
                                    .font(.caption)
                                    .foregroundColor(photosAuthorizationStatusColor)
                            }
                            Spacer()
                            if photosAuthorizationStatus == .notDetermined {
                                Button("Request Access") {
                                    requestPhotosAccess()
                                }
                                .buttonStyle(.borderedProminent)
                            } else if photosAuthorizationStatus == .authorized || photosAuthorizationStatus == .limited {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.title2)
                            } else {
                                Button("Open Settings") {
                                    openPhotosSettings()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    } footer: {
                        if photosAuthorizationStatus == .denied || photosAuthorizationStatus == .restricted {
                            Text("Photos access is required for backup. Please enable access in System Settings > Privacy & Security > Photos.")
                        } else if photosAuthorizationStatus == .limited {
                            Text("Limited access granted. Only selected photos will be available for backup.")
                        }
                    }
                    .onAppear {
                        checkPhotosAuthorization()
                    }

                    Section {
                        Toggle("Include Photos", isOn: $photosIncludePhotos)
                        Toggle("Include Videos", isOn: $photosIncludeVideos)
                    } header: {
                        Text("Media Types")
                    } footer: {
                        Text("Select which types of media to include in the backup.")
                    }

                    Section {
                        Toggle("Backup Originals", isOn: $photosBackupOriginals)
                        Toggle("Backup Edited Versions", isOn: $photosBackupEdited)
                    } header: {
                        Text("Versions")
                    } footer: {
                        Text("Original files are the unedited versions. Edited versions include any adjustments made in Photos.")
                    }

                    Section {
                        Toggle("Export Metadata", isOn: $photosExportMetadata)
                    } header: {
                        Text("Metadata")
                    } footer: {
                        Text("Creates JSON sidecar files with album memberships, favorites, location, and other metadata for each photo/video.")
                    }

                    Section {
                        Toggle("Skip File Size Verification", isOn: $photosSkipSizeCheck)
                    } header: {
                        Text("Duplicate Detection")
                    } footer: {
                        Text("When enabled, files are skipped if they exist at the destination (by name only). When disabled, file sizes are also compared, which may cause unnecessary re-exports if PhotoKit reports different sizes than the exported files.")
                    }

                    Section {
                        Toggle("Sync Deletions", isOn: $photosSyncDeletions)
                    } header: {
                        Text("Deletion Handling")
                    } footer: {
                        Text("When enabled, files removed from your Photos library will also be deleted from the backup destination. Use with caution.")
                    }
                }

                Section {
                    ForEach(triggers.indices, id: \.self) { index in
                        HStack {
                            Image(systemName: triggers[index].iconName)
                                .foregroundColor(.accentColor)
                                .frame(width: 24)
                            Text(triggers[index].displayName)
                                .font(.headline)
                            Spacer()
                            Button(action: { triggers.remove(at: index) }) {
                                Image(systemName: "trash")
                                    .font(.body)
                                    .foregroundColor(.red)
                                    .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .circle)
                        }
                        .frame(minHeight: 60)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingTriggerIndex = index
                            showingTriggerPicker = true
                        }
                    }
                    Button(action: {
                        editingTriggerIndex = nil
                        showingTriggerPicker = true
                    }) {
                        Label("Add Trigger", systemImage: "plus")
                    }
                } header: {
                    Text("Triggers")
                }

                Section {
                    Toggle("Notify on Success", isOn: $notifyOnSuccess)
                    Toggle("Notify on Failure", isOn: $notifyOnFailure)
                } header: {
                    Text("Notifications")
                }

                // BiSync-specific options
                if syncType == .bisync {
                    Section {
                        // Max Delete percentage
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Max Delete (%)")
                                Spacer()
                                #if os(iOS)
                                TextField("", text: $bisyncMaxDelete, prompt: Text("50").foregroundColor(.secondary))
                                    .textFieldStyle(CapsuleInputStyle())
                                    .multilineTextAlignment(.trailing)
                                    .lineLimit(1)
                                    .frame(width: 80)
                                    .keyboardType(.numberPad)
                                #else
                                TextField("", text: $bisyncMaxDelete, prompt: Text("50").foregroundColor(.secondary))
                                    .textFieldStyle(.plain)
                                    .multilineTextAlignment(.trailing)
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(width: 80)
                                    .background(Color.primary.opacity(0.05))
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
                                #endif
                            }
                            Text("Maximum percentage of files to delete on either path (safety limit)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        // Check Sync toggle
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Check Sync", isOn: $bisyncCheckSync)
                            Text("Verify paths are synchronized after bisync completes")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        // Resilient toggle
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Resilient Mode", isOn: $bisyncResilient)
                            Text("Retry on network errors and handle temporary failures gracefully")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } header: {
                        Text("BiSync Options")
                    }

                }

                // Performance tuning + recommendations — applies to all sync types
                performanceSection

                // Hide filters and incremental backups for Photos Backup (not applicable)
                if syncType != .photosBackup {
                    Section {
                        // Column header for filters
                        if !filters.isEmpty {
                        HStack(spacing: 8) {
                            Text("Type")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(minWidth: 32)

                            Text("Pattern, relative to the source (e.g. *.txt, /Documents/**)")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            Spacer()

                            // Spacer for folder and delete buttons
                            Color.clear
                                .frame(width: 60)
                        }
                        .padding(.bottom, 4)
                    }

                    // Built-in exclusions (DefaultSyncExcludes), shown READ-ONLY above your own.
                    //
                    // These are applied at run time rather than saved into the sync, so they keep
                    // improving with the app instead of freezing at whatever shipped. But applied
                    // and invisible is the wrong trade: a backup skipping paths you cannot see is
                    // exactly the failure this feature exists to prevent, and it was reported as
                    // "my jobs don't show those paths as excluded". So they are listed here, and
                    // the toggle turns them off for THIS sync if you actually want the contents.
                    DisclosureGroup(isExpanded: $showDefaultExcludes) {
                        ForEach(DefaultSyncExcludes.all, id: \.self) { pattern in
                            HStack(alignment: .center, spacing: 8) {
                                Image(systemName: "minus")
                                    .font(.body)
                                    .fontWeight(.bold)
                                    .foregroundColor(.red.opacity(applyDefaultExcludes ? 0.55 : 0.2))
                                    .frame(width: ButtonStyleConstants.circleButtonSize,
                                           height: ButtonStyleConstants.circleButtonSize)
                                Text(pattern)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(applyDefaultExcludes ? .secondary : .tertiary)
                                    .strikethrough(!applyDefaultExcludes)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            .frame(minHeight: ButtonStyleConstants.circleButtonSize)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text("Built-in exclusion \(pattern)"))
                        }
                    } label: {
                        Toggle(isOn: $applyDefaultExcludes) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Skip temporary files and caches")
                                Text("\(DefaultSyncExcludes.all.count) built-in rules — system scratch, app caches, build output, container and VM disk images. Your own filters below take priority.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .listRowSeparator(.hidden)

                    // Sparse-file guard. Deliberately a SEPARATE toggle from the list above, because
                    // the two do different jobs: that one is a fixed list of paths we knew to name,
                    // this one is a measurement that catches the sparse file nobody listed. Turning
                    // off the list should not disarm the measurement.
                    Toggle(isOn: $skipSparseFiles) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Skip mostly-empty disk images")
                            Text("Some files claim a size far larger than they occupy — Docker's disk image reports terabytes while holding a few gigabytes. The empty space copies as real data, so these are skipped and named in the sync log.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .listRowSeparator(.hidden)

                    // Proof, not just completion. Defaults ON for a networked
                    // destination and OFF for an external volume, because a
                    // drive that has to be plugged in cannot pass a drill it is
                    // not present for — and a check that fails on a schedule
                    // for a reason the user cannot act on is how they learn to
                    // ignore the one signal that says their backups restore.
                    Toggle(isOn: Binding(
                        get: { autoVerifyRestores ?? defaultAutoVerify },
                        set: { autoVerifyRestores = $0 }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Test restores automatically")
                            Text(defaultAutoVerify
                                 ? "Now and then, when this destination is reachable, Enter Space restores a few files to a scratch folder and checks they came back byte-for-byte. You are only told if something looks wrong."
                                 : "Off by default for a destination on an external drive — a test can only run while the drive is plugged in, so scheduled attempts would mostly report failures you can't act on.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .listRowSeparator(.hidden)

                    // Both switches above are FORWARD-only: they stop the next run from uploading
                    // something, and neither can remove what an earlier run already put at the
                    // destination — an excluded path is filtered out of the run entirely, so not
                    // even a mirror proposes deleting it. Two shipped releases left junk behind
                    // that way (411 GB of staging, a 3.6 TiB sparse Docker image), so this is the
                    // way back. Read-only until the user says otherwise; see DestinationCleanup.
                    //
                    // Editing only: the scan needs a saved destination, and offering it while
                    // someone is still typing one would scan the wrong place.
                    if let editingSync {
                        Button {
                            cleanupSync = editingSync
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label("Clean Up Destination…", systemImage: "sparkles.rectangle.stack")
                                Text("Look for temporary files, caches and disk images an earlier backup already uploaded. Shows you what it finds and its total size before anything is removed.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                    }

                    // User-defined filters
                    ForEach(filters) { filter in
                        HStack(alignment: .center, spacing: 8) {
                            // Toggle between include (+) and exclude (-)
                            Button(action: {
                                if let index = filters.firstIndex(where: { $0.id == filter.id }) {
                                    filters[index].type = filters[index].type == .include ? .exclude : .include
                                }
                            }) {
                                Image(systemName: filter.type == .include ? "plus" : "minus")
                                    .font(.body)
                                    .fontWeight(.bold)
                                    .foregroundColor(filter.type == .include ? .green : .red)
                                    .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .circle)

                            // Path/pattern field using LocationPathPicker (locked to source location)
                            LocationPathPicker(
                                label: "",
                                locationType: Binding.constant(sourceLocationTypeConverted),
                                path: Binding(
                                    get: { filter.pattern },
                                    set: { newValue in
                                        if let index = filters.firstIndex(where: { $0.id == filter.id }) {
                                            filters[index].pattern = newValue
                                        }
                                    }
                                ),
                                remoteName: Binding.constant(sourceRemote),
                                volumePath: Binding.constant(sourceVolume),
                                remotes: [],
                                volumes: [],
                                showLocationPicker: false,
                                // A rule naming one file is the ordinary case,
                                // and until now the browse button could only
                                // return folders — leaving "pick a file" as
                                // something you had to type from memory.
                                allowsFiles: true,
                                onPathPicked: { picked, isDirectory in
                                    // The browser hands back a full path; rclone
                                    // matches filters against a path RELATIVE TO
                                    // THE SYNC ROOT, so the raw value would
                                    // silently match nothing.
                                    guard let index = filters.firstIndex(where: { $0.id == filter.id }) else { return }
                                    filters[index].pattern = SyncFilter.pattern(
                                        forBrowsedPath: picked,
                                        sourceRoot: sourcePath,
                                        isDirectory: isDirectory
                                    )
                                }
                            )
                            .fixedSize(horizontal: false, vertical: true)

                            // Delete button
                            Button(action: {
                                withAnimation {
                                    filters.removeAll { $0.id == filter.id }
                                }
                            }) {
                                Image(systemName: "trash")
                                    .font(.body)
                                    .foregroundColor(.red)
                                    .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular, in: .circle)
                        }
                        .frame(minHeight: ButtonStyleConstants.circleButtonSize)
                    }

                    // Add path filter button
                    Button(action: {
                        filters.append(SyncFilter(type: .include, pattern: ""))
                    }) {
                        Label("Add Path Filter", systemImage: "plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                    .listRowSeparator(.hidden)

                    // Default filter action (only show if there are filters)
                    if !filters.isEmpty {

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Default Action for Other Files")
                                .font(.subheadline)
                                .fontWeight(.medium)

                            Picker("Default Filter", selection: $defaultFilterAction) {
                                Text("Not Set").tag(nil as DefaultFilterAction?)
                                Text("Exclude All Other Files").tag(DefaultFilterAction.excludeAll as DefaultFilterAction?)
                                Text("Include All Other Files").tag(DefaultFilterAction.includeAll as DefaultFilterAction?)
                            }
                            .pickerStyle(.menu)

                            Text("This determines what happens to files that don't match any of your filters above. Patterns are matched against paths relative to the source folder, so a leading / anchors a rule to the top of the source.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.top, 8)
                    }

                    // Age filters
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Age Filters")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "lessthan.circle.fill")
                                    .foregroundColor(.orange)
                                    .font(.caption)
                                Text("Max Age")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            RcloneValuePicker(
                                label: "",
                                type: .time,
                                value: $maxAge,
                                placeholder: "30"
                            )
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "greaterthan.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.caption)
                                Text("Min Age")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            RcloneValuePicker(
                                label: "",
                                type: .time,
                                value: $minAge,
                                placeholder: "7"
                            )
                        }

                        Text("Only transfer files within the specified age range")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)

                    // Size filters
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Size Filters")
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "lessthan.circle.fill")
                                    .foregroundColor(.orange)
                                    .font(.caption)
                                Text("Max Size")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: $maxSize,
                                placeholder: "100"
                            )
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Image(systemName: "greaterthan.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.caption)
                                Text("Min Size")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            RcloneValuePicker(
                                label: "",
                                type: .size,
                                value: $minSize,
                                placeholder: "1"
                            )
                        }

                        Text("Only transfer files within the specified size range")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Filters")
                }

                // Delete guard — only the sync shapes that can remove data at
                // the far end. Copy and Move never do, so offering the control
                // there would only be confusing.
                if syncType == .sync || syncType == .bisync {
                    deleteGuardSection
                }

                // BiSync Incremental Backup Section
                if syncType == .bisync {
                    bisyncIncrementalBackupsSection
                }

                // Incremental Backup Section (not for BiSync - it has its own path1/path2 backup dirs)
                if syncType != .bisync {
                    regularIncrementalBackupsSection
                }
                } // End of syncType != .photosBackup
            }
            .formStyle(.grouped)
            .navigationTitle(editingSync == nil ? "New Scheduled Sync" : "Edit Scheduled Sync")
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
                    Button("Save") {
                        // First Sync / BiSync / Move task: one plain-words
                        // acknowledgement, then the save proceeds.
                        ackGate.run(destructive: syncType.isDestructive) { saveSync() }
                    }
                    .disabled(!isValid)
                }
            }

            .destructiveTaskGate(ackGate)
            .sheet(isPresented: $showingTriggerPicker) {
                TriggerPickerView(
                    triggers: $triggers,
                    syncType: syncType,
                    sourceRemote: sourceRemote,
                    fileChangeDebounce: $fileChangeDebounce,
                    editingIndex: editingTriggerIndex
                )
            }
            // Deliberately the SAVED sync, not this form's in-progress state: the cleanup reads
            // and deletes at a real destination, so it must act on the configuration that is
            // actually running rather than on unsaved edits.
            .sheet(item: $cleanupSync) { sync in
                DestinationCleanupView(sync: sync)
            }
            // All path browser sheets now handled internally by LocationPathPicker
#if os(iOS)
            .alert("Folder Access Required", isPresented: $showingBookmarkWarning) {
                Button("OK") {}
            } message: {
                Text(bookmarkWarningMessage)
            }
#endif
#if os(iOS)
            .sheet(item: $showingFilePicker) { pickerType in
                FolderPickerView { url in
                    handleFilePickerResult(url: url, for: pickerType)
                    showingFilePicker = nil
                }
            }
            // iOS backup dir local picker sheets now handled by LocationPathPicker
#else
            .fileImporter(
                isPresented: Binding(
                    get: { showingFilePicker != nil },
                    set: { if !$0 { showingFilePicker = nil } }
                ),
                allowedContentTypes: [.folder]
            ) { result in
                // Use the activeFilePickerType that was set when the button was clicked
                print("📂 File picker result received for: \(activeFilePickerType?.id ?? "unknown")")

                switch result {
                case .success(let url):
                    print("📂 Selected URL: \(url.path)")
                    if let type = activeFilePickerType {
                        handleFilePickerResult(url: url, for: type)
                    } else {
                        print("⚠️ No active picker type!")
                    }
                case .failure(let error):
                    print("❌ File picker error: \(error.localizedDescription)")
                }

                // Clear both states after handling
                showingFilePicker = nil
                activeFilePickerType = nil
            }
#endif
        }
        .onAppear {
            // Always initialize if editingSync is provided
            // This ensures the form is populated even if the view is recreated
            if let sync = editingSync {
                if !hasInitialized {
                    print("📝 Initializing edit form with sync: \(sync.name)")
                    print("   Source: \(sync.sourceRemote ?? "Local"):\(sync.sourcePath)")
                    print("   Destination: \(sync.destinationRemote ?? "Local"):\(sync.destinationPath)")

                    // CRITICAL: Set previousSourceRemote and previousDestinationRemote FIRST
                    // These are used in onChange to detect if this is initial load
                    previousSourceRemote = sync.sourceRemote
                    previousDestinationRemote = sync.destinationRemote

                    // Then set hasInitialized to true before changing any @State values
                    hasInitialized = true

                    // Initialize form with existing sync data
                    name = sync.name
                    sourceRemote = sync.sourceRemote
                    destinationRemote = sync.destinationRemote
                    sourcePath = sync.sourcePath
                    sourceIsFile = sync.sourceIsFile
                    singleFileDestinationName = sync.singleFileDestinationName ?? ""
                    destinationPath = sync.destinationPath
                    syncType = sync.syncType
                    triggers = sync.triggers
                    fileChangeDebounce = secondsToPeriod(sync.fileChangeDebounceSeconds)
                    notifyOnSuccess = sync.notifyOnSuccess
                    notifyOnFailure = sync.notifyOnFailure
                    sourceBookmarkData = sync.sourceBookmarkData
                    destinationBookmarkData = sync.destinationBookmarkData
                    filters = sync.filters
                    defaultFilterAction = sync.defaultFilterAction
                    maxAge = sync.maxAge ?? ""
                    minAge = sync.minAge ?? ""
                    maxSize = sync.maxSize ?? ""
                    minSize = sync.minSize ?? ""

                    // Load backup-dir settings - preserve existing values, don't apply defaults
                    applyDefaultExcludes = sync.applyDefaultExcludes
                    skipSparseFiles = sync.skipSparseFiles
                    autoVerifyRestores = sync.autoVerifyRestores
                    backupDirEnabled = sync.backupDirEnabled
                    backupDirPath = sync.backupDirPath ?? ""  // Keep empty if not set
                    backupDirUseDateSuffix = sync.backupDirUseDateSuffix
                    backupDirSizeLimit = sync.backupDirSizeLimit ?? ""
                    backupDirDateFormat = sync.backupDirDateFormat
                    backupDirRetentionDays = sync.backupDirRetentionDays.map { String($0) } ?? ""
                    // Convert days to period format for RcloneValuePicker
                    if let days = sync.backupDirRetentionDays, days > 0 {
                        backupDirRetentionPeriod = "\(days)d"
                    } else {
                        backupDirRetentionPeriod = ""
                    }

                    // Initialize date format preset from saved format
                    if let preset = DateFormatPreset.from(formatString: sync.backupDirDateFormat) {
                        selectedDateFormatPreset = preset
                    }

                    // Load BiSync-specific settings
                    if let maxDel = sync.bisyncMaxDelete {
                        bisyncMaxDelete = String(maxDel)
                    } else {
                        bisyncMaxDelete = ""
                    }
                    bisyncCheckSync = sync.bisyncCheckSync
                    bisyncResilient = sync.bisyncResilient
                    bisyncBackupDir1Enabled = sync.bisyncBackupDir1Enabled
                    bisyncBackupDir1Path = sync.bisyncBackupDir1Path ?? ""
                    bisyncBackupDir2Enabled = sync.bisyncBackupDir2Enabled
                    bisyncBackupDir2Path = sync.bisyncBackupDir2Path ?? ""

                    // Load Photos Backup settings
                    photosIncludePhotos = sync.photosIncludePhotos
                    photosIncludeVideos = sync.photosIncludeVideos
                    photosBackupOriginals = sync.photosBackupOriginals
                    photosBackupEdited = sync.photosBackupEdited
                    photosExportMetadata = sync.photosExportMetadata
                    photosSkipSizeCheck = sync.photosSkipSizeCheck
                    photosSyncDeletions = sync.photosSyncDeletions

                    // Load advanced rclone tuning flags
                    useFastList = sync.useFastList
                    deleteExcluded = sync.deleteExcluded
                    useSizeOnly = sync.useSizeOnly
                    modifyWindow = sync.modifyWindow
                    ignoreChecksum = sync.ignoreChecksum
                    createEmptyDirs = sync.createEmptyDirs
                    tpsLimit = sync.tpsLimit > 0 ? String(sync.tpsLimit) : ""
                    lowLevelRetries = sync.lowLevelRetries > 0 ? String(sync.lowLevelRetries) : ""
                    rateLimitAbortStrikes = String(sync.rateLimitAbortStrikes)

                    // Load the delete guard. A stored fraction that isn't one of
                    // the offered presets (set by a template, or by a future
                    // build) snaps to the default rather than silently
                    // rewriting the user's threshold to whichever preset is
                    // nearest.
                    deleteGuardEnabled = sync.deleteGuardPolicy.isEnabled
                    if deleteGuardEnabled {
                        let percent = Int((sync.deleteGuardPolicy.maxDeleteFraction * 100).rounded())
                        deleteGuardPercent = Self.deleteGuardPercentOptions.contains(percent) ? percent : 25
                    } else {
                        deleteGuardPercent = 25
                    }

                    // Load source-walk safety / link behaviour
                    oneFileSystem = sync.oneFileSystem
                    linksMode = sync.linksMode
                    honorExcludeFromBackupAttr = sync.honorExcludeFromBackupAttr
                    followExternalSymlinks = sync.followExternalSymlinks
                    evictMaterializedICloudFiles = sync.evictMaterializedICloudFiles

                    // Kick off remote capability detection with loaded paths
                    advisor.refresh(sourceRemote: sync.sourceRemote, sourcePath: sync.sourcePath,
                                    destRemote: sync.destinationRemote, destPath: sync.destinationPath)
                    #if os(macOS)
                    // Detect if source/destination are external volumes
                    if sync.sourceRemote == nil && isExternalDrive(sync.sourcePath) {
                        if let volumeRoot = getDriveRoot(sync.sourcePath) {
                            sourceVolume = volumeRoot
                            print("📝 Detected source external volume: \(volumeRoot)")
                        }
                    }
                    if sync.destinationRemote == nil && isExternalDrive(sync.destinationPath) {
                        if let volumeRoot = getDriveRoot(sync.destinationPath) {
                            destinationVolume = volumeRoot
                            print("📝 Detected destination external volume: \(volumeRoot)")
                        }
                    }
                    #endif

                    print("📝 Form initialized with paths:")
                    print("   Source: \(sourceRemote ?? "Local"):\(sourcePath)")
                    print("   Destination: \(destinationRemote ?? "Local"):\(destinationPath)")
                } else {
                    print("📝 Form already initialized, current paths:")
                    print("   Source: \(sourceRemote ?? "Local"):\(sourcePath)")
                    print("   Destination: \(destinationRemote ?? "Local"):\(destinationPath)")
                }
            } else {
                print("📝 New sync form - no data to load")
                hasInitialized = true
                // Still run detection in case remotes are pre-set
                if sourceRemote != nil || destinationRemote != nil {
                    advisor.refresh(sourceRemote: sourceRemote, sourcePath: sourcePath,
                                    destRemote: destinationRemote, destPath: destinationPath)
                }
            }
        }
        .onChange(of: sourceRemote) { oldValue, newValue in
            // Only clear source path when remote actually changes by user action
            // Not on initial load - detect initial load by checking if previousSourceRemote already matches newValue
            // This means we're setting it for the first time from editingSync
            let isInitialLoad = (oldValue == nil && previousSourceRemote == newValue)

            if hasInitialized && oldValue != newValue && !isInitialLoad {
                print("📝 Source remote changed from '\(oldValue ?? "nil")' to '\(newValue ?? "nil")' - clearing path")
                sourcePath = ""
                sourceBookmarkData = nil
            } else if isInitialLoad {
                print("📝 Source remote initial load: '\(newValue ?? "nil")' - keeping path")
            }

            // Only update previousSourceRemote if this wasn't an initial load
            if !isInitialLoad {
                previousSourceRemote = newValue
            }

            advisor.refresh(sourceRemote: newValue, sourcePath: sourcePath,
                            destRemote: destinationRemote, destPath: destinationPath)
        }
        .onChange(of: destinationRemote) { oldValue, newValue in
            // Only clear destination path when remote actually changes by user action
            // Not on initial load - detect initial load by checking if previousDestinationRemote already matches newValue
            // This means we're setting it for the first time from editingSync
            let isInitialLoad = (oldValue == nil && previousDestinationRemote == newValue)

            if hasInitialized && oldValue != newValue && !isInitialLoad {
                print("📝 Destination remote changed from '\(oldValue ?? "nil")' to '\(newValue ?? "nil")' - clearing path and backup dir")
                destinationPath = ""
                destinationBookmarkData = nil
                // Reset backup directory to default when destination changes
                backupDirPath = "previous-versions"
            } else if isInitialLoad {
                print("📝 Destination remote initial load: '\(newValue ?? "nil")' - keeping path")
            }

            // Only update previousDestinationRemote if this wasn't an initial load
            if !isInitialLoad {
                previousDestinationRemote = newValue
            }

            advisor.refresh(sourceRemote: sourceRemote, sourcePath: sourcePath,
                            destRemote: newValue, destPath: destinationPath)
        }
        .onChange(of: destinationVolume) { oldValue, newValue in
            // Reset backup directory when destination volume changes
            if hasInitialized && oldValue != newValue {
                print("📝 Destination volume changed from '\(oldValue ?? "nil")' to '\(newValue ?? "nil")' - resetting backup dir")
                backupDirPath = "previous-versions"
            }
        }
    }

    private var isValid: Bool {
        ScheduledSyncFormLogic.isValid(.init(
            name: name, sourcePath: sourcePath, destinationPath: destinationPath,
            syncType: syncType, singleFileDestinationName: singleFileDestinationName,
            backupDirEnabled: backupDirEnabled, backupDirPath: backupDirPath,
            maxAge: maxAge, minAge: minAge, maxSize: maxSize, minSize: minSize))
    }

    // Helper to detect if a path is on an external drive
    private func isExternalDrive(_ path: String) -> Bool {
        ScheduledSyncFormLogic.isExternalDrive(path)
    }

    // Helper to extract the drive root from an external drive path
    private func getDriveRoot(_ path: String) -> String? {
        ScheduledSyncFormLogic.driveRoot(path)
    }

    // Create bookmark for external volume path
    // This is called after user selects a path via NSOpenPanel (ExternalVolumePicker)
    // NSOpenPanel provides PowerBox access and triggers the TCC prompt for "Removable Volumes"
    private func createBookmarkForPath(_ path: String, isSource: Bool) {
        #if os(macOS)
        print("📚 Creating bookmark for \(isSource ? "source" : "destination"): \(path)")

        let url = URL(fileURLWithPath: path)

        do {
            // Use security-scoped bookmarks for all paths selected via NSOpenPanel
            // NSOpenPanel grants security-scoped access which persists via bookmarks
            let bookmarkData = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            print("📚 Created security-scoped bookmark data of size: \(bookmarkData.count) bytes")

            // Test if bookmark can be resolved
            var isStale = false
            let resolvedURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            print("📚 Bookmark resolved to: \(resolvedURL.path), isStale: \(isStale)")

            // For security-scoped URLs, start accessing
            let didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
            if didStartAccessing {
                print("📚 ✅ Started accessing security-scoped resource")
                // Stop accessing immediately since we're just testing
                resolvedURL.stopAccessingSecurityScopedResource()
            }

            // Save bookmark data
            if isSource {
                sourceBookmarkData = bookmarkData
            } else {
                destinationBookmarkData = bookmarkData
            }

            print("✅ Bookmark created and saved successfully")
        } catch {
            print("❌ Failed to create bookmark: \(error)")
        }
        #endif
    }

    private func handleFilePickerResult(url: URL?, for pickerType: FilePickerType) {
        print("📂 handleFilePickerResult called for \(pickerType.id)")

        guard let url = url else {
            print("⚠️ URL is nil")
            return
        }

        print("📂 Processing URL: \(url.path)")

        // File picker returns URL with temporary access that we need to claim
        // Both UIDocumentPickerViewController (iOS) and NSOpenPanel (macOS) return security-scoped URLs
        let didStartAccess = url.startAccessingSecurityScopedResource()
        print("🔐 Started accessing security-scoped resource from file picker: \(didStartAccess)")

        if !didStartAccess {
            print("⚠️ Could not access security-scoped resource for \(pickerType.id)")
            print("⚠️ This means the file picker didn't grant us access or entitlements are missing")
            return
        }

        defer {
            url.stopAccessingSecurityScopedResource()
            print("🔐 Stopped accessing security-scoped resource from file picker")
        }

        // Filter path selection is now handled by LocationPathPicker internally

        // Set the path immediately so it's displayed in the UI
        let selectedPath = url.path
        switch pickerType {
        case .source:
            print("📂 Setting source path to: \(selectedPath)")
            sourcePath = selectedPath
        case .destination:
            print("📂 Setting destination path to: \(selectedPath)")
            destinationPath = selectedPath
        case .remoteSource:
            // Remote source is handled by RemotePathSelector sheet, not file picker
            // This case should never be reached, but included for exhaustiveness
            print("⚠️ Remote source picker should not call this function")
            return
        }

        // Create bookmark for source/destination
        // If bookmark creation fails, the path is still set above
        do {
            let urlForBookmark = url

            #if os(macOS)
            if isExternalDrive(selectedPath) {
                print("🔍 Detected external drive path: \(selectedPath)")
            } else {
                print("📂 Using regular path (not external drive): \(selectedPath)")
            }
            #endif

            // For external volumes, try to write BEFORE creating bookmark to ensure we have persistent access
            #if os(macOS)
            if isExternalDrive(selectedPath) {
                print("🔐 External drive detected - verifying persistent write access before bookmark creation")

                // Try to write and then read back a test file
                let testFileURL = urlForBookmark.appendingPathComponent(".enterspace_persistent_test")
                let testData = "persistent_access_test_\(UUID().uuidString)".data(using: .utf8)!

                do {
                    // Write test file
                    try testData.write(to: testFileURL)
                    print("✅ Successfully wrote test file")

                    // Read it back
                    let readData = try Data(contentsOf: testFileURL)
                    if readData == testData {
                        print("✅ Successfully read back test file - persistent access confirmed")
                    }

                    // Clean up
                    try? FileManager.default.removeItem(at: testFileURL)
                } catch {
                    print("⚠️ Persistent write test failed: \(error.localizedDescription)")
                    print("⚠️ This may mean TCC permission is needed but not granted")
                }
            }
            #endif

            // Create bookmark for user-selected files
            // For external volumes (CFExpress, USB, network), DON'T use .withSecurityScope
            // NSOpenPanel grants PowerBox access which persists via regular bookmarks
            // Security-scoped bookmarks go stale immediately for external volumes
            #if os(iOS)
            // On iOS, UIDocumentPickerViewController returns security-scoped URLs
            // Use empty options [] to create security-scoped bookmarks automatically
            // (iOS bookmarks are security-scoped by default when source URL is security-scoped)
            let bookmarkOptions = URL.BookmarkCreationOptions()
            print("📱 iOS: Creating security-scoped bookmark with empty options (iOS default behavior)")
            #else
            // Use regular bookmark (no security scope) - PowerBox access from NSOpenPanel is sufficient
            let bookmarkOptions = isExternalDrive(selectedPath) ?
                URL.BookmarkCreationOptions() :
                URL.BookmarkCreationOptions.withSecurityScope
            #endif

            let bookmarkData = try urlForBookmark.bookmarkData(options: bookmarkOptions)
            print("📚 Created bookmark data of size: \(bookmarkData.count) bytes")
            print("📚 Bookmark URL: \(urlForBookmark.path)")
            print("📚 Bookmark options used: \(bookmarkOptions)")

            // Trigger TCC permission prompt by actually accessing the file
            // This is necessary on macOS Sequoia+ for removable volumes
            #if os(macOS)
            if isExternalDrive(url.path) {
                print("🔐 External drive detected - triggering TCC permission check")

                // First check if the path is writable - this triggers the permission prompt
                let fileManager = FileManager.default
                let isWritable = fileManager.isWritableFile(atPath: url.path)
                print("🔐 Path writability check: \(isWritable)")

                // Then try to write a test file to confirm access
                do {
                    // Create a test file to trigger the permission dialog
                    // Use the security-scoped URL directly, don't create a new URL from path
                    let testFileURL = url.appendingPathComponent(".enterspace_permission_test")
                    let testData = "permission_test".data(using: .utf8)!
                    try testData.write(to: testFileURL)

                    // Clean up the test file
                    try? FileManager.default.removeItem(at: testFileURL)
                    print("✅ TCC permission check passed (write test successful)")
                } catch {
                    print("⚠️ TCC permission check write test failed: \(error.localizedDescription)")
                    // Don't fail the entire operation - the permission dialog may have been shown
                }
            }
            #endif

            // Immediately test if we can resolve and access the bookmark
            do {
                var isStale = false
                #if os(macOS)
                // Resolve with appropriate options based on bookmark type
                let resolveOptions: URL.BookmarkResolutionOptions = isExternalDrive(selectedPath) ? [] : .withSecurityScope
                let testURL = try URL(resolvingBookmarkData: bookmarkData, options: resolveOptions, bookmarkDataIsStale: &isStale)
                print("🧪 macOS: Test resolve successful: \(testURL.path)")
                NSLog("🧪 Bookmark isStale after creation: %@", isStale ? "true" : "false")
                print("🧪 Bookmark isStale after creation: \(isStale)")

                if isStale {
                    NSLog("⚠️ Bookmark is stale (expected for some external volumes)")
                    print("⚠️ Bookmark is stale (expected for some external volumes)")
                }

                // For external drives with PowerBox access, no need to call startAccessingSecurityScopedResource
                if isExternalDrive(selectedPath) {
                    // Test direct access via PowerBox permissions from NSOpenPanel
                    let fileManager = FileManager.default
                    let isWritable = fileManager.isWritableFile(atPath: testURL.path)
                    NSLog("🧪 PowerBox path is writable: %@", isWritable ? "true" : "false")
                    print("🧪 PowerBox path is writable: \(isWritable)")
                } else {
                    // For internal paths, test security-scoped resource access
                    let didAccess = testURL.startAccessingSecurityScopedResource()
                    NSLog("🧪 Test access security-scoped resource: %@", didAccess ? "true" : "false")
                    print("🧪 Test access security-scoped resource: \(didAccess)")

                    if didAccess {
                        let fileManager = FileManager.default
                        let isWritable = fileManager.isWritableFile(atPath: testURL.path)
                        NSLog("🧪 Test path is writable: %@", isWritable ? "true" : "false")
                        print("🧪 Test path is writable: \(isWritable)")
                        testURL.stopAccessingSecurityScopedResource()
                    }
                }
                #else
                // iOS: Test bookmark resolution with empty options (iOS default)
                let testURL = try URL(resolvingBookmarkData: bookmarkData, options: [], bookmarkDataIsStale: &isStale)
                print("🧪 iOS: Test resolve successful: \(testURL.path)")
                print("🧪 Bookmark isStale after creation: \(isStale)")

                if isStale {
                    print("⚠️ Bookmark is stale immediately after creation - this shouldn't happen on iOS")
                }

                // Test security-scoped resource access on iOS
                let didAccess = testURL.startAccessingSecurityScopedResource()
                print("🧪 iOS: Test access security-scoped resource: \(didAccess)")

                if didAccess {
                    let fileManager = FileManager.default
                    let isWritable = fileManager.isWritableFile(atPath: testURL.path)
                    let isReadable = fileManager.isReadableFile(atPath: testURL.path)
                    print("🧪 iOS: Test path readable: \(isReadable), writable: \(isWritable)")
                    testURL.stopAccessingSecurityScopedResource()
                } else {
                    print("⚠️ iOS: Could not access security-scoped resource - bookmark may not preserve access")
                }
                #endif
            } catch {
                print("❌ Test resolve FAILED: \(error.localizedDescription)")
                #if os(macOS)
                NSLog("❌ Test resolve FAILED: %@", error.localizedDescription)
                #endif
            }

            // Store bookmark data
            switch pickerType {
            case .source:
                sourceBookmarkData = bookmarkData
                print("✅ Created \(pickerType.id) bookmark for: \(selectedPath)")
            case .destination:
                destinationBookmarkData = bookmarkData
                print("✅ Created \(pickerType.id) bookmark for: \(selectedPath)")
            case .remoteSource:
                break
            }
        } catch {
            print("❌ Failed to create \(pickerType.id) bookmark: \(error)")
            print("⚠️ Path is still set to: \(selectedPath), but bookmark will be nil")
        }
    }

    private func saveSync() {
        #if os(iOS)
        // On iOS, local paths need a security-scoped bookmark so rclone can access
        // iCloud-evicted files during the sync. Warn the user if one is missing.
        //
        // Photos Backup is exempt: its source is the Photos library (read via PhotosKit),
        // not a filesystem path, so it has a placeholder sourcePath ("Photos Library"),
        // no sourceRemote, and no source bookmark by design. The editor also doesn't show
        // a source picker for it, so validating the source here would raise a warning the
        // user could never clear — permanently blocking saves of any Photos Backup sync.
        var warnings: [String] = []
        if syncType.usesSourcePath && sourceRemote == nil && !sourcePath.isEmpty && sourceBookmarkData == nil {
            warnings.append("Source folder \"\(URL(fileURLWithPath: sourcePath).lastPathComponent)\" has no saved access. Use the folder picker to re-select it.")
        }
        if destinationRemote == nil && !destinationPath.isEmpty && destinationBookmarkData == nil {
            warnings.append("Destination folder \"\(URL(fileURLWithPath: destinationPath).lastPathComponent)\" has no saved access. Use the folder picker to re-select it.")
        }
        if !warnings.isEmpty {
            bookmarkWarningMessage = warnings.joined(separator: "\n\n") + "\n\nThe sync will fail to run until folder access is granted."
            showingBookmarkWarning = true
            return
        }
        #endif
        if let editingSync = editingSync {
            // Check if this sync actually exists in the manager (not a duplicate with new ID)
            let syncExists = syncManager.scheduledSyncs.contains(where: { $0.id == editingSync.id })

            if syncExists {
                // Update existing sync
                var updatedSync = editingSync
                updatedSync.name = name
                updatedSync.sourcePath = sourcePath
                updatedSync.sourceRemote = sourceRemote
                updatedSync.sourceIsFile = sourceIsFile && supportsSingleFileSource
                updatedSync.singleFileDestinationName = composedSingleFileDestinationName
                updatedSync.destinationPath = destinationPath
                updatedSync.destinationRemote = destinationRemote
                updatedSync.syncType = syncType
                updatedSync.triggers = triggers
                updatedSync.notifyOnSuccess = notifyOnSuccess
                updatedSync.notifyOnFailure = notifyOnFailure
                updatedSync.sourceBookmarkData = sourceBookmarkData
                updatedSync.destinationBookmarkData = destinationBookmarkData
                updatedSync.filters = filters
                updatedSync.defaultFilterAction = defaultFilterAction
                updatedSync.maxAge = maxAge.isEmpty ? nil : maxAge
                updatedSync.minAge = minAge.isEmpty ? nil : minAge
                updatedSync.maxSize = maxSize.isEmpty ? nil : maxSize
                updatedSync.minSize = minSize.isEmpty ? nil : minSize
                updatedSync.applyDefaultExcludes = applyDefaultExcludes
                updatedSync.skipSparseFiles = skipSparseFiles
                updatedSync.autoVerifyRestores = autoVerifyRestores
                updatedSync.backupDirEnabled = backupDirEnabled
                updatedSync.backupDirPath = backupDirPath.isEmpty ? nil : backupDirPath
                updatedSync.backupDirUseDateSuffix = backupDirUseDateSuffix
                updatedSync.backupDirSizeLimit = backupDirSizeLimit.isEmpty ? nil : backupDirSizeLimit
                updatedSync.backupDirDateFormat = backupDirDateFormat
                updatedSync.backupDirRetentionDays = periodToDays(backupDirRetentionPeriod)
                // BiSync-specific options
                updatedSync.bisyncMaxDelete = Int(bisyncMaxDelete)
                updatedSync.bisyncCheckSync = bisyncCheckSync
                updatedSync.bisyncResilient = bisyncResilient
                updatedSync.bisyncBackupDir1Enabled = bisyncBackupDir1Enabled
                updatedSync.bisyncBackupDir1Path = bisyncBackupDir1Path.isEmpty ? nil : bisyncBackupDir1Path
                updatedSync.bisyncBackupDir2Enabled = bisyncBackupDir2Enabled
                updatedSync.bisyncBackupDir2Path = bisyncBackupDir2Path.isEmpty ? nil : bisyncBackupDir2Path
                // Photos Backup options
                updatedSync.photosIncludePhotos = photosIncludePhotos
                updatedSync.photosIncludeVideos = photosIncludeVideos
                updatedSync.photosBackupOriginals = photosBackupOriginals
                updatedSync.photosBackupEdited = photosBackupEdited
                updatedSync.photosExportMetadata = photosExportMetadata
                updatedSync.fileChangeDebounceSeconds = periodToSeconds(fileChangeDebounce)
                updatedSync.photosSkipSizeCheck = photosSkipSizeCheck
                updatedSync.photosSyncDeletions = photosSyncDeletions
                updatedSync.useFastList = useFastList
                updatedSync.deleteExcluded = deleteExcluded
                updatedSync.useSizeOnly = useSizeOnly
                updatedSync.modifyWindow = modifyWindow
                updatedSync.ignoreChecksum = ignoreChecksum
                updatedSync.createEmptyDirs = createEmptyDirs
                updatedSync.tpsLimit = Int(tpsLimit) ?? 0
                updatedSync.lowLevelRetries = Int(lowLevelRetries) ?? 0
                updatedSync.rateLimitAbortStrikes = Int(rateLimitAbortStrikes) ?? 0
                updatedSync.deleteGuardPolicy = composedDeleteGuardPolicy
                updatedSync.oneFileSystem = oneFileSystem
                updatedSync.linksMode = linksMode
                updatedSync.honorExcludeFromBackupAttr = honorExcludeFromBackupAttr
                updatedSync.followExternalSymlinks = followExternalSymlinks
                updatedSync.evictMaterializedICloudFiles = evictMaterializedICloudFiles
                syncManager.updateScheduledSync(updatedSync)
            } else {
                // This is a duplicate or new sync - add it
                var sync = ScheduledSync(
                    id: editingSync.id, // Use the existing ID from the duplicate
                    name: name,
                    sourcePath: sourcePath,
                    sourceRemote: sourceRemote,
                    destinationPath: destinationPath,
                    destinationRemote: destinationRemote,
                    syncType: syncType,
                    triggers: triggers,
                    isEnabled: editingSync.isEnabled,
                    notifyOnSuccess: notifyOnSuccess,
                    notifyOnFailure: notifyOnFailure,
                    lastRunDate: nil,
                    lastRunStatus: nil,
                    createdDate: Date(),
                    sourceBookmarkData: sourceBookmarkData,
                    destinationBookmarkData: destinationBookmarkData,
                    filters: filters,
                    defaultFilterAction: defaultFilterAction,
                    maxAge: maxAge.isEmpty ? nil : maxAge,
                    minAge: minAge.isEmpty ? nil : minAge,
                    maxSize: maxSize.isEmpty ? nil : maxSize,
                    minSize: minSize.isEmpty ? nil : minSize,
                    applyDefaultExcludes: applyDefaultExcludes,
                    skipSparseFiles: skipSparseFiles,
                    backupDirEnabled: backupDirEnabled,
                    backupDirPath: backupDirPath.isEmpty ? nil : backupDirPath,
                    backupDirUseDateSuffix: backupDirUseDateSuffix,
                    backupDirSizeLimit: backupDirSizeLimit.isEmpty ? nil : backupDirSizeLimit,
                    backupDirDateFormat: backupDirDateFormat,
                    backupDirRetentionDays: periodToDays(backupDirRetentionPeriod),
                    deleteGuardPolicy: composedDeleteGuardPolicy,
                    bisyncMaxDelete: Int(bisyncMaxDelete),
                    bisyncCheckSync: bisyncCheckSync,
                    bisyncResilient: bisyncResilient,
                    bisyncBackupDir1Enabled: bisyncBackupDir1Enabled,
                    bisyncBackupDir1Path: bisyncBackupDir1Path.isEmpty ? nil : bisyncBackupDir1Path,
                    bisyncBackupDir2Enabled: bisyncBackupDir2Enabled,
                    bisyncBackupDir2Path: bisyncBackupDir2Path.isEmpty ? nil : bisyncBackupDir2Path,
                    photosIncludePhotos: photosIncludePhotos,
                    photosIncludeVideos: photosIncludeVideos,
                    photosBackupOriginals: photosBackupOriginals,
                    photosBackupEdited: photosBackupEdited,
                    photosExportMetadata: photosExportMetadata,
                    fileChangeDebounceSeconds: periodToSeconds(fileChangeDebounce),
                    photosSkipSizeCheck: photosSkipSizeCheck,
                    photosSyncDeletions: photosSyncDeletions,
                    useFastList: useFastList,
                    deleteExcluded: deleteExcluded,
                    useSizeOnly: useSizeOnly,
                    modifyWindow: modifyWindow,
                    ignoreChecksum: ignoreChecksum,
                    createEmptyDirs: createEmptyDirs,
                    tpsLimit: Int(tpsLimit) ?? 0,
                    lowLevelRetries: Int(lowLevelRetries) ?? 0,
                    rateLimitAbortStrikes: Int(rateLimitAbortStrikes) ?? 0,
                    oneFileSystem: oneFileSystem,
                    linksMode: linksMode,
                    honorExcludeFromBackupAttr: honorExcludeFromBackupAttr,
                    followExternalSymlinks: followExternalSymlinks,
                    evictMaterializedICloudFiles: evictMaterializedICloudFiles
                )
                // Set after construction, not as another initializer argument:
                // that call is already at the type-checker's limit and one more
                // parameter tipped it into "unable to type-check this
                // expression in reasonable time".
                sync.autoVerifyRestores = autoVerifyRestores
                sync.sourceIsFile = sourceIsFile && supportsSingleFileSource
                sync.singleFileDestinationName = composedSingleFileDestinationName
                syncManager.addScheduledSync(sync)
            }
        } else {
            // Add new sync
            var sync = ScheduledSync(
                id: UUID(),
                name: name,
                sourcePath: sourcePath,
                sourceRemote: sourceRemote,
                destinationPath: destinationPath,
                destinationRemote: destinationRemote,
                syncType: syncType,
                triggers: triggers,
                isEnabled: true,
                notifyOnSuccess: notifyOnSuccess,
                notifyOnFailure: notifyOnFailure,
                sourceBookmarkData: sourceBookmarkData,
                destinationBookmarkData: destinationBookmarkData,
                filters: filters,
                defaultFilterAction: defaultFilterAction,
                maxAge: maxAge.isEmpty ? nil : maxAge,
                minAge: minAge.isEmpty ? nil : minAge,
                maxSize: maxSize.isEmpty ? nil : maxSize,
                minSize: minSize.isEmpty ? nil : minSize,
                applyDefaultExcludes: applyDefaultExcludes,
                skipSparseFiles: skipSparseFiles,
                backupDirEnabled: backupDirEnabled,
                backupDirPath: backupDirPath.isEmpty ? nil : backupDirPath,
                backupDirUseDateSuffix: backupDirUseDateSuffix,
                backupDirSizeLimit: backupDirSizeLimit.isEmpty ? nil : backupDirSizeLimit,
                backupDirDateFormat: backupDirDateFormat,
                backupDirRetentionDays: periodToDays(backupDirRetentionPeriod),
                deleteGuardPolicy: composedDeleteGuardPolicy,
                bisyncMaxDelete: Int(bisyncMaxDelete),
                bisyncCheckSync: bisyncCheckSync,
                bisyncResilient: bisyncResilient,
                bisyncBackupDir1Enabled: bisyncBackupDir1Enabled,
                bisyncBackupDir1Path: bisyncBackupDir1Path.isEmpty ? nil : bisyncBackupDir1Path,
                bisyncBackupDir2Enabled: bisyncBackupDir2Enabled,
                bisyncBackupDir2Path: bisyncBackupDir2Path.isEmpty ? nil : bisyncBackupDir2Path,
                photosIncludePhotos: photosIncludePhotos,
                photosIncludeVideos: photosIncludeVideos,
                photosBackupOriginals: photosBackupOriginals,
                photosBackupEdited: photosBackupEdited,
                photosExportMetadata: photosExportMetadata,
                fileChangeDebounceSeconds: periodToSeconds(fileChangeDebounce),
                photosSkipSizeCheck: photosSkipSizeCheck,
                photosSyncDeletions: photosSyncDeletions,
                useFastList: useFastList,
                deleteExcluded: deleteExcluded,
                useSizeOnly: useSizeOnly,
                modifyWindow: modifyWindow,
                ignoreChecksum: ignoreChecksum,
                createEmptyDirs: createEmptyDirs,
                tpsLimit: Int(tpsLimit) ?? 0,
                lowLevelRetries: Int(lowLevelRetries) ?? 0,
                rateLimitAbortStrikes: Int(rateLimitAbortStrikes) ?? 0,
                oneFileSystem: oneFileSystem,
                linksMode: linksMode,
                honorExcludeFromBackupAttr: honorExcludeFromBackupAttr,
                followExternalSymlinks: followExternalSymlinks,
                evictMaterializedICloudFiles: evictMaterializedICloudFiles
            )
            // Set after construction: that initializer is already at the
            // type-checker's limit and one more argument tips it over.
            sync.autoVerifyRestores = autoVerifyRestores
            sync.sourceIsFile = sourceIsFile && supportsSingleFileSource
            sync.singleFileDestinationName = composedSingleFileDestinationName
            syncManager.addScheduledSync(sync)
        }
        dismiss()
    }

    private func getDateFormatPreview() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = backupDirDateFormat
        return formatter.string(from: formOpenedDate)
    }

    /// Converts a period string (e.g., "30d", "1w", "2M") to number of days
    private func periodToDays(_ period: String) -> Int? { ScheduledSyncFormLogic.periodToDays(period) }

    /// Converts a period string (e.g., "5m", "1h", "30s") to seconds
    private func periodToSeconds(_ period: String) -> Double { ScheduledSyncFormLogic.periodToSeconds(period) }

    /// Converts seconds to a compact period string for RcloneValuePicker (e.g., "5m", "1h")
    private func secondsToPeriod(_ seconds: Double) -> String { ScheduledSyncFormLogic.secondsToPeriod(seconds) }

    // MARK: - Photos Authorization

    private var photosAuthorizationStatusText: String {
        ScheduledSyncFormLogic.photosAuthorizationText(photosAuthorizationStatus)
    }

    private var photosAuthorizationStatusColor: Color {
        switch photosAuthorizationStatus {
        case .authorized, .limited:
            return .green
        case .denied, .restricted:
            return .red
        case .notDetermined:
            return .secondary
        @unknown default:
            return .secondary
        }
    }

    private func checkPhotosAuthorization() {
        photosAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    private func requestPhotosAccess() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                photosAuthorizationStatus = status
            }
        }
    }

    private func openPhotosSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}


struct TriggerPickerView: View {
    @Binding var triggers: [SyncTrigger]
    let syncType: ScheduledSync.SyncType
    let sourceRemote: String?
    @Binding var fileChangeDebounce: String
    let editingIndex: Int?
    @Environment(\.dismiss) private var dismiss

    @State private var selectedTriggerType: TriggerType = .timeInterval
    @State private var timeIntervalHours = "0"
    @State private var timeIntervalMinutes = "60"
    @State private var timeIntervalPeriod = "60m" // RcloneValuePicker format

    private var isEditing: Bool { editingIndex != nil }

    init(triggers: Binding<[SyncTrigger]>, syncType: ScheduledSync.SyncType = .sync, sourceRemote: String? = nil, fileChangeDebounce: Binding<String> = .constant("5m"), editingIndex: Int? = nil) {
        self._triggers = triggers
        self.syncType = syncType
        self.sourceRemote = sourceRemote
        self._fileChangeDebounce = fileChangeDebounce
        self.editingIndex = editingIndex

        // Pre-populate form state from the trigger being edited
        if let idx = editingIndex, idx < triggers.wrappedValue.count {
            let trigger = triggers.wrappedValue[idx]
            switch trigger {
            case .timeInterval(let hours, let minutes, _):
                let totalMinutes = hours * 60 + minutes
                let period = ScheduledSyncFormLogic.minutesToPeriod(totalMinutes)
                self._timeIntervalPeriod = State(initialValue: period)
                self._selectedTriggerType = State(initialValue: .timeInterval)
            #if os(macOS)
            case .volumeMount:
                self._selectedTriggerType = State(initialValue: .volumeMount)
            case .fileChange:
                self._selectedTriggerType = State(initialValue: .fileChange)
            #endif
            default:
                break
            }
        }
    }

    /// Whether the "On File Change" trigger is applicable for this sync's source
    private var canUseFileChangeTrigger: Bool {
        #if os(macOS)
        // Photos Backup: always watchable via PHPhotoLibraryChangeObserver
        if syncType == .photosBackup { return true }
        // Local source only — remote sources can't be watched
        return sourceRemote == nil
        #else
        return false
        #endif
    }

    enum TriggerType: String, CaseIterable {
        case timeInterval = "Time Interval"
        #if os(macOS)
        case volumeMount = "When Volume Mounts"
        case fileChange = "On File Change"
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    #if os(macOS)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Trigger Type")
                            .font(.headline)
                        Picker("", selection: $selectedTriggerType) {
                            ForEach(TriggerType.allCases.filter { type in
                                type != .fileChange || canUseFileChangeTrigger
                            }, id: \.self) { type in
                                Text(type.rawValue).tag(type)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    .padding(.vertical, 8)
                    #else
                    Picker("Trigger Type", selection: $selectedTriggerType) {
                        ForEach(TriggerType.allCases, id: \.self) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)
                    #endif
                }

                if selectedTriggerType == .timeInterval {
                    Section {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Repeat Every")
                                .font(.headline)

                            HStack(spacing: 12) {
                                Image(systemName: "clock")
                                    .foregroundColor(.accentColor)
                                    .font(.title2)

                                RcloneValuePicker(
                                    label: "",
                                    type: .time,
                                    value: $timeIntervalPeriod,
                                    placeholder: ""
                                )
                            }

                            #if os(iOS)
                            Text("Background sync will run when the app is not active. iOS may delay or skip syncs based on system conditions.")
                                .font(.caption2)
                                .foregroundColor(.orange)
                            #endif
                        }
                        .padding(.vertical, 8)
                    }
                }

                #if os(macOS)
                if selectedTriggerType == .volumeMount {
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Automatic Trigger", systemImage: "externaldrive.fill")
                                .font(.headline)

                            Text("The sync will automatically run when all required external volumes are mounted.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            Text("Only applies if the source and/or destination are on external drives (/Volumes/).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                }

                if selectedTriggerType == .fileChange {
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("Real-Time Change Detection", systemImage: "eye.fill")
                                .font(.headline)

                            if syncType == .photosBackup {
                                Text("The sync will run automatically whenever new photos or videos are added or edited in your Photos library.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)

                                Text("Uses Apple's PHPhotoLibraryChangeObserver — no polling, no battery drain.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("The sync will run automatically within a few seconds of any file change in the source folder, including sub-folders.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)

                                Text("Uses macOS FSEvents — sandbox-compliant and efficient. Only works with local source folders.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)

                                Divider()

                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Debounce")
                                            .font(.subheadline)
                                        Text("Wait this long after the last change before syncing")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    RcloneValuePicker(
                                        label: "",
                                        type: .time,
                                        value: $fileChangeDebounce,
                                        placeholder: "5"
                                    )
                                }
                            }

                            Text("Combine with a Time Interval trigger as a fallback for changes that occur while the app is not running.")
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                        .padding(.vertical, 8)
                    }
                }
                #endif
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle(isEditing ? "Edit Trigger" : "Add Trigger")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Add") {
                        addTrigger()
                        dismiss()
                    }
                    .disabled(!canAddTrigger)
                }
            }
        }
    }

    private var canAddTrigger: Bool {
        switch selectedTriggerType {
        case .timeInterval:
            return periodToMinutes(timeIntervalPeriod) > 0
        #if os(macOS)
        case .volumeMount:
            return true
        case .fileChange:
            return canUseFileChangeTrigger
        #endif
        }
    }

    /// Converts a period string (e.g., "30m", "1h", "2d") to total minutes
    private func periodToMinutes(_ period: String) -> Int { ScheduledSyncFormLogic.periodToMinutes(period) }

    private func addTrigger() {
        let newTrigger: SyncTrigger
        switch selectedTriggerType {
        case .timeInterval:
            newTrigger = ScheduledSyncFormLogic.intervalTrigger(forPeriod: timeIntervalPeriod)
        #if os(macOS)
        case .volumeMount:
            newTrigger = .volumeMount
        case .fileChange:
            newTrigger = .fileChange
        #endif
        }

        if let idx = editingIndex, idx < triggers.count {
            triggers[idx] = newTrigger
        } else {
            triggers.append(newTrigger)
        }
    }
}

#if os(iOS)
// iOS Folder Picker that properly shows folder selection UI
struct FolderPickerView: UIViewControllerRepresentable {
    let onFolderPicked: (URL?) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        return Coordinator(self)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: FolderPickerView

        init(_ parent: FolderPickerView) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onFolderPicked(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onFolderPicked(nil)
        }
    }
}
#endif

#Preview {
    AddScheduledSyncView(editingSync: nil)
        .environmentObject(RcloneManager())
}
