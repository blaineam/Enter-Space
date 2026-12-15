//
//  TVRemoteFormLogic.swift
//  EnterSpaceTV
//
//  Field rules shared by the Apple TV add / edit remote forms: which
//  provider options appear (and in which section), how a field is keyed and
//  labelled, which fields get a path or remote browser, how a saved
//  `remote:path` value splits, which remotes a remote-location picker may
//  offer, and how rclone's `config/dump` reply becomes form values.
//  TVRemoteFormView and TVProviderFormDestination previously each carried a
//  private copy of these rules.
//

import Foundation

enum TVRemoteFormLogic {

    struct OptionGroups {
        var required: [ProviderOptions] = []
        var optional: [ProviderOptions] = []
        var advanced: [ProviderOptions] = []
    }

    /// Option names that hold another remote (`remote:path`) rather than text.
    static let remoteLocationOptions: Set<String> = ["remote", "upstreams", "original", "wrapped"]

    /// Option-name fragments that mark a path-like text field.
    static let pathKeywords = ["path", "root", "folder", "dir", "directory", "bucket"]

    /// Buckets a provider's options. Options hidden from the configurator
    /// (bit 1 of `Hide`, typically OAuth token blobs) are dropped; options
    /// hidden only from the command line (bit 0) stay, because they are
    /// still user-facing in the config flow.
    static func optionGroups(of options: [ProviderOptions]?) -> OptionGroups {
        var groups = OptionGroups()
        for opt in options ?? [] {
            if (opt.hide & 2) != 0 { continue }
            if opt.advanced {
                groups.advanced.append(opt)
            } else if opt.optionRequired {
                groups.required.append(opt)
            } else {
                groups.optional.append(opt)
            }
        }
        return groups
    }

    static func isPathField(_ option: ProviderOptions) -> Bool {
        let name = option.name.lowercased()
        return pathKeywords.contains { name.contains($0) }
    }

    static func isRemoteLocationField(_ option: ProviderOptions) -> Bool {
        remoteLocationOptions.contains(option.name.lowercased())
    }

    static func isRemoteLocationFieldKey(_ key: String) -> Bool {
        remoteLocationOptions.contains(key.lowercased())
    }

    /// Stable map key: rclone's canonical `Name` (what config/dump and
    /// rclone.conf use), then `FieldName`, then a hash of the help text so
    /// two nameless options never share a key.
    static func fieldKey(for option: ProviderOptions) -> String {
        if !option.name.isEmpty { return option.name }
        if !option.fieldName.isEmpty { return option.fieldName }
        return "opt_\(option.help.hashValue)"
    }

    static func displayLabel(for option: ProviderOptions) -> String {
        if !option.fieldName.isEmpty { return option.fieldName.capitalized }
        if !option.name.isEmpty { return option.name.capitalized }
        return "Value"
    }

    /// Providers offered in the picker: excluded types removed, sorted by
    /// description, case-insensitively.
    static func supportedProviders(_ providers: [Provider]) -> [Provider] {
        providers
            .filter { !Provider.excludedProviderTypes.contains($0.typeKey.lowercased()) }
            .sorted { $0.description.lowercased() < $1.description.lowercased() }
    }

    // MARK: remote:path values

    /// Splits "remote:path" at the first colon. Empty input has no remote.
    static func splitRemoteLocation(_ value: String) -> (remote: String, path: String) {
        let parts = value.split(separator: ":", maxSplits: 1)
        let remote = parts.count > 0 && !value.isEmpty ? String(parts[0]) : ""
        let path = parts.count > 1 ? String(parts[1]) : ""
        return (remote, path)
    }

    /// Value after picking a different remote: new name, existing path kept.
    static func replacingRemote(in value: String, with name: String) -> String {
        let parts = value.split(separator: ":", maxSplits: 1)
        let existingPath = parts.count > 1 ? String(parts[1]) : ""
        return "\(name):\(existingPath)"
    }

    /// Value stored after the path browser returns: remote-location fields
    /// keep their "remote:" prefix, plain path fields store the bare path.
    static func valueAfterBrowsing(key: String, remote: String, selectedPath: String) -> String {
        isRemoteLocationFieldKey(key) ? "\(remote):\(selectedPath)" : selectedPath
    }

    /// What the "Path" row shows next to a remote-location field.
    static func remotePathPlaceholder(selectedRemote: String, remotePath: String) -> String {
        if !remotePath.isEmpty { return remotePath }
        return selectedRemote.isEmpty ? "Select a remote first" : "/"
    }

    // MARK: Remote picker

    /// Remotes a remote-location picker may offer. Device-specific bookmarks
    /// and internal dot-remotes never appear; hidden remotes appear only
    /// while this TV is unlocked; the remote being edited is excluded so it
    /// cannot wrap itself.
    static func selectableRemotes(
        _ remotes: [Remote],
        hiddenNames: Set<String>,
        hiddenUnlocked: Bool,
        excluding editingName: String? = nil
    ) -> [Remote] {
        remotes.filter { remote in
            guard let name = remote.name else { return false }
            if let editingName, editingName == name { return false }
            if DeviceIdentifier.isDeviceSpecificRemote(name) { return false }
            if name.hasPrefix(".") { return false }
            if hiddenNames.contains(name) { return hiddenUnlocked }
            return true
        }
    }

    // MARK: config/dump

    /// The dump entry for `name`: exact key first, then case-insensitive.
    static func remoteDict(in root: [String: Any], named name: String) -> [String: Any]? {
        if let direct = root[name] as? [String: Any] { return direct }
        return root.first { $0.key.compare(name, options: .caseInsensitive) == .orderedSame }?.value as? [String: Any]
    }

    /// rclone's RC error envelope is {error, input, path, status}; returns
    /// the message when `root` is one.
    static func rcErrorMessage(in root: [String: Any]) -> String? {
        guard let message = root["error"] as? String, root.keys.contains("status") else { return nil }
        return message
    }

    /// Flattens dump values to the strings the form edits: nulls dropped,
    /// bools "true"/"false", numbers via their description.
    static func normalizedValues(_ dict: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in dict {
            if value is NSNull { continue }
            if let s = value as? String { out[key] = s; continue }
            if let b = value as? Bool { out[key] = b ? "true" : "false"; continue }
            if let n = value as? NSNumber { out[key] = "\(n)"; continue }
            out[key] = String(describing: value)
        }
        return out
    }

    /// Top-level shape note kept for on-device debugging.
    static func dumpDiagnostic(keys: [String]) -> String {
        let sorted = keys.sorted()
        return "JSON keys (\(sorted.count)): \(sorted.prefix(10).joined(separator: ", "))\(sorted.count > 10 ? "…" : "")"
    }

    /// Only non-empty values are sent to rclone.
    static func saveParameters(from fieldValues: [String: String]) -> [String: Any] {
        var params: [String: Any] = [:]
        for (key, value) in fieldValues where !value.isEmpty {
            params[key] = value
        }
        return params
    }
}
