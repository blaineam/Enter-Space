//
//  ZohoSteps.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import Foundation

// MARK: - Zoho WorkDrive Team Selection

/// Step 1: Select a team after OAuth.
/// Matches rclone's "Choose a Team ID" prompt.
struct ZohoTeamStep: PostAuthConfigStep {
    let stepId = "zoho_team"
    let title = "Select Team"
    let stepDescription = "Choose which Zoho WorkDrive team to access."
    let isOptional = false
    let configKeys = ["team_drive_id"]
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
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to extract OAuth token from remote config"])
        }

        // First get the user's ZUID
        let zuid = try await fetchZUID(accessToken: accessToken, config: config)

        // Then fetch teams
        return try await fetchTeams(accessToken: accessToken, zuid: zuid, config: config)
    }

    private func fetchZUID(accessToken: String, config: [String: String]) async throws -> String {
        // Determine the Zoho region from the token URL
        let region = zohoRegion(from: config)
        let urlString = "https://workdrive.zoho.\(region)/api/v1/users/me"

        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid API URL"])
        }

        var request = URLRequest(url: url)
        request.setValue("Zoho-oauthtoken \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch user info from Zoho"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let userId = dataObj["id"] as? String else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to parse Zoho user info"])
        }

        return userId
    }

    private func fetchTeams(accessToken: String, zuid: String, config: [String: String]) async throws -> [SelectionOption] {
        let region = zohoRegion(from: config)
        let urlString = "https://workdrive.zoho.\(region)/api/v1/users/\(zuid)/teams"

        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid API URL"])
        }

        var request = URLRequest(url: url)
        request.setValue("Zoho-oauthtoken \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch teams from Zoho"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let teamsArray = json["data"] as? [[String: Any]] else {
            return []
        }

        return teamsArray.compactMap { team -> SelectionOption? in
            guard let id = team["id"] as? String,
                  let attrs = team["attributes"] as? [String: Any],
                  let name = attrs["name"] as? String else { return nil }
            return SelectionOption(id: id, title: name, subtitle: "Team")
        }
    }

    /// Determine the Zoho region from the token URL in config
    private func zohoRegion(from config: [String: String]) -> String {
        if let tokenURL = config["token_url"] {
            // Extract region from token_url like "https://accounts.zoho.eu/oauth/v2/token"
            if tokenURL.contains("zoho.eu") { return "eu" }
            if tokenURL.contains("zoho.in") { return "in" }
            if tokenURL.contains("zoho.com.au") { return "com.au" }
            if tokenURL.contains("zoho.jp") { return "jp" }
            if tokenURL.contains("zoho.com.cn") { return "com.cn" }
        }
        return "com"  // Default to US region
    }
}

// MARK: - Zoho WorkDrive Workspace Selection

/// Step 2: Select a workspace within the chosen team.
/// Matches rclone's "Choose a Workspace ID" prompt.
struct ZohoWorkspaceStep: PostAuthConfigStep {
    let stepId = "zoho_workspace"
    let title = "Select Workspace"
    let stepDescription = "Choose which workspace to access within the selected team."
    let isOptional = false
    let configKeys = ["root_folder_id"]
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
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to extract OAuth token"])
        }

        guard let teamId = previousSelections["zoho_team"] ?? config["team_drive_id"] else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No team selected. Please select a team first."])
        }

        return try await fetchWorkspaces(accessToken: accessToken, teamId: teamId, config: config)
    }

    private func fetchWorkspaces(accessToken: String, teamId: String, config: [String: String]) async throws -> [SelectionOption] {
        let region = zohoRegion(from: config)
        let urlString = "https://workdrive.zoho.\(region)/api/v1/teams/\(teamId)/workspaces"

        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid API URL"])
        }

        var request = URLRequest(url: url)
        request.setValue("Zoho-oauthtoken \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "Zoho", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch workspaces from Zoho"])
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let workspacesArray = json["data"] as? [[String: Any]] else {
            return []
        }

        return workspacesArray.compactMap { ws -> SelectionOption? in
            guard let id = ws["id"] as? String,
                  let attrs = ws["attributes"] as? [String: Any],
                  let name = attrs["name"] as? String else { return nil }
            return SelectionOption(id: id, title: name, subtitle: "Workspace")
        }
    }

    private func zohoRegion(from config: [String: String]) -> String {
        if let tokenURL = config["token_url"] {
            if tokenURL.contains("zoho.eu") { return "eu" }
            if tokenURL.contains("zoho.in") { return "in" }
            if tokenURL.contains("zoho.com.au") { return "com.au" }
            if tokenURL.contains("zoho.jp") { return "jp" }
            if tokenURL.contains("zoho.com.cn") { return "com.cn" }
        }
        return "com"
    }
}
