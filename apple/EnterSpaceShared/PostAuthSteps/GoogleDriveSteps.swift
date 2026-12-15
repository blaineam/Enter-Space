//
//  GoogleDriveSteps.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import Foundation

// MARK: - Google Drive Shared Drive Selection

/// Optional step: Select a Shared Drive (Team Drive) after OAuth
/// Matches rclone's "Configure this as a Shared Drive (Team Drive)?" prompt
struct GoogleDriveSharedDriveStep: PostAuthConfigStep {
    let stepId = "google_drive_team_drive"
    let title = "Shared Drive"
    let stepDescription = "Select a Shared Drive (Team Drive) to use, or skip to use your personal My Drive."
    let isOptional = true
    let configKeys = ["team_drive"]
    let inputType: StepInputType = .selection

    var defaults: [String: String] {
        ["team_drive": ""]  // Empty = personal My Drive
    }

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
            throw NSError(domain: "GoogleDrive", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to extract OAuth token from remote config"])
        }

        return try await fetchSharedDrives(accessToken: accessToken)
    }

    private func fetchSharedDrives(accessToken: String) async throws -> [SelectionOption] {
        var allDrives: [SelectionOption] = []
        var pageToken: String? = nil

        repeat {
            var urlString = "https://www.googleapis.com/drive/v3/drives?pageSize=100"
            if let token = pageToken {
                urlString += "&pageToken=\(token)"
            }

            guard let url = URL(string: urlString) else { break }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                // If 403/404 it likely means user has no shared drives — return empty
                return []
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let drivesArray = json["drives"] as? [[String: Any]] else {
                break
            }

            for drive in drivesArray {
                if let id = drive["id"] as? String,
                   let name = drive["name"] as? String {
                    allDrives.append(SelectionOption(id: id, title: name, subtitle: "Shared Drive"))
                }
            }

            pageToken = json["nextPageToken"] as? String
        } while pageToken != nil

        return allDrives
    }
}
