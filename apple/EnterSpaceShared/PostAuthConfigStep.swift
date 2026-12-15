//
//  PostAuthConfigStep.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import Foundation

// MARK: - Selection Option

/// A selectable option presented during a post-auth configuration step
struct SelectionOption: Identifiable, Hashable {
    let id: String          // The value to save to config
    let title: String       // Display name
    let subtitle: String?   // Secondary info (type, owner, URL, etc.)

    init(id: String, title: String, subtitle: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}

// MARK: - Step Input Type

/// How the user provides input for a post-auth config step
enum StepInputType {
    /// Pick from a dynamically loaded list of options
    case selection
    /// Pick from a static/hardcoded list of options (no API call)
    case staticOptions
    /// Free-form text input
    case textEntry
    /// Token/credential entry with a help link the user should visit first
    case tokenEntry(helpText: String, linkURL: URL?, linkTitle: String?)
}

// MARK: - Post-Auth Config Step Protocol

/// Defines a single post-auth configuration step for a provider.
/// Each step represents one interactive prompt that rclone config would normally show.
protocol PostAuthConfigStep {
    /// Unique identifier for this step
    var stepId: String { get }

    /// Display title for the step (e.g., "Select Team", "Choose Drive")
    var title: String { get }

    /// Description text shown to the user
    var stepDescription: String { get }

    /// Whether this step can be skipped (has a sensible default)
    var isOptional: Bool { get }

    /// The rclone config parameter(s) this step sets
    var configKeys: [String] { get }

    /// How the user provides input
    var inputType: StepInputType { get }

    /// Default value if step is skipped (keyed by configKey)
    var defaults: [String: String] { get }

    /// Load available options for this step.
    /// For `.selection` steps, this fetches options from the provider API.
    /// For `.staticOptions`, returns the hardcoded list.
    /// For `.textEntry`/`.tokenEntry`, returns empty.
    /// - Parameters:
    ///   - remoteName: The remote name (to access config/tokens)
    ///   - rcloneManager: Manager for rclone operations
    ///   - previousSelections: Values selected in prior steps (stepId -> value)
    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption]

    /// Convert user selection into config key-value pairs to save.
    /// Override for steps that set multiple config keys based on one selection.
    func configValues(forSelection selectionId: String) -> [String: String]
}

// MARK: - Default Implementations

extension PostAuthConfigStep {
    var defaults: [String: String] { [:] }

    func configValues(forSelection selectionId: String) -> [String: String] {
        guard let key = configKeys.first else { return [:] }
        return [key: selectionId]
    }
}

// MARK: - Post-Auth Config Flow

/// Defines the complete post-auth configuration flow for a provider
struct PostAuthConfigFlow {
    let providerType: String
    let steps: [any PostAuthConfigStep]
    /// Use updateRemoteConfigDirect() to avoid re-triggering OAuth validation
    let useDirectConfigUpdate: Bool
    /// When true, skip rclone's config/create (which triggers interactive Config())
    /// and instead create a bare remote entry directly. The PostAuthConfigView steps
    /// handle all authentication and config population.
    let skipInteractiveCreate: Bool

    init(providerType: String, steps: [any PostAuthConfigStep], useDirectConfigUpdate: Bool = true, skipInteractiveCreate: Bool = false) {
        self.providerType = providerType
        self.steps = steps
        self.useDirectConfigUpdate = useDirectConfigUpdate
        self.skipInteractiveCreate = skipInteractiveCreate
    }
}

// MARK: - Post-Auth Flow Registry

/// Registry mapping provider types to their post-auth configuration flows
enum PostAuthFlowRegistry {
    /// Returns the post-auth config flow for a provider, or nil if none needed
    static func flow(for providerType: String) -> PostAuthConfigFlow? {
        switch providerType.lowercased() {
        case "onedrive":
            return PostAuthConfigFlow(
                providerType: "onedrive",
                steps: [
                    OneDriveDriveTypeStep(),
                    OneDriveDriveSelectionStep()
                ]
            )
        case "drive":
            return PostAuthConfigFlow(
                providerType: "drive",
                steps: [
                    GoogleDriveSharedDriveStep()
                ]
            )
        case "jottacloud":
            return PostAuthConfigFlow(
                providerType: "jottacloud",
                steps: [
                    JottacloudTokenStep(),
                    JottacloudDeviceStep(),
                    JottacloudMountpointStep()
                ],
                skipInteractiveCreate: true
            )
        case "zoho":
            return PostAuthConfigFlow(
                providerType: "zoho",
                steps: [
                    ZohoTeamStep(),
                    ZohoWorkspaceStep()
                ]
            )
        default:
            return nil
        }
    }

    /// Check if a provider needs post-auth configuration
    static func needsPostAuthConfig(_ providerType: String) -> Bool {
        return flow(for: providerType) != nil
    }
}
