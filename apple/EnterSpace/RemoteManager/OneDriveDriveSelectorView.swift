//
//  OneDriveDriveSelectorView.swift
//  Enter Space
//
//  Created by Blaine Miller on 1/21/26.
//

import SwiftUI

/// View for selecting OneDrive drive type and drive ID after OAuth authentication
struct OneDriveDriveSelectorView: View {
    let remoteName: String
    let onComplete: () -> Void
    let onCancel: () -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var availableDrives: [OneDriveDrive] = []
    @State private var selectedDriveType: OneDriveType = .onedrive
    @State private var selectedDriveId: String = ""
    @State private var customSiteURL: String = ""
    @State private var searchQuery: String = ""
    @State private var searchResults: [SharePointSite] = []
    @State private var isSearching = false

    init(remoteName: String,
         onComplete: @escaping () -> Void,
         onCancel: @escaping () -> Void,
         initialType: OneDriveType = .onedrive,
         initialSiteURL: String = "",
         initialSearchResults: [SharePointSite] = []) {
        self.remoteName = remoteName
        self.onComplete = onComplete
        self.onCancel = onCancel
        _selectedDriveType = State(initialValue: initialType)
        _customSiteURL = State(initialValue: initialSiteURL)
        _searchResults = State(initialValue: initialSearchResults)
    }

