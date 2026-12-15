//
//  SyncConfigBackup.swift
//  Enter Space
//
//  Backup and restore scheduled sync configurations
//

import Foundation

/// Service for backing up and restoring scheduled sync configurations.
///
/// `@unchecked Sendable`: a process-wide singleton whose only mutable state is
/// the auto-backup queue slot (`pendingBackupSyncs` / `backupDrainScheduled`),
/// and both are only ever touched while holding `backupLock`. Everything else
/// is immutable `let`.
final class SyncConfigBackup: @unchecked Sendable {
    static let shared = SyncConfigBackup()

    private let backupFileName = "enter-space-sync-config.json"
    private let iCloudContainerID = "iCloud.com.blainemiller.ReSpace"
    private let iCloudBackupFolder = "SyncConfigBackups"

    /// Export all scheduled syncs to JSON data
    /// - Returns: JSON data representing all sync configurations
    func exportSyncs() async throws -> Data {
        let syncs = await MainActor.run { ScheduledSyncManager.shared.scheduledSyncs }

        let backup = SyncConfigBackupData(
            version: 1,
            exportDate: Date(),
            deviceId: DeviceIdentifier.shared.id,
            deviceName: DeviceIdentifier.shared.deviceName,
            syncs: syncs
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        return try encoder.encode(backup)
    }

    /// Import syncs from JSON data
    /// - Parameters:
    ///   - data: JSON data containing sync configurations
    ///   - mergeStrategy: How to handle existing syncs with same ID
    /// - Returns: Number of syncs imported
    @MainActor
    func importSyncs(from data: Data, mergeStrategy: MergeStrategy = .skipExisting) throws -> ImportResult {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let backup = try decoder.decode(SyncConfigBackupData.self, from: data)

        var imported = 0
        var skipped = 0
        var replaced = 0

        let existingIds = Set(ScheduledSyncManager.shared.scheduledSyncs.map { $0.id })

        for sync in backup.syncs {
            if existingIds.contains(sync.id) {
                switch mergeStrategy {
                case .skipExisting:
                    skipped += 1
                case .replaceExisting:
                    ScheduledSyncManager.shared.updateScheduledSync(sync)
                    replaced += 1
                case .createNew:
                    var newSync = createSyncWithNewId(from: sync)
                    newSync.name = sync.name + " (Restored)"
                    ScheduledSyncManager.shared.addScheduledSync(newSync)
                    imported += 1
                }
            } else {
                ScheduledSyncManager.shared.addScheduledSync(sync)
                imported += 1
            }
        }

        return ImportResult(
            totalInBackup: backup.syncs.count,
            imported: imported,
            skipped: skipped,
            replaced: replaced,
            backupDate: backup.exportDate,
            sourceDeviceId: backup.deviceId,
            sourceDeviceName: backup.deviceName
        )
    }

    // MARK: - iCloud Documents Auto-Backup

    /// Returns the iCloud Documents directory for this app, if available
    private func iCloudDocumentsURL() -> URL? {
        guard let containerURL = FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainerID) else {
            print("☁️ [SyncConfigBackup] iCloud container not available")
            return nil
        }
        return containerURL.appendingPathComponent("Documents").appendingPathComponent(iCloudBackupFolder)
    }

    /// Serial pipeline for the iCloud auto-backup, plus the single queued
    /// payload waiting behind the in-flight write.
    ///
    /// This used to fire an unbounded `Task.detached` per call. Every save
    /// spawned one, each capturing a full copy of the sync config and holding
    /// it — plus its pretty-printed JSON — for as long as the iCloud write
    /// took. iCloud writes are slow (the 17.8 GB sample caught them parked in
    /// `_URLForReplacingItemAtURL`, `mkdir` and `fsctl` for tens of samples at
    /// a time), and a busy file-change watcher calls this per debounce window,
    /// so the tasks piled up faster than they drained. Now: at most one write
    /// in flight and at most one payload queued, newest wins — a backup that
    /// is already obsolete before it starts is simply dropped.
    private let backupQueue = DispatchQueue(label: "com.blainemiller.ReSpace.SyncConfigBackup",
                                            qos: .utility)
    private let backupLock = NSLock()
    private var pendingBackupSyncs: [ScheduledSync]?
    private var backupDrainScheduled = false

