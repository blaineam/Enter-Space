//
//  SyncIntents.swift
//  Enter Space
//
//  Programmatic ScheduledSync creation from Shortcuts. Combined with
//  Run Scheduled Sync, Shortcuts automations give users time / location /
//  Focus / charger triggers for free: create the sync once, then run it
//  from any automation.
//
//  The new sync is created with the `.appIntent` trigger (the model's
//  existing "run from Shortcuts" trigger) — interval/volume/file-change
//  triggers remain something to configure in the app's full editor.
//

import Foundation
import AppIntents

// MARK: - Sync type enum

enum SyncTypeAppEnum: String, AppEnum {
    case copy
    case sync
    case move
    case bisync

    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Sync Type")

    static var caseDisplayRepresentations: [SyncTypeAppEnum: DisplayRepresentation] = [
        .copy: "Copy (one-way, never deletes)",
        .sync: "Sync (one-way, mirrors deletions)",
        .move: "Move (deletes source after transfer)",
        .bisync: "BiSync (two-way)"
    ]

    var modelType: ScheduledSync.SyncType {
        switch self {
        case .copy: return .copy
        case .sync: return .sync
        case .move: return .move
        case .bisync: return .bisync
        }
    }
}

// MARK: - Pure builder (unit-testable without the manager)

enum ScheduledSyncIntentBuilder {
    /// Build the ScheduledSync model for the intent's parameters. Pure —
    /// no persistence, no manager. Trigger is `.appIntent` so the new sync
    /// is runnable from Shortcuts (and the app's Run button) immediately.
    static func makeSync(
        name: String,
        type: ScheduledSync.SyncType,
        sourceRemote: String,
        sourcePath: String,
        destinationRemote: String,
        destinationPath: String
    ) throws -> ScheduledSync {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw EnterSpaceIntentError.message("The sync needs a name.")
        }
        let src = OfflinePin.normalize(sourcePath)
        let dst = OfflinePin.normalize(destinationPath)
        guard !(sourceRemote == destinationRemote && src == dst) else {
            throw EnterSpaceIntentError.message("Source and destination are the same folder.")
        }
        return ScheduledSync(
            name: cleanName,
            sourcePath: src,
            sourceRemote: sourceRemote,
            destinationPath: dst,
            destinationRemote: destinationRemote,
            syncType: type,
            triggers: [.appIntent],
            isEnabled: true
        )
    }
}

// MARK: - Create Scheduled Sync

struct CreateScheduledSyncIntent: AppIntent {
    static var title: LocalizedStringResource = "Create Scheduled Sync"
    static var description = IntentDescription(
        "Creates a new sync between two folders. Pair it with Run Scheduled Sync in a Shortcuts automation to trigger it on a schedule, at a location, in a Focus, and more.",
        categoryName: "Sync"
    )

    @Parameter(title: "Name")
    var name: String

    @Parameter(title: "Type", default: .copy)
    var type: SyncTypeAppEnum

    @Parameter(title: "Source Storage")
    var sourceRemote: RemoteEntity

    @Parameter(title: "Source Path", description: "Folder or file path within the source, e.g. Photos/2025. Leave empty for the whole source.")
    var sourcePath: String?

    @Parameter(title: "Destination Storage")
    var destinationRemote: RemoteEntity

    @Parameter(title: "Destination Path", description: "Folder path within the destination. Leave empty for its root.")
    var destinationPath: String?

    @Parameter(title: "Enabled", default: true)
    var enabled: Bool

    @Parameter(title: "Notify on Success", default: false)
    var notifyOnSuccess: Bool

    @Parameter(title: "Notify on Failure", default: true)
    var notifyOnFailure: Bool

    @Parameter(title: "Only Files Larger Than", description: "e.g. 1K, 10M — skips smaller files.")
    var minSize: String?

    @Parameter(title: "Only Files Smaller Than", description: "e.g. 100M, 1G — skips larger files.")
    var maxSize: String?

    @Parameter(title: "Only Files Older Than", description: "e.g. 1h, 30d.")
    var minAge: String?

    @Parameter(title: "Only Files Newer Than", description: "e.g. 1.5h, 7d.")
    var maxAge: String?

    @Parameter(title: "Keep Backup Versions at Destination", default: false)
    var keepBackups: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Create \(\.$type) sync \(\.$name) from \(\.$sourceRemote) to \(\.$destinationRemote)") {
            \.$sourcePath
            \.$destinationPath
            \.$enabled
            \.$notifyOnSuccess
            \.$notifyOnFailure
            \.$minSize
            \.$maxSize
            \.$minAge
            \.$maxAge
            \.$keepBackups
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<ScheduledSyncEntity> & ProvidesDialog {
        try IntentPlan.require()
        // A new sync could carry a locked remote's files somewhere open.
        try IntentLockdown.require(sourceRemote.id, destinationRemote.id)
        var sync = try ScheduledSyncIntentBuilder.makeSync(
            name: name,
            type: type.modelType,
            sourceRemote: sourceRemote.id,
            sourcePath: sourcePath ?? "",
            destinationRemote: destinationRemote.id,
            destinationPath: destinationPath ?? ""
        )
        sync.isEnabled = enabled
        sync.notifyOnSuccess = notifyOnSuccess
        sync.notifyOnFailure = notifyOnFailure
        sync.minSize = Self.cleaned(minSize)
        sync.maxSize = Self.cleaned(maxSize)
        sync.minAge = Self.cleaned(minAge)
        sync.maxAge = Self.cleaned(maxAge)
        sync.backupDirEnabled = keepBackups
        ScheduledSyncManager.shared.addScheduledSync(sync)
        return .result(
            value: ScheduledSyncEntity(sync: sync),
            dialog: "Created sync “\(sync.name)”. Run it any time with Run Scheduled Sync.")
    }

    /// Trim a free-text option to nil when blank.
    private static func cleaned(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
