//
//  OfflinePinIntents.swift
//  Enter Space
//
//  "Keep Offline" pinning from Shortcuts: pin a folder, unpin, and
//  sync a pin on demand. All calls go through
//  IntentServices.pinManager (OfflinePinManager in production, a mock
//  in unit tests) so the intents stay hermetic and the encryption /
//  Spotlight-gate guarantees of the pin engine are untouched.
//

import Foundation
import AppIntents

// MARK: - PinEntity

struct PinEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Offline Pin")
    static var defaultQuery = PinEntityQuery()

    var id: UUID

    @Property(title: "Folder")
    var folderName: String

    @Property(title: "Location")
    var location: String

    @Property(title: "Status")
    var status: String

    @Property(title: "Files")
    var fileCount: Int

    @Property(title: "Total Bytes")
    var totalBytes: Int

    @Property(title: "Wi-Fi Only")
    var wifiOnly: Bool

    @Property(title: "Last Synced")
    var lastSynced: Date?

    /// rclone remote name + remote-relative path of the pinned folder.
    var remote: String
    var path: String

    init(pin: OfflinePin) {
        self.id = pin.id
        self.remote = pin.remote
        self.path = pin.path
        self.folderName = pin.folderName
        self.location = pin.locationDescription
        self.status = pin.lastSyncStatus.rawValue
        self.fileCount = pin.fileCount
        self.totalBytes = Int(pin.totalBytes)
        self.wifiOnly = pin.wifiOnly
        self.lastSynced = pin.lastSyncedDate
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(folderName)",
            subtitle: "\(location) — \(status)",
            image: .init(systemName: "pin.circle")
        )
    }
}

struct PinEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    func entities(for identifiers: [UUID]) async throws -> [PinEntity] {
        IntentServices.pinManager.pins
            .filter { identifiers.contains($0.id) }
            .map(PinEntity.init(pin:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [PinEntity] {
        IntentServices.pinManager.pins
            .filter {
                $0.folderName.localizedCaseInsensitiveContains(string)
                    || $0.locationDescription.localizedCaseInsensitiveContains(string)
            }
            .map(PinEntity.init(pin:))
    }

    @MainActor
    func suggestedEntities() async throws -> [PinEntity] {
        IntentServices.pinManager.pins.map(PinEntity.init(pin:))
    }
}

// MARK: - Pin Offline

struct PinOfflineIntent: AppIntent {
    static var title: LocalizedStringResource = "Keep Folder Offline"
    static var description = IntentDescription(
        "Pins a folder so Enter Space keeps a complete, encrypted local copy that stays fresh automatically. Pinning starts the initial download.",
        categoryName: "Offline"
    )

    @Parameter(title: "Folder")
    var folder: FolderEntity

    @Parameter(title: "Wi-Fi Only",
               description: "Only refresh this pin over non-cellular, non-Low-Data connections.",
               default: true)
    var wifiOnly: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Keep \(\.$folder) offline") {
            \.$wifiOnly
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<PinEntity> & ProvidesDialog {
        try IntentPlan.require()
        try IntentLockdown.require(folder.remote)
        guard let pin = IntentServices.pinManager.pin(
            remote: folder.remote, path: folder.path, wifiOnly: wifiOnly) else {
            let reason = IntentServices.pinManager.lastPinError
                ?? "Couldn't pin \(folder.name) for offline use."
            throw EnterSpaceIntentError.message(reason)
        }
        return .result(
            value: PinEntity(pin: pin),
            dialog: "Keeping \(folder.name) offline. The first download has started.")
    }
}

// MARK: - Unpin Offline

struct UnpinOfflineIntent: AppIntent {
    static var title: LocalizedStringResource = "Remove Offline Pin"
    static var description = IntentDescription(
        "Removes an offline pin and immediately deletes its encrypted local copy. The original folder on the storage source is untouched.",
        categoryName: "Offline"
    )

    @Parameter(title: "Pin")
    var pin: PinEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Remove offline pin \(\.$pin)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentPlan.require()
        guard IntentServices.pinManager.pins.contains(where: { $0.id == pin.id }) else {
            throw EnterSpaceIntentError.message("That pin no longer exists.")
        }
        IntentServices.pinManager.unpin(id: pin.id)
        return .result(dialog: "Unpinned \(pin.folderName) and removed its offline copy.")
    }
}

// MARK: - Sync Pin Now

struct SyncPinNowIntent: AppIntent {
    static var title: LocalizedStringResource = "Sync Offline Pin Now"
    static var description = IntentDescription(
        "Refreshes the encrypted offline copy of a pinned folder right now. Manual syncs run even on cellular (global pause still applies).",
        categoryName: "Offline"
    )

    @Parameter(title: "Pin")
    var pin: PinEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Sync \(\.$pin) now")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<PinEntity> & ProvidesDialog {
        try IntentPlan.require()
        guard IntentServices.pinManager.pins.contains(where: { $0.id == pin.id }) else {
            throw EnterSpaceIntentError.message("That pin no longer exists.")
        }
        try await IntentServices.fileOps.ensureReady()
        await IntentServices.pinManager.syncNow(pinId: pin.id, manual: true)
        guard let updated = IntentServices.pinManager.pins.first(where: { $0.id == pin.id }) else {
            throw EnterSpaceIntentError.message("That pin no longer exists.")
        }
        let entity = PinEntity(pin: updated)
        return .result(
            value: entity,
            dialog: "Synced \(entity.folderName): \(entity.status), \(entity.fileCount) file\(entity.fileCount == 1 ? "" : "s").")
    }
}