    enum OneDriveType: String, CaseIterable, Identifiable {
        case onedrive = "onedrive"
        case sharepoint = "sharepoint"
        case url = "url"
        case search = "search"
        case driveid = "driveid"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .onedrive: return "OneDrive Personal or Business"
            case .sharepoint: return "Root SharePoint Site"
            case .url: return "SharePoint Site (by URL)"
            case .search: return "Search for SharePoint Site"
            case .driveid: return "Manual Drive ID"
            }
        }

        var description: String {
            switch self {
            case .onedrive: return "Access your personal OneDrive or OneDrive for Business"
            case .sharepoint: return "Access the root SharePoint site"
            case .url: return "Enter a SharePoint site URL"
            case .search: return "Search for a SharePoint site by name"
            case .driveid: return "Enter a drive ID manually (advanced)"
            }
        }
    }

    struct OneDriveDrive: Identifiable, Hashable {
        let id: String
        let name: String
        let driveType: String
        let owner: String?

        var displayName: String {
            if let owner = owner {
                return "\(name) (\(owner))"
            }
            return name
        }
    }

    struct SharePointSite: Identifiable {
        let id: String
        let name: String
        let webUrl: String
    }

    var body: some View {
        NavigationStack {
            Form {
                if isLoading {
                    Section {
                        HStack {
                            ProgressView()
                                .padding(.trailing, 8)
                            Text("Loading available drives...")
                                .foregroundColor(.secondary)
                        }
                    }
                } else if let error = errorMessage {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Error loading drives", systemImage: "exclamationmark.triangle")
                                .foregroundColor(.orange)
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    // Still allow manual configuration
                    driveTypeSection
                    manualConfigSection
                } else {
                    driveTypeSection

                    if selectedDriveType == .onedrive && !availableDrives.isEmpty {
                        driveSelectionSection
                    } else if selectedDriveType == .url {
                        urlInputSection
                    } else if selectedDriveType == .search {
                        searchSection
                    } else if selectedDriveType == .driveid {
                        manualConfigSection
                    }
                }
            }
            .navigationTitle("Select OneDrive")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        saveConfiguration()
                    }
                    .disabled(!canSave)
                }
            }
        }
        .onAppear {
            loadAvailableDrives()
        }
        #if os(macOS)
        .frame(minWidth: 450, idealWidth: 500, minHeight: 400, idealHeight: 500)
        #endif
    }

    // MARK: - Sections

    private var driveTypeSection: some View {
        Section("Connection Type") {
            ForEach(OneDriveType.allCases) { type in
                Button {
                    selectedDriveType = type
                    // Reset selections when type changes
                    selectedDriveId = ""
                    customSiteURL = ""
                    searchQuery = ""
                    searchResults = []
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(type.title)
                                .foregroundColor(.primary)
                            Text(type.description)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if selectedDriveType == type {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// De-duplicated drives (API sometimes returns same drive multiple times)
    private var uniqueDrives: [OneDriveDrive] {
        OneDriveSelectorLogic.uniqueDrives(availableDrives)
    }

    private var driveSelectionSection: some View {
        Section("Available Drives") {
            ForEach(uniqueDrives) { drive in
                Button {
                    selectedDriveId = drive.id
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(drive.name)
                                .foregroundColor(.primary)
                            Text("\(drive.driveType) - \(drive.id.prefix(20))...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if selectedDriveId == drive.id {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var urlInputSection: some View {
        Section("SharePoint Site URL") {
            TextField("https://contoso.sharepoint.com/sites/mysite", text: $customSiteURL)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        }
    }

    private var searchSection: some View {
        Section("Search SharePoint Sites") {
            HStack {
                TextField("Search...", text: $searchQuery)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif

                if isSearching {
                    ProgressView()
                } else {
                    Button("Search") {
                        searchSharePointSites()
                    }
                    .disabled(searchQuery.isEmpty)
                }
            }

            if !searchResults.isEmpty {
                ForEach(searchResults) { site in
                    Button {
                        customSiteURL = site.webUrl
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(site.name)
                                    .foregroundColor(.primary)
                                Text(site.webUrl)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if customSiteURL == site.webUrl {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var manualConfigSection: some View {
        Section("Drive ID") {
            TextField("Enter drive ID", text: $selectedDriveId)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif

            Text("You can find the drive ID in the OneDrive or SharePoint URL, or use Microsoft Graph Explorer.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Computed Properties

    private var canSave: Bool {
        OneDriveSelectorLogic.canSave(type: selectedDriveType, driveId: selectedDriveId, siteURL: customSiteURL)
    }

    // MARK: - Actions

    private func loadAvailableDrives() {
        isLoading = true
        errorMessage = nil

        Task {
            do {
                // Get the remote config to extract the OAuth token
                let config = try await rcloneManager.getRemoteConfig(name: remoteName)

                guard config["token"] != nil else {
                    await MainActor.run {
                        errorMessage = String(localized: "No OAuth token found in remote configuration")
                        isLoading = false
                    }
                    return
                }

                // Parse the token JSON to get access_token
                guard let accessToken = OneDriveSelectorLogic.accessToken(fromConfig: config) else {
                    await MainActor.run {
                        errorMessage = String(localized: "Failed to parse OAuth token")
                        isLoading = false
                    }
                    return
                }

                // Call Microsoft Graph API to list drives
                let drives = try await fetchOneDriveDrives(accessToken: accessToken)

                await MainActor.run {
                    availableDrives = drives
                    // Auto-select the first drive if available
                    if let firstDrive = drives.first {
                        selectedDriveId = firstDrive.id
                    }
                    isLoading = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isLoading = false
                }
            }
        }
    }

    private func fetchOneDriveDrives(accessToken: String) async throws -> [OneDriveDrive] {
        // Call Microsoft Graph API to list user's drives
        let url = URL(string: "https://graph.microsoft.com/v1.0/me/drives")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "OneDrive", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"])
        }
        return try OneDriveSelectorLogic.parseDrives(data: data, statusCode: httpResponse.statusCode)
    }

    private func searchSharePointSites() {
        guard !searchQuery.isEmpty else { return }
        isSearching = true

        Task {
            do {
                let config = try await rcloneManager.getRemoteConfig(name: remoteName)

                guard let accessToken = OneDriveSelectorLogic.accessToken(fromConfig: config) else {
                    await MainActor.run {
                        isSearching = false
                    }
                    return
                }

                let sites = try await searchSites(accessToken: accessToken, query: searchQuery)

                await MainActor.run {
                    searchResults = sites
                    isSearching = false
                }
            } catch {
                await MainActor.run {
                    isSearching = false
                }
            }
        }
    }

    private func searchSites(accessToken: String, query: String) async throws -> [SharePointSite] {
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let url = URL(string: "https://graph.microsoft.com/v1.0/sites?search=\(encodedQuery)")!

        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, _) = try await URLSession.shared.data(for: request)
        return OneDriveSelectorLogic.parseSites(data: data)
    }

    private func saveConfiguration() {
        Task {
            do {
                let params = OneDriveSelectorLogic.saveParams(
                    type: selectedDriveType, driveId: selectedDriveId, siteURL: customSiteURL)

                // Use direct config update to avoid triggering OAuth validation
                // The regular config/update endpoint tries to validate OneDrive access
                // which starts a new OAuth server on the same port that may still be in use
                try await rcloneManager.updateRemoteConfigDirect(name: remoteName, parameters: params)

                await MainActor.run {
                    onComplete()
                }
            } catch {
                print("Error saving OneDrive configuration: \(error)")
                await MainActor.run {
                    onComplete() // Still complete to avoid blocking
                }
            }
        }
    }
}

/// The OneDrive selector's parsing and decision rules, free of view state.
enum OneDriveSelectorLogic {
    typealias Drive = OneDriveDriveSelectorView.OneDriveDrive
    typealias Site = OneDriveDriveSelectorView.SharePointSite
    typealias DriveKind = OneDriveDriveSelectorView.OneDriveType

    /// `access_token` out of the remote's stored OAuth token JSON.
    static func accessToken(fromConfig config: [String: String]) -> String? {
        guard let tokenJson = config["token"],
              let tokenData = tokenJson.data(using: .utf8),
              let tokenDict = try? JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
              let accessToken = tokenDict["access_token"] as? String else { return nil }
        return accessToken
    }

    /// The same drive can come back more than once; keep the first of each id.
    static func uniqueDrives(_ drives: [Drive]) -> [Drive] {
        var seen = Set<String>()
        return drives.filter { seen.insert($0.id).inserted }
    }

    /// Whether Done is enabled for the chosen connection type.
    static func canSave(type: DriveKind, driveId: String, siteURL: String) -> Bool {
        switch type {
        case .onedrive, .driveid: return !driveId.isEmpty
        case .sharepoint: return true // the root site needs nothing more
        case .url, .search: return !siteURL.isEmpty
        }
    }

    /// The rclone config parameters Done saves for the chosen type.
    static func saveParams(type: DriveKind, driveId: String, siteURL: String) -> [String: Any] {
        var params: [String: Any] = [:]
        switch type {
        case .onedrive:
            params["drive_type"] = "personal"
            params["drive_id"] = driveId
        case .sharepoint:
            params["drive_type"] = "documentLibrary"
        case .url:
            params["drive_type"] = "documentLibrary"
            if URL(string: siteURL) != nil { params["site_url"] = siteURL }
        case .search:
            params["drive_type"] = "documentLibrary"
            params["site_url"] = siteURL
        case .driveid:
            params["drive_id"] = driveId
        }
        return params
    }

    /// Graph's `/me/drives` answer: an error message from the body when the
    /// status is not 200, otherwise the drives that carry an id, name and type.
    static func parseDrives(data: Data, statusCode: Int) throws -> [Drive] {
        if statusCode != 200 {
            if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let error = errorJson["error"] as? [String: Any],
               let message = error["message"] as? String {
                throw NSError(domain: "OneDrive", code: statusCode, userInfo: [NSLocalizedDescriptionKey: message])
            }
            throw NSError(domain: "OneDrive", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(statusCode)"])
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let drivesArray = json["value"] as? [[String: Any]] else {
            throw NSError(domain: "OneDrive", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to parse drives response"])
        }
        return drivesArray.compactMap { drive -> Drive? in
            guard let id = drive["id"] as? String,
                  let name = drive["name"] as? String,
                  let driveType = drive["driveType"] as? String else { return nil }
            let owner = (drive["owner"] as? [String: Any])?["user"] as? [String: Any]
            return Drive(id: id, name: name, driveType: driveType, owner: owner?["displayName"] as? String)
        }
    }

    /// Graph's `/sites?search=` answer; anything unparseable is an empty list.
    static func parseSites(data: Data) -> [Site] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sitesArray = json["value"] as? [[String: Any]] else { return [] }
        return sitesArray.compactMap { site -> Site? in
            guard let id = site["id"] as? String,
                  let name = site["displayName"] as? String ?? site["name"] as? String,
                  let webUrl = site["webUrl"] as? String else { return nil }
            return Site(id: id, name: name, webUrl: webUrl)
        }
    }
}
