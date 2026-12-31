//
//  SettingsIntents.swift
//  Enter Space
//
//  Get/Set Enter Space settings from Shortcuts over a CURATED catalog.
//
//  Security model (mirrors Ari's implementation):
//  - The catalog is a structural allowlist: only the definitions below
//    are reachable. Secrets (rclone config passwords, OAuth tokens,
//    SSH keys, KEKs, the rolling app password…) live in the Keychain /
//    encrypted stores and are structurally excluded — they simply have
//    no catalog entry, so no identifier resolves to them.
//  - Defense in depth: GetSetting/SetSetting additionally refuse any
//    key that PATTERN-matches credential material, even if one ever
//    ended up in a catalog. A unit test asserts the catalog can never
//    contain a secret-looking key.
//  - Set values are validated/normalized before storage, and setters
//    route through the app's own accessors so side effects (Spotlight
//    purge/rebuild notifications, pin-engine pause) fire exactly as if
//    toggled in the settings UI.
//

import Foundation
import AppIntents

// MARK: - Catalog

struct EnterSpaceSettingDefinition: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case boolean
    }

    let id: String
    let displayName: String
    let kind: Kind
    /// Reads the current value.
    let read: @MainActor @Sendable () -> String
    /// Writes a normalized value.
    let write: @MainActor @Sendable (EnterSpaceSettingsCatalog.NormalizedValue) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum EnterSpaceSettingsCatalog {

    @MainActor
    static let all: [EnterSpaceSettingDefinition] = [
        EnterSpaceSettingDefinition(
            id: "spotlight.indexingEnabled",
            displayName: "Spotlight: Index Files",
            kind: .boolean,
            read: { SpotlightSettings.indexingEnabled ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SpotlightSettings.indexingEnabled = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "spotlight.namesOnly",
            displayName: "Spotlight: Names & Details Only",
            kind: .boolean,
            read: { SpotlightSettings.namesOnly ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SpotlightSettings.namesOnly = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "offline.syncPaused",
            displayName: "Offline Files: Pause Sync",
            kind: .boolean,
            read: { OfflinePinManager.shared.globalPauseEnabled ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { OfflinePinManager.shared.globalPauseEnabled = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "media.keepDisplayAwake",
            displayName: "Keep Display Awake During Playback",
            kind: .boolean,
            read: { SharedData.keepDisplayAwake ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SharedData.keepDisplayAwake = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "media.encryptDownloadedMedia",
            displayName: "Encrypt Downloaded Media",
            kind: .boolean,
            read: { SharedData.encryptDownloadedMedia ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SharedData.encryptDownloadedMedia = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "media.recentlyPlayedEnabled",
            displayName: "Track Recently Played",
            kind: .boolean,
            read: { SharedData.recentlyPlayedEnabled ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SharedData.recentlyPlayedEnabled = flag } }
        ),
        EnterSpaceSettingDefinition(
            id: "files.writeRoutingEnabled",
            displayName: "Files: Write Routing",
            kind: .boolean,
            read: { SharedData.writeRoutingEnabled ? "true" : "false" },
            write: { if case .boolean(let flag) = $0 { SharedData.writeRoutingEnabled = flag } }
        )
    ]

    /// Pattern guard: anything that smells like credential material is
    /// refused even if it somehow ended up in a catalog/identifier.
    static let secretKeyPatterns = [
        "key", "token", "secret", "passphrase", "password",
        "credential", "kek", "oauth", "auth"
    ]

    static func isSecretKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return secretKeyPatterns.contains { lowered.contains($0) }
    }

    @MainActor
    static func definition(for id: String) -> EnterSpaceSettingDefinition? {
        all.first { $0.id == id }
    }

    enum NormalizedValue: Equatable {
        case boolean(Bool)
    }

    static func normalize(_ raw: String, for definition: EnterSpaceSettingDefinition) throws -> NormalizedValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch definition.kind {
        case .boolean:
            switch trimmed.lowercased() {
            case "true", "yes", "on", "1": return .boolean(true)
            case "false", "no", "off", "0": return .boolean(false)
            default:
                throw EnterSpaceIntentError.message(
                    "\(definition.displayName) needs a true/false value, got “\(raw)”.")
            }
        }
    }
}

// MARK: - Setting entity

struct SettingEntity: AppEntity, Identifiable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Enter Space Setting")
    static var defaultQuery = SettingEntityQuery()

    var id: String

    @Property(title: "Name")
    var displayName: String

    init(from definition: EnterSpaceSettingDefinition) {
        self.id = definition.id
        self.displayName = definition.displayName
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)", subtitle: "\(id)")
    }
}

struct SettingEntityQuery: EntityQuery, EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [SettingEntity] {
        EnterSpaceSettingsCatalog.all
            .filter { identifiers.contains($0.id) }
            .map(SettingEntity.init(from:))
    }

    @MainActor
    func entities(matching string: String) async throws -> [SettingEntity] {
        EnterSpaceSettingsCatalog.all
            .filter {
                $0.displayName.localizedCaseInsensitiveContains(string)
                    || $0.id.localizedCaseInsensitiveContains(string)
            }
            .map(SettingEntity.init(from:))
    }

    @MainActor
    func suggestedEntities() async throws -> [SettingEntity] {
        EnterSpaceSettingsCatalog.all.map(SettingEntity.init(from:))
    }
}

// MARK: - Get Setting

struct GetSettingIntent: AppIntent {
    static var title: LocalizedStringResource = "Get Enter Space Setting"
    static var description = IntentDescription(
        "Reads one of Enter Space's settings. Secrets (storage passwords, tokens, keys) are never readable.",
        categoryName: "Settings"
    )

    @Parameter(title: "Setting")
    var setting: SettingEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Get \(\.$setting)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try IntentPlan.require()
        guard let definition = EnterSpaceSettingsCatalog.definition(for: setting.id),
              !EnterSpaceSettingsCatalog.isSecretKey(definition.id) else {
            throw EnterSpaceIntentError.message("That setting isn't readable from Shortcuts.")
        }
        let value = definition.read()
        return .result(
            value: value,
            dialog: IntentDialog(stringLiteral: "\(definition.displayName): \(value)"))
    }
}

// MARK: - Set Setting

struct SetSettingIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Enter Space Setting"
    static var description = IntentDescription(
        "Changes one of Enter Space's settings. Values are validated, and secrets can never be read or written.",
        categoryName: "Settings"
    )

    @Parameter(title: "Setting")
    var setting: SettingEntity

    @Parameter(title: "Value")
    var value: String

    static var parameterSummary: some ParameterSummary {
        Summary("Set \(\.$setting) to \(\.$value)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        try IntentPlan.require()
        guard let definition = EnterSpaceSettingsCatalog.definition(for: setting.id),
              !EnterSpaceSettingsCatalog.isSecretKey(definition.id) else {
            throw EnterSpaceIntentError.message("That setting can't be changed from Shortcuts.")
        }
        let normalized = try EnterSpaceSettingsCatalog.normalize(value, for: definition)
        definition.write(normalized)
        let stored = definition.read()
        return .result(
            value: stored,
            dialog: IntentDialog(stringLiteral: "\(definition.displayName) is now \(stored)."))
    }
}
