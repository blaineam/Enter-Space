//
//  JottacloudSteps.swift
//  Enter Space
//
//  Created by Claude on 4/3/26.
//

import Foundation

// MARK: - Jottacloud Personal Login Token

/// Decoded personal login token from Jottacloud
private struct JottacloudLoginToken: Codable {
    let username: String
    let realm: String?
    let well_known_link: String
    let auth_token: String
}

/// OAuth well-known discovery response
private struct JottacloudWellKnown: Codable {
    let token_endpoint: String
    let authorization_endpoint: String?
    let issuer: String?
}

/// Token response from Jottacloud OAuth endpoint
private struct JottacloudTokenResponse: Codable {
    let access_token: String
    let token_type: String?
    let refresh_token: String?
    let expires_in: Int?
    let scope: String?
}

/// Default client ID used by rclone for Jottacloud standard auth
private let jottacloudDefaultClientID = "jottacli"

/// Step 1: Prompt for personal login token with a helpful link.
/// Performs the full token exchange: base64 decode -> well-known discovery -> OAuth token exchange.
/// Matches rclone's standard auth flow.
struct JottacloudTokenStep: PostAuthConfigStep {
    let stepId = "jottacloud_token"
    let title = "Personal Login Token"
    let stepDescription = "Generate a personal login token from your Jottacloud account security settings, then paste it here."
    let isOptional = false
    let configKeys = ["token", "user", "configVersion", "client_id", "tokenURL"]
    let inputType: StepInputType = .tokenEntry(
        helpText: "Log in to your Jottacloud account and generate a personal login token from the security settings page. Copy the token and paste it below.",
        linkURL: URL(string: "https://www.jottacloud.com/web/secure"),
        linkTitle: "Open Jottacloud Security Settings"
    )

    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption] {
        return []  // Token entry, no options to load
    }

    func configValues(forSelection selectionId: String) -> [String: String] {
        // This is called with the raw base64 token. We perform the exchange
        // synchronously here since PostAuthConfigView saves via updateRemoteConfigDirect.
        // However, the actual async exchange happens in exchangeToken() which is
        // called from a custom save handler. For now, store the raw token so the
        // async exchange can pick it up.
        return ["_pending_login_token": selectionId]
    }

    /// Perform the full Jottacloud token exchange.
    /// Called by PostAuthConfigView's save flow.
    /// - Parameters:
    ///   - loginTokenBase64: The base64-encoded personal login token from the user
    ///   - remoteName: The remote name to save config to
    ///   - rcloneManager: Manager for saving config
    /// - Returns: Dictionary of config values to save
    static func exchangeToken(_ loginTokenBase64: String) async throws -> [String: Any] {
        // Step 1: Base64 decode the login token
        // rclone uses RawURLEncoding (no padding), try both padded and unpadded
        let cleaned = loginTokenBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let tokenData = Data(base64Encoded: base64Pad(cleaned)) ??
                              Data(base64Encoded: cleaned) else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid login token. Please copy the token exactly as shown on the Jottacloud security page."])
        }

        // Step 2: Parse the JSON login token
        let loginToken: JottacloudLoginToken
        do {
            loginToken = try JSONDecoder().decode(JottacloudLoginToken.self, from: tokenData)
        } catch {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to parse login token: \(error.localizedDescription)"])
        }

        // Step 3: Discover OAuth endpoints from well-known link
        guard let wellKnownURL = URL(string: loginToken.well_known_link) else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid well-known link in token"])
        }

        let (wkData, wkResponse) = try await URLSession.shared.data(from: wellKnownURL)
        guard let wkHttp = wkResponse as? HTTPURLResponse, wkHttp.statusCode == 200 else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to discover OAuth endpoints"])
        }

        let wellKnown = try JSONDecoder().decode(JottacloudWellKnown.self, from: wkData)

        // Step 4: Exchange login token for OAuth access/refresh tokens
        guard let tokenURL = URL(string: wellKnown.token_endpoint) else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid token endpoint in discovery"])
        }

        var tokenRequest = URLRequest(url: tokenURL)
        tokenRequest.httpMethod = "POST"
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let bodyParams = [
            "client_id": jottacloudDefaultClientID,
            "grant_type": "password",
            "password": loginToken.auth_token,
            "scope": "openid offline_access",
            "username": loginToken.username
        ]
        tokenRequest.httpBody = bodyParams
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (tokenData2, tokenResponse) = try await URLSession.shared.data(for: tokenRequest)
        guard let tokenHttp = tokenResponse as? HTTPURLResponse, tokenHttp.statusCode == 200 else {
            let body = String(data: tokenData2, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Token exchange failed: \(body)"])
        }

        let oauthToken = try JSONDecoder().decode(JottacloudTokenResponse.self, from: tokenData2)

        // Step 5: Build the token JSON in rclone's format
        let expiryDate = Date().addingTimeInterval(TimeInterval(oauthToken.expires_in ?? 3600))
        let iso8601Formatter = ISO8601DateFormatter()
        iso8601Formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let tokenDict: [String: Any] = [
            "access_token": oauthToken.access_token,
            "token_type": oauthToken.token_type ?? "Bearer",
            "refresh_token": oauthToken.refresh_token ?? "",
            "expiry": iso8601Formatter.string(from: expiryDate)
        ]

        let tokenJsonData = try JSONSerialization.data(withJSONObject: tokenDict)
        let tokenJsonString = String(data: tokenJsonData, encoding: .utf8) ?? ""

        // Return all config values to save
        return [
            "type": "jottacloud",
            "token": tokenJsonString,
            "user": loginToken.username,
            "client_id": jottacloudDefaultClientID,
            "client_secret": "",
            "tokenURL": wellKnown.token_endpoint,
            "configVersion": "1"
        ]
    }

    /// Pad a base64url string to standard base64 with padding
    private static func base64Pad(_ str: String) -> String {
        var result = str
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = result.count % 4
        if remainder > 0 {
            result += String(repeating: "=", count: 4 - remainder)
        }
        return result
    }
}

