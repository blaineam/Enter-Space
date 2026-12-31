//
//  TimePortalIntents.swift
//  Enter Space
//
//  Time Portal recovery from Shortcuts. Matches the in-app semantics:
//  versions come from rclone backup-dir snapshots (per-remote Time Portal
//  versioning config and/or scheduled-sync backup directories), and
//  restores go through the same DirectRclone/RestoreService paths the
//  Time Portal UI uses — including the safety backup of the current copy
//  before an in-place restore.
//

import Foundation
import AppIntents

struct RecoverFromDateIntent: AppIntent {
    static var title: LocalizedStringResource = "Recover From Date"
    static var description = IntentDescription(
        "Restores a file — or a whole folder — to how it looked at (or closest before) a date, using Time Portal version history. The current copy is preserved as a new version first.",
        categoryName: "Time Portal"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "File Path", description: "Path to the file to recover, e.g. Photos/sunset.heic. Leave empty to recover a whole folder instead.")
    var filePath: String?

    @Parameter(title: "Folder Path", description: "Path to the folder to recover, e.g. Photos/2025. Leave empty to recover a single file instead.")
    var folderPath: String?

    @Parameter(title: "Date", description: "Recover the newest version at or before this date.")
    var date: Date

    static var parameterSummary: some ParameterSummary {
        Summary("Recover from \(\.$remote) as of \(\.$date)") {
            \.$filePath
            \.$folderPath
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity?> & ProvidesDialog {
        try IntentPlan.require()
        try IntentLockdown.require(remote.id)
        try await IntentServices.fileOps.ensureReady()

        let fp = OfflinePin.normalize(filePath ?? "")
        let dp = OfflinePin.normalize(folderPath ?? "")
        if !fp.isEmpty {
            let (recovered, dialog) = try await recoverFile(remote: remote.id, path: fp)
            return .result(value: recovered, dialog: dialog)
        }
        if !dp.isEmpty {
            let dialog = try await recoverFolder(remote: remote.id, path: dp)
            return .result(value: nil, dialog: dialog)
        }
        throw EnterSpaceIntentError.message("Enter a file path or a folder path to recover.")
    }

    // MARK: File recovery

    private func recoverFile(remote: String, path: String) async throws -> (FileEntity, IntentDialog) {
        let name = (path as NSString).lastPathComponent
        // Same discovery the Time Portal file timeline uses: walk the
        // remote's versioning/backup dirs for versions of this exact path.
        let versions = try await Task.detached(priority: .userInitiated) {
            try DirectRcloneInterface.shared.discoverFileVersionsSync(
                remote: remote, filePath: path)
        }.value

        guard !versions.isEmpty else {
            throw EnterSpaceIntentError.message(
                "No Time Portal versions found for \(name). Versions exist only after edits/deletes on sources with versioning enabled, or in scheduled-sync backup folders.")
        }
        guard let version = versions
            .filter({ $0.timestamp <= date })
            .max(by: { $0.timestamp < $1.timestamp }) else {
            let oldest = versions.min(by: { $0.timestamp < $1.timestamp })!
            throw EnterSpaceIntentError.message(
                "No version of \(name) exists at or before that date. The oldest version is from \(oldest.formattedTimestamp).")
        }

        // In-place restore with safety backup — identical to the Time
        // Portal's "Restore" button.
        _ = try await RestoreService.shared.restoreInPlace(version: version, remote: remote)

        let recovered = FileEntity.adHoc(
            remote: remote, path: path,
            size: version.size, modificationDate: version.timestamp,
            sources: SpotlightIndexManager.discoverSources())
        return (
            recovered,
            IntentDialog("Restored \(name) to the version from \(version.formattedTimestamp).")
        )
    }

    // MARK: Folder recovery

    private func recoverFolder(remote: String, path: String) async throws -> IntentDialog {
        let name = path.isEmpty ? RemoteEntity.cleanDisplayName(remote) : (path as NSString).lastPathComponent
        guard let config = SharedData.versioningConfig(for: remote), config.enabled else {
            throw EnterSpaceIntentError.message(
                "Time Portal versioning isn't enabled for \(RemoteEntity.cleanDisplayName(remote)). Enable it in the app to recover whole folders.")
        }

        let snapshots = try await VersionDiscoveryService.shared.discoverSnapshots(
            remote: remote, folderPath: path, config: config)
        guard !snapshots.isEmpty else {
            throw EnterSpaceIntentError.message(
                "No Time Portal snapshots found for \(name).")
        }
        guard let snapshot = snapshots
            .filter({ $0.timestamp <= date })
            .max(by: { $0.timestamp < $1.timestamp }) else {
            let oldest = snapshots.min(by: { $0.timestamp < $1.timestamp })!
            throw EnterSpaceIntentError.message(
                "No snapshot of \(name) exists at or before that date. The oldest snapshot is from \(oldest.formattedTimestamp).")
        }

        let operations = try await RestoreService.shared.restoreEntireFolder(
            snapshot: snapshot, remote: remote, folderPath: path)
        let restored = operations.filter { $0.status == .completed }.count
        return IntentDialog(
            "Restored \(name) from the \(snapshot.formattedTimestamp) snapshot (\(restored) item\(restored == 1 ? "" : "s")).")
    }
}
