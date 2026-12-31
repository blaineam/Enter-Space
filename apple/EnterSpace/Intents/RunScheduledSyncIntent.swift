//
//  RunScheduledSyncIntent.swift
//  Enter Space
//
//  App Intent for running scheduled syncs via Shortcuts
//

import Foundation
import AppIntents

@available(iOS 16.0, macOS 13.0, *)
struct RunScheduledSyncIntent: AppIntent {
    static var title: LocalizedStringResource = "Run Scheduled Sync"
    static var description = IntentDescription("Run a scheduled sync operation")

    @Parameter(title: "Sync")
    var sync: ScheduledSyncEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentPlan.require()
        let manager = ScheduledSyncManager.shared

        // If no sync provided, list available syncs
        guard let syncEntity = sync else {
            let availableSyncs = manager.scheduledSyncs
                .filter { $0.isEnabled }
                .map { $0.name }
                .joined(separator: ", ")

            if availableSyncs.isEmpty {
                return .result(dialog: "No enabled syncs found. Please create a sync first.")
            } else {
                return .result(dialog: "Available syncs: \(availableSyncs)")
            }
        }

        // Find the sync by ID
        guard let scheduledSync = manager.scheduledSyncs.first(where: { $0.id == syncEntity.id }) else {
            return .result(dialog: "Sync '\(syncEntity.name)' not found")
        }

        guard scheduledSync.isEnabled else {
            return .result(dialog: "Sync '\(syncEntity.name)' is disabled")
        }

        // Ensure rclone server is running before executing sync
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            return .result(dialog: "Cannot start sync: Rclone server is not running. Please start the app first.")
        }

        // Execute the sync with App Intent trigger
        manager.executeSyncWithTrigger(scheduledSync, trigger: .appIntent)

        return .result(dialog: "Started sync: \(syncEntity.name)")
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct ScheduledSyncQuery: EntityQuery, EntityStringQuery {
    /// Reads the user's real scheduled syncs. App Intent queries can run in a
    /// freshly-launched background process where the manager's deferred load
    /// Task hasn't completed, so `ScheduledSyncManager.shared.scheduledSyncs`
    /// would still be `[]` and the Shortcuts picker would come up empty. We
    /// therefore read straight from the App Group store (cold-safe) and union
    /// in any in-memory syncs created earlier in this process.
    @MainActor
    private static func currentSyncs() -> [ScheduledSync] {
        var byID: [UUID: ScheduledSync] = [:]
        for sync in ScheduledSyncManager.loadFromStorage() { byID[sync.id] = sync }
        for sync in ScheduledSyncManager.shared.scheduledSyncs { byID[sync.id] = sync }
        return Array(byID.values)
    }

    func entities(for identifiers: [UUID]) async throws -> [ScheduledSyncEntity] {
        return await MainActor.run {
            Self.currentSyncs()
                .filter { identifiers.contains($0.id) }
                .map { ScheduledSyncEntity(sync: $0) }
        }
    }

    func entities(matching string: String) async throws -> [ScheduledSyncEntity] {
        return await MainActor.run {
            Self.currentSyncs()
                .filter { $0.name.localizedCaseInsensitiveContains(string) }
                .map { ScheduledSyncEntity(sync: $0) }
        }
    }

    func suggestedEntities() async throws -> [ScheduledSyncEntity] {
        return await MainActor.run {
            Self.currentSyncs()
                .filter { $0.isEnabled }
                .map { ScheduledSyncEntity(sync: $0) }
        }
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct ScheduledSyncEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Scheduled Sync"
    static var defaultQuery = ScheduledSyncQuery()

    var id: UUID
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }

    init(sync: ScheduledSync) {
        self.id = sync.id
        self.name = sync.name
    }
}

@available(iOS 16.0, macOS 13.0, *)
struct EnterSpaceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunScheduledSyncIntent(),
            phrases: [
                "Run sync in \(.applicationName)",
                "Start \(\.$sync) in \(.applicationName)"
            ],
            shortTitle: "Run Sync",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: CheckForChangesIntent(),
            phrases: [
                "Check for changes in \(.applicationName)",
                "Refresh my files in \(.applicationName)"
            ],
            shortTitle: "Check for Changes",
            systemImageName: "arrow.clockwise"
        )
        AppShortcut(
            intent: OpenFileIntent(),
            phrases: [
                "Open a file in \(.applicationName)",
                "Open \(\.$file) in \(.applicationName)"
            ],
            shortTitle: "Open File",
            systemImageName: "doc"
        )
        AppShortcut(
            intent: SearchFilesIntent(),
            phrases: [
                "Search files in \(.applicationName)",
                "Search my \(.applicationName) files",
                "Find a file in \(.applicationName)"
            ],
            shortTitle: "Search Files",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: PinOfflineIntent(),
            phrases: [
                "Keep a folder offline in \(.applicationName)",
                "Pin a folder offline in \(.applicationName)",
                "Keep \(\.$folder) offline in \(.applicationName)"
            ],
            shortTitle: "Keep Offline",
            systemImageName: "pin.circle"
        )
        AppShortcut(
            intent: RunDoppelIntent(),
            phrases: [
                "Find duplicates with \(.applicationName)",
                "Run Doppel in \(.applicationName)",
                "Find duplicate files in \(.applicationName)"
            ],
            shortTitle: "Run Doppel",
            systemImageName: "doc.on.doc"
        )
    }
}