// MARK: - Jottacloud Device Selection

/// Step 2: Select device. Defaults to "Jotta" (the built-in cloud device).
/// Matches rclone's "Use a non-standard device/mountpoint?" prompt.
struct JottacloudDeviceStep: PostAuthConfigStep {
    let stepId = "jottacloud_device"
    let title = "Select Device"
    let stepDescription = "Choose which device to access. The default \"Jotta\" device is the cloud archive. Other devices represent synced computers or mobile devices."
    let isOptional = true
    let configKeys = ["device"]
    let inputType: StepInputType = .selection

    var defaults: [String: String] {
        ["device": "Jotta"]
    }

    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption] {
        let config = try await rcloneManager.getRemoteConfig(name: remoteName)

        // Get the username from config (set during token exchange)
        guard let username = config["user"] ?? config["username"] else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No username found in remote config. Please complete authentication first."])
        }

        return try await fetchDevices(username: username, config: config)
    }

    private func fetchDevices(username: String, config: [String: String]) async throws -> [SelectionOption] {
        // Jottacloud JFS API: GET https://jfs.jottacloud.com/jfs/{username}
        // Returns XML with device list
        let urlString = "https://jfs.jottacloud.com/jfs/\(username)"
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid API URL"])
        }

        var request = URLRequest(url: url)
        request.setValue("application/xml", forHTTPHeaderField: "Accept")

        // Jottacloud uses Bearer token auth
        if let tokenJson = config["token"],
           let tokenData = tokenJson.data(using: .utf8),
           let tokenDict = try? JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
           let accessToken = tokenDict["access_token"] as? String {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch devices from Jottacloud"])
        }

        // Parse XML response for device names
        return parseDevicesXML(data)
    }

    private func parseDevicesXML(_ data: Data) -> [SelectionOption] {
        let parser = JottacloudDeviceXMLParser(data: data)
        let devices = parser.parse()

        if devices.isEmpty {
            // Always include the default Jotta device
            return [SelectionOption(id: "Jotta", title: "Jotta", subtitle: "Cloud archive (default)")]
        }

        return devices.map { device in
            let subtitle: String
            switch device.type {
            case "JOTTA":
                subtitle = "Cloud archive"
            case "LAPTOP", "WORKSTATION", "DESKTOP":
                subtitle = "Computer: \(device.displayName ?? device.name)"
            case "ANDROID", "IPHONE", "IPAD":
                subtitle = "Mobile: \(device.displayName ?? device.name)"
            default:
                subtitle = device.type
            }
            return SelectionOption(id: device.name, title: device.displayName ?? device.name, subtitle: subtitle)
        }
    }
}

// MARK: - Jottacloud Mountpoint Selection

/// Step 3: Select mountpoint within the chosen device.
/// Built-in Jotta device has: Archive, Sync, Latest, Links, Shared, Trash
struct JottacloudMountpointStep: PostAuthConfigStep {
    let stepId = "jottacloud_mountpoint"
    let title = "Select Mountpoint"
    let stepDescription = "Choose which mountpoint to access on the selected device. \"Archive\" is the default storage area."
    let isOptional = true
    let configKeys = ["mountpoint"]
    let inputType: StepInputType = .selection

    var defaults: [String: String] {
        ["mountpoint": "Archive"]
    }

    func loadOptions(
        remoteName: String,
        rcloneManager: RcloneManager,
        previousSelections: [String: String]
    ) async throws -> [SelectionOption] {
        let config = try await rcloneManager.getRemoteConfig(name: remoteName)
        let device = previousSelections["jottacloud_device"] ?? config["device"] ?? "Jotta"

        guard let username = config["user"] ?? config["username"] else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No username found in remote config"])
        }