    /// Automatically backup sync configs to iCloud Documents.
    /// Called after every sync save. Stores per-device backup files.
    @MainActor func autoBackupToICloud() {
        #if DEBUG
        // Unit tests that drive the manager install throwaway stores; they must
        // not write their fixture syncs over the owner's iCloud backup.
        if SharedData.testStoresOverride != nil { return }
        #endif
        // Capture syncs on the calling thread (expected to be MainActor)
        let syncs = ScheduledSyncManager.shared.scheduledSyncs

        backupLock.lock()
        // Newest payload supersedes anything already queued but not yet written.
        pendingBackupSyncs = syncs
        let alreadyDraining = backupDrainScheduled
        backupDrainScheduled = true
        backupLock.unlock()

        guard !alreadyDraining else { return }

        // Run all iCloud file I/O off the main thread to prevent UI deadlock.
        // FileManager.url(forUbiquityContainerIdentifier:) and iCloud file writes
        // can block for seconds when iCloud is slow or syncing.
        backupQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.backupLock.lock()
                guard let next = self.pendingBackupSyncs else {
                    self.backupDrainScheduled = false
                    self.backupLock.unlock()
                    return
                }
                self.pendingBackupSyncs = nil
                self.backupLock.unlock()

                self.writeBackupToICloud(next)
            }
        }
    }

    /// One iCloud backup write. Always called on `backupQueue`.
    private func writeBackupToICloud(_ syncs: [ScheduledSync]) {
        do {
            let backup = SyncConfigBackupData(
                version: 1,
                exportDate: Date(),
                deviceId: DeviceIdentifier.shared.id,
                deviceName: DeviceIdentifier.shared.deviceName,
                syncs: syncs
            )

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(backup)

            guard let iCloudDir = iCloudDocumentsURL() else { return }

            // Ensure directory exists
            try FileManager.default.createDirectory(at: iCloudDir, withIntermediateDirectories: true)

            // File named by device ID so each device has its own backup
            let deviceId = DeviceIdentifier.shared.id
            let fileName = "sync-config-\(deviceId).json"
            let fileURL = iCloudDir.appendingPathComponent(fileName)

            try data.write(to: fileURL, options: .atomic)
            print("☁️ [SyncConfigBackup] Auto-backed up \(syncs.count) syncs to iCloud Documents")
        } catch {
            print("☁️ [SyncConfigBackup] Auto-backup failed: \(error.localizedDescription)")
        }
    }

    /// List all available backup files in iCloud Documents (from all devices)
    func listICloudBackups() -> [ICloudBackupInfo] {
        guard let iCloudDir = iCloudDocumentsURL() else { return [] }

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: iCloudDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: .skipsHiddenFiles
        ) else { return [] }

        var backups: [ICloudBackupInfo] = []

        for fileURL in contents where fileURL.pathExtension == "json" {
            guard let data = try? Data(contentsOf: fileURL) else { continue }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            guard let backup = try? decoder.decode(SyncConfigBackupData.self, from: data) else { continue }

            let resources = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])

            backups.append(ICloudBackupInfo(
                fileURL: fileURL,
                deviceId: backup.deviceId ?? "unknown",
                deviceName: backup.deviceName ?? "Unknown Device",
                exportDate: backup.exportDate,
                syncCount: backup.syncs.count,
                fileSize: Int64(resources?.fileSize ?? 0),
                isCurrentDevice: backup.deviceId == DeviceIdentifier.shared.id
            ))
        }

        return backups.sorted { $0.exportDate > $1.exportDate }
    }

    /// Restore from a specific iCloud backup file
    @MainActor
    func restoreFromICloudBackup(_ backup: ICloudBackupInfo, mergeStrategy: MergeStrategy = .createNew) throws -> ImportResult {
        let data = try Data(contentsOf: backup.fileURL)
        return try importSyncs(from: data, mergeStrategy: mergeStrategy)
    }

    // MARK: - Local / Remote (existing methods)

    func saveToLocal(path: String) async throws {
        let data = try await exportSyncs()
        let url = URL(fileURLWithPath: path).appendingPathComponent(backupFileName)
        try data.write(to: url)
    }

    func saveToRemote(remote: String, path: String) async throws {
        let data = try await exportSyncs()

        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent(backupFileName)
        try data.write(to: tempFile)

        defer {
            try? FileManager.default.removeItem(at: tempFile)
        }

        let remotePath = path.isEmpty ? backupFileName : "\(path)/\(backupFileName)"
        try await DirectRcloneInterface.shared.uploadFile(
            localPath: tempFile.path,
            remote: remote,
            remotePath: remotePath
        )
    }

    func loadFromLocal(path: String) throws -> Data {
        let url: URL
        if path.hasSuffix(".json") {
            url = URL(fileURLWithPath: path)
        } else {
            url = URL(fileURLWithPath: path).appendingPathComponent(backupFileName)
        }
        return try Data(contentsOf: url)
    }

    func loadFromRemote(remote: String, path: String) async throws -> Data {
        let remotePath = path.hasSuffix(".json") ? path : "\(path)/\(backupFileName)"

        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent("restore-\(UUID().uuidString).json")

        try await DirectRcloneInterface.shared.downloadFile(
            remote: remote,
            remotePath: remotePath,
            localPath: tempFile.path
        )

        defer {
            try? FileManager.default.removeItem(at: tempFile)
        }

        return try Data(contentsOf: tempFile)
    }

    // MARK: - Private Helpers

    private func createSyncWithNewId(from sync: ScheduledSync) -> ScheduledSync {
        guard let data = try? JSONEncoder().encode(sync),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return sync
        }

        json["id"] = UUID().uuidString

        guard let newData = try? JSONSerialization.data(withJSONObject: json),
              let newSync = try? JSONDecoder().decode(ScheduledSync.self, from: newData) else {
            return sync
        }

        return newSync
    }

    // MARK: - Types

    enum MergeStrategy {
        case skipExisting
        case replaceExisting
        case createNew
    }

    struct ImportResult {
        let totalInBackup: Int
        let imported: Int
        let skipped: Int
        let replaced: Int
        let backupDate: Date
        let sourceDeviceId: String?
        let sourceDeviceName: String?

        var summary: String {
            var parts: [String] = []
            if imported > 0 { parts.append("\(imported) imported") }
            if skipped > 0 { parts.append("\(skipped) skipped") }
            if replaced > 0 { parts.append("\(replaced) replaced") }
            return parts.joined(separator: ", ")
        }
    }

    struct ICloudBackupInfo: Identifiable {
        let fileURL: URL
        let deviceId: String
        let deviceName: String
        let exportDate: Date
        let syncCount: Int
        let fileSize: Int64
        let isCurrentDevice: Bool

        var id: String { deviceId }
    }
}

/// Wrapper struct for backup file with metadata
struct SyncConfigBackupData: Codable {
    let version: Int
    let exportDate: Date
    let deviceId: String?
    let deviceName: String?
    let syncs: [ScheduledSync]

    init(version: Int, exportDate: Date, deviceId: String? = nil, deviceName: String? = nil, syncs: [ScheduledSync]) {
        self.version = version
        self.exportDate = exportDate
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.syncs = syncs
    }
}
