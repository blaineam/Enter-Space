//
//  StringOptionView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif


struct StringOptionView: View {
    /// Sentinel stored in `params` for password fields that have an existing obscured value.
    /// Saving with this value = keep the existing password unchanged.
    /// Saving with "" = clear/delete the password option.
    static let passwordPlaceholder = "••••••••"

    let option: ProviderOptions
    @Binding var params: [String: Any]
    var remoteName: String? = nil  // The current remote being edited (for path browsing)
    /// Password fields that have existing saved values (cleared on load to avoid double-obscuring)
    var passwordFieldsWithValues: Set<String> = []

    @EnvironmentObject private var rcloneManager: RcloneManager
    #if os(macOS)
    @StateObject private var volumeManager = VolumeManager.shared
    #endif

    @State private var text: String = ""

    // Location picker state for remote/path options
    @State private var selectedLocationType: LocationType = .local
    @State private var pathText: String = ""
    @State private var selectedRemoteName: String? = nil
    @State private var isInitialLoad = true  // Track initial load to avoid clearing path

    /// rclone option fields that hold an SSH/identity key file path. We render a
    /// chooser backed by SSHKeyManager for these so users don't have to first
    /// export-to-disk and then paste the path.
    private static let sshKeyFileOptionNames: Set<String> = ["key_file"]

    private var isSSHKeyFileField: Bool {
        Self.sshKeyFileOptionNames.contains(option.name.lowercased())
    }

    /// Check if this option is a password/secret field that should be concealed.
    /// `key_file` is excluded because it holds a path (and we render a picker).
    private var isSecretField: Bool {
        if isSSHKeyFileField { return false }
        let name = option.name.lowercased()
        let secretKeywords = ["password", "secret", "token", "key", "credential", "auth", "pass"]
        return secretKeywords.contains { name.contains($0) } || option.isPassword
    }

    /// Check if this option is a "remote" field that can point to local OR remote locations
    /// These need the full Location + Path picker UI
    private var isRemoteLocationField: Bool {
        let name = option.name.lowercased()
        // Common remote-pointing options across different remote types:
        // - "remote" in alias, crypt, chunker, compress, combine, hasher remotes
        // - "upstreams" in union remotes
        // - "original" and "wrapped" in some remotes
        let remoteOptions = ["remote", "upstreams", "original", "wrapped"]
        return remoteOptions.contains(name)
    }

    /// Check if this option is a path field that could use a folder picker (relative to current remote)
    private var isPathField: Bool {
        let name = option.name.lowercased()
        let pathKeywords = ["path", "root", "folder", "dir", "directory", "bucket"]
        return pathKeywords.contains { name.contains($0) }
    }

