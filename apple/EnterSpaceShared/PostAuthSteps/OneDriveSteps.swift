//
//  OneDriveSteps.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import Foundation

// MARK: - OneDrive Drive Type Selection

/// Step 1: Select connection type (Personal / SharePoint root / URL / Search / Manual ID)
struct OneDriveDriveTypeStep: PostAuthConfigStep {
    let stepId = "onedrive_drive_type"
    let title = "Connection Type"
    let stepDescription = "Choose how to connect to OneDrive or SharePoint"
    let isOptional = false
    let configKeys = ["drive_type"]
    let inputType: StepInputType = .staticOptions

    var defaults: [String: String] {
        ["drive_type": "personal"]
    }

    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption] {
        return [
            SelectionOption(
                id: "personal",
                title: "OneDrive Personal or Business",
                subtitle: "Access your personal OneDrive or OneDrive for Business"
            ),
            SelectionOption(
                id: "business",
                title: "Root SharePoint Site",
                subtitle: "Access the root SharePoint site"
            ),
            SelectionOption(
                id: "documentLibrary",
                title: "SharePoint Site",
                subtitle: "Access a specific SharePoint document library"
            ),
            SelectionOption(
                id: "search",
                title: "Search for SharePoint Site",
                subtitle: "Search for a SharePoint site by name"
            ),
            SelectionOption(
                id: "driveid",
                title: "Manual Drive ID",
                subtitle: "Enter a drive ID manually (advanced)"
            )
        ]
    }
}

// MARK: - OneDrive Drive Selection

/// Step 2: Select specific drive from Microsoft Graph API
struct OneDriveDriveSelectionStep: PostAuthConfigStep {
    let stepId = "onedrive_drive_id"
    let title = "Select Drive"
    let stepDescription = "Choose which drive to access"
    let isOptional = false
    let configKeys = ["drive_id", "drive_type"]
    let inputType: StepInputType = .selection

    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption] {
        let config = try await rcloneManager.getRemoteConfig(name: remoteName)

        guard let tokenJson = config["token"],
              let tokenData = tokenJson.data(using: .utf8),
              let tokenDict = try? JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
              let accessToken = tokenDict["access_token"] as? String else {
            throw NSError(domain: "OneDrive", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to extract OAuth token from remote config"])
        }

        let driveType = previousSelections["onedrive_drive_type"] ?? "personal"

        switch driveType {
        case "personal", "business":
            return try await fetchDrives(accessToken: accessToken)
        case "search":
            // Search requires user text input — handled specially by PostAuthConfigView
            return []
        case "documentLibrary":
            // URL entry — handled specially by PostAuthConfigView
            return []
        case "driveid":
            // Manual ID entry — text field
            return []
        default:
            return try await fetchDrives(accessToken: accessToken)
        }
    }

    func configValues(forSelection selectionId: String) -> [String: String] {
        return ["drive_id": selectionId]
    }

    private func fetchDrives(accessToken: String) async throws -> [SelectionOption] {
        let url = URL(string: "https://graph.microsoft.com/v1.0/me/drives")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "OneDrive", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch drives"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let drivesArray = json["value"] as? [[String: Any]] else {
            throw NSError(domain: "OneDrive", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to parse drives response"])
        }

        var seen = Set<String>()
        return drivesArray.compactMap { drive -> SelectionOption? in
            guard let id = drive["id"] as? String,
                  let name = drive["name"] as? String,
                  !seen.contains(id) else { return nil }
            seen.insert(id)
            let driveType = drive["driveType"] as? String ?? "unknown"
            let owner = (drive["owner"] as? [String: Any])?["user"] as? [String: Any]
            let ownerName = owner?["displayName"] as? String
            let subtitle = ownerName != nil ? "\(driveType) - \(ownerName!)" : driveType
            return SelectionOption(id: id, title: name, subtitle: subtitle)
        }
    }
}