        return try await fetchMountpoints(username: username, device: device, config: config)
    }

    private func fetchMountpoints(username: String, device: String, config: [String: String]) async throws -> [SelectionOption] {
        // Jottacloud JFS API: GET https://jfs.jottacloud.com/jfs/{username}/{device}
        let encodedDevice = device.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? device
        let urlString = "https://jfs.jottacloud.com/jfs/\(username)/\(encodedDevice)"
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid API URL"])
        }

        var request = URLRequest(url: url)
        request.setValue("application/xml", forHTTPHeaderField: "Accept")

        if let tokenJson = config["token"],
           let tokenData = tokenJson.data(using: .utf8),
           let tokenDict = try? JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
           let accessToken = tokenDict["access_token"] as? String {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            // Fallback to known mountpoints for the Jotta device
            if device == "Jotta" {
                return defaultJottaMountpoints()
            }
            throw NSError(domain: "Jottacloud", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to fetch mountpoints from Jottacloud"])
        }

        let mountpoints = parseMountpointsXML(data)
        if mountpoints.isEmpty && device == "Jotta" {
            return defaultJottaMountpoints()
        }
        return mountpoints
    }

    private func parseMountpointsXML(_ data: Data) -> [SelectionOption] {
        let parser = JottacloudMountpointXMLParser(data: data)
        return parser.parse().map { mp in
            let subtitle: String
            switch mp.name {
            case "Archive":
                subtitle = "Main storage area (default)"
            case "Sync":
                subtitle = "Synced files from Jottacloud client"
            case "Latest":
                subtitle = "Recently uploaded files"
            case "Links":
                subtitle = "Shared links"
            case "Shared":
                subtitle = "Files shared with you"
            case "Trash":
                subtitle = "Deleted files"
            case "Backup":
                subtitle = "Backup files"
            default:
                subtitle = "Mountpoint"
            }
            return SelectionOption(id: mp.name, title: mp.name, subtitle: subtitle)
        }
    }

    private func defaultJottaMountpoints() -> [SelectionOption] {
        return [
            SelectionOption(id: "Archive", title: "Archive", subtitle: "Main storage area (default)"),
            SelectionOption(id: "Sync", title: "Sync", subtitle: "Synced files from Jottacloud client"),
            SelectionOption(id: "Backup", title: "Backup", subtitle: "Backup files"),
            SelectionOption(id: "Latest", title: "Latest", subtitle: "Recently uploaded files"),
            SelectionOption(id: "Shared", title: "Shared", subtitle: "Files shared with you"),
        ]
    }
}

// MARK: - Jottacloud XML Parsers

/// Parsed device info from Jottacloud XML
struct JottacloudDevice {
    let name: String
    let displayName: String?
    let type: String
}

/// Parsed mountpoint info from Jottacloud XML
struct JottacloudMountpoint {
    let name: String
}

/// XML parser for Jottacloud device list response
class JottacloudDeviceXMLParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var devices: [JottacloudDevice] = []
    private var currentElement = ""
    private var currentName = ""
    private var currentDisplayName = ""
    private var currentType = ""
    private var inDevice = false

    init(data: Data) {
        self.data = data
    }

    func parse() -> [JottacloudDevice] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return devices
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        if elementName == "device" {
            inDevice = true
            currentName = ""
            currentDisplayName = ""
            currentType = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inDevice else { return }
        switch currentElement {
        case "name":
            currentName += string.trimmingCharacters(in: .whitespacesAndNewlines)
        case "display_name":
            currentDisplayName += string.trimmingCharacters(in: .whitespacesAndNewlines)
        case "type":
            currentType += string.trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "device" && inDevice {
            if !currentName.isEmpty {
                devices.append(JottacloudDevice(
                    name: currentName,
                    displayName: currentDisplayName.isEmpty ? nil : currentDisplayName,
                    type: currentType
                ))
            }
            inDevice = false
        }
        currentElement = ""
    }
}

/// XML parser for Jottacloud mountpoint list response
class JottacloudMountpointXMLParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var mountpoints: [JottacloudMountpoint] = []
    private var currentElement = ""
    private var currentName = ""
    private var inMountPoint = false

    init(data: Data) {
        self.data = data
    }

    func parse() -> [JottacloudMountpoint] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return mountpoints
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        if elementName == "mountPoint" {
            inMountPoint = true
            currentName = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inMountPoint, currentElement == "name" else { return }
        currentName += string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "mountPoint" && inMountPoint {
            if !currentName.isEmpty {
                mountpoints.append(JottacloudMountpoint(name: currentName))
            }
            inMountPoint = false
        }
        currentElement = ""
    }
}