    /// Available remotes (excluding the current one being edited to avoid circular references)
    private var availableRemotes: [Remote] {
        rcloneManager.remotes.filter { $0.name != remoteName }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isSSHKeyFileField {
                SSHKeyFileOptionView(
                    optionName: option.name,
                    placeholder: option.defaultStr,
                    text: $text,
                    onChange: updateParam
                )
                .onAppear { loadTextValue() }
            } else if isSecretField {
                secretFieldView
            } else if isRemoteLocationField {
                remoteLocationFieldView
            } else if isPathField && remoteName != nil {
                pathFieldView
            } else {
                regularFieldView
            }
        }
        .contextMenu {
            Button(action: {
                let message = buildHelpMessage(for: option)
                alertMessage = message
                showingAlert = true
            }) {
                Text("Show Help")
                Image(systemName: "info.circle")
            }
        }
    }

    // MARK: - Secret Field

    private var secretFieldView: some View {
        HStack {
            Text(option.name)

            SecureInputField(
                // When in placeholder state: show "••••••••" as the placeholder hint so the
                // field looks like it has a value set. The toggle is hidden — the user can't
                // peek at (or copy) the sentinel. Once they type a new value the field reverts
                // to normal behaviour (toggle re-appears, placeholder becomes option.defaultStr).
                isPasswordPlaceholderState ? StringOptionView.passwordPlaceholder : option.defaultStr,
                text: $text,
                showToggle: !isPasswordPlaceholderState
            )
            .onChange(of: text) { _, newValue in
                updateParam(newValue)
            }
            .onAppear {
                loadTextValue()
            }
        }
    }

    // MARK: - Remote Location Field (uses shared LocationPathPicker)

    /// Handle location type changes from LocationPathPicker
    private func handleLocationTypeChange(_ newType: LocationType) {
        selectedLocationType = newType
        switch newType {
        case .local:
            selectedRemoteName = nil
        case .externalVolume:
            selectedRemoteName = nil
        case .remote(let name):
            selectedRemoteName = name
        }
    }

    private var remoteLocationFieldView: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            LocationPathPicker(
                label: option.name,
                locationType: Binding(
                    get: { selectedLocationType },
                    set: { newValue in
                        handleLocationTypeChange(newValue)
                        // Don't clear path on initial load
                        if !isInitialLoad {
                            pathText = ""
                        }
                        updateRemoteLocationParam()
                    }
                ),
                path: Binding(
                    get: { pathText },
                    set: { newValue in
                        pathText = newValue
                        updateRemoteLocationParam()
                    }
                ),
                remoteName: $selectedRemoteName,
                volumePath: .constant(nil),
                remotes: availableRemotes,
                volumes: volumeManager.externalVolumes,
                showLocationPicker: true
            )
            #else
            LocationPathPicker(
                label: option.name,
                locationType: Binding(
                    get: { selectedLocationType },
                    set: { newValue in
                        handleLocationTypeChange(newValue)
                        // Don't clear path on initial load
                        if !isInitialLoad {
                            pathText = ""
                        }
                        updateRemoteLocationParam()
                    }
                ),
                path: Binding(
                    get: { pathText },
                    set: { newValue in
                        pathText = newValue
                        updateRemoteLocationParam()
                    }
                ),
                remoteName: $selectedRemoteName,
                volumePath: .constant(nil),
                remotes: availableRemotes,
                volumes: [],
                showLocationPicker: true
            )
            #endif
        }
        .onAppear {
            parseRemoteLocationValue()
        }
    }

    // MARK: - Path Field (relative to current remote)

    private var pathFieldView: some View {
        HStack {
            Text(option.name)

            LocationPathPicker(
                label: "",
                locationType: Binding.constant(LocationType.remote(name: remoteName!)),
                path: $text,
                remoteName: Binding.constant(remoteName),
                volumePath: Binding<String?>.constant(nil),
                remotes: [],
                volumes: [],
                showLocationPicker: false
            )
            .onChange(of: text) { _, newValue in
                updateParam(newValue)
            }
            .onAppear {
                loadTextValue()
            }
        }
    }

    // MARK: - Regular Field

    private var regularFieldView: some View {
        HStack {
            Text(option.name)

            StandardTextField(
                option.defaultStr,
                text: $text,
                keyboardType: option.type == "int" ? .number : .default
            )
            .onChange(of: text) { _, newValue in
                updateParam(newValue)
            }
            .onAppear {
                loadTextValue()
            }
        }
    }

    // MARK: - Helpers

    @State private var showingAlert = false
    @State private var alertMessage = ""

    private func buildHelpMessage(for option: ProviderOptions) -> String {
        var message = option.help
        if let examples = option.examples, !examples.isEmpty {
            message += "\nExamples: "
            message += examples.map { "\($0.value ?? "") (\($0.help ?? "No description"))" }.joined(separator: "\n")
        }
        return message
    }

    /// True when a password field has an existing saved value and the user hasn't interacted
    /// with it yet. In this state the field shows placeholder dots with no visibility toggle.
    private var isPasswordPlaceholderState: Bool {
        guard isSecretField && passwordFieldsWithValues.contains(option.name) else { return false }
        return (params[option.name] as? String) == StringOptionView.passwordPlaceholder
    }

    private func loadTextValue() {
        if let value = params[option.name] as? String {
            // Show empty field for the sentinel — the placeholder dots are rendered via the
            // placeholder string so the user can simply type to set a new password.
            if value == StringOptionView.passwordPlaceholder {
                text = ""
            } else {
                text = value
            }
        }
    }

    private func updateParam(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Always store the value (even empty string) so saveChanges() can distinguish
        // "field was cleared" from "field was never in the config".
        params[option.name] = trimmed
    }

    /// Parse the current param value to set location type and path
    /// Format can be: "/local/path" or "remotename:path"
    private func parseRemoteLocationValue() {
        defer {
            // Mark initial load as complete after parsing
            // Use DispatchQueue to ensure this runs after SwiftUI processes the state changes
            DispatchQueue.main.async {
                isInitialLoad = false
            }
        }

        guard let value = params[option.name] as? String, !value.isEmpty else {
            selectedLocationType = .local
            pathText = ""
            selectedRemoteName = nil
            return
        }

        // Check if it's a remote:path format
        if let colonIndex = value.firstIndex(of: ":") {
            let potentialRemote = String(value[..<colonIndex])
            let path = String(value[value.index(after: colonIndex)...])

            // Check if the part before colon is a known remote
            if rcloneManager.remotes.contains(where: { $0.name == potentialRemote }) {
                selectedRemoteName = potentialRemote
                pathText = path
                selectedLocationType = .remote(name: potentialRemote)
                return
            }
        }

        // It's a local path
        selectedRemoteName = nil
        pathText = value

        #if os(macOS)
        // Check if it's an external volume path
        var foundVolume = false
        for volume in volumeManager.externalVolumes {
            if value.hasPrefix(volume.path) {
                selectedLocationType = .externalVolume(path: volume.path)
                foundVolume = true
                break
            }
        }
        if !foundVolume {
            selectedLocationType = .local
        }
        #else
        selectedLocationType = .local
        #endif
    }

    /// Update the param with the combined remote:path or just path
    private func updateRemoteLocationParam() {
        let value: String
        switch selectedLocationType {
        case .local, .externalVolume:
            value = pathText
        case .remote(let name):
            if pathText.isEmpty {
                value = "\(name):"
            } else {
                value = "\(name):\(pathText)"
            }
        }

        if !value.isEmpty && value != ":" {
            params[option.name] = value
        } else {
            params.removeValue(forKey: option.name)
        }
    }

}

