//
//  RemotePreset.swift
//  Enter Space
//
//  A preset is an entry in Add Remote that creates an ORDINARY remote of an
//  existing rclone backend with some of its options filled in and hidden, for
//  a service whose rclone backend is not the best way to reach it.
//
//  The first one is "pCloud (SFTP)". pCloud's own API refuses the file calls
//  that edit a file in place to rclone's OAuth app (error 2003, see
//  docs/FSKIT.md §31.5), so a native `pcloud` remote replaces a changed file
//  whole. pCloud's SFTP gateway (sftp.pcloud.com, esftp.pcloud.com for EU
//  accounts) edits in place through the `sftp` backend: a 31-byte patch into a
//  3 MiB film took 44 ms in the live probe of 2026-10-23. The preset lets a
//  person get that without knowing the host names: it creates a plain `sftp`
//  remote (same code path, same obscured password, same host-key handling as
//  the SFTP entry) with the host and port prefilled and the key-file options
//  hidden, because the gateway takes a password only.
//
//  Everything here is pure so `RemotePresetTests` can pin the config that
//  reaches rclone without a window.
//

import Foundation

struct RemotePreset: Identifiable {

    /// One host a preset can connect to; the form shows a picker when there
    /// are several (pCloud keeps US and EU accounts on different gateways).
    struct HostChoice: Identifiable, Equatable {
        let id: String
        let title: LocalizedStringResource
        let host: String

        static func == (lhs: HostChoice, rhs: HostChoice) -> Bool {
            lhs.id == rhs.id && lhs.host == rhs.host
        }
    }

    /// The provider key the picker and `RemoteOptionsView` see in place of an
    /// rclone type name. Never a real rclone type: `resolve` swaps in `baseType`.
    let id: String
    /// What the picker shows. Brand names stay as they are in every locale.
    let title: String
    /// The rclone backend the created remote really is.
    let baseType: String
    /// Which provider's icon to show in the picker.
    let iconProvider: String
    /// Written into every remote the preset creates, after the person's own
    /// values are dropped for the hidden options.
    let fixedParameters: [String: String]
    /// The hosts to choose from; the first is the default.
    let hostChoices: [HostChoice]
    /// Schema options the form does not show (prefilled, or meaningless here).
    let hiddenOptions: Set<String>
    /// Schema options lifted into the Required section and checked before Next.
    let requiredOptions: [String]
    /// One line under a field, keyed by option name.
    let fieldHelp: [String: LocalizedStringResource]
    /// Lines rendered under the form.
    let footer: [LocalizedStringResource]
    /// The remote's storage can write at an offset, so the Enter Space volume
    /// edits its files in place (the volume follows the backend's own
    /// capability; this only tells the person up front).
    let supportsInPlaceEdits: Bool

    var defaultHostChoiceID: String { hostChoices.first?.id ?? "" }

    func hostChoice(withID id: String) -> HostChoice? {
        hostChoices.first { $0.id == id } ?? hostChoices.first
    }

    // MARK: - Resolving what rclone gets

    struct Resolved: Equatable {
        let type: String
        let parameters: [String: String]
    }

    /// The `config/create` payload for what the person typed: the hidden
    /// options are dropped (a stale `host` from the schema's default must not
    /// override the gateway), the fixed values and the chosen host are added,
    /// and everything else passes through untouched. Booleans become rclone's
    /// `true`/`false` strings, as the INI stores them.
    func resolve(params: [String: Any], hostChoiceID: String) -> Resolved {
        var out: [String: String] = [:]
        for (key, value) in params where !hiddenOptions.contains(key) {
            switch value {
            case let string as String:
                if !string.isEmpty { out[key] = string }
            case let bool as Bool:
                out[key] = bool ? "true" : "false"
            case let number as NSNumber:
                out[key] = number.stringValue
            default:
                continue
            }
        }
        for (key, value) in fixedParameters { out[key] = value }
        if let choice = hostChoice(withID: hostChoiceID) {
            out["host"] = choice.host
        }
        return Resolved(type: baseType, parameters: out)
    }

    /// The required options the person left empty, in form order.
    func missingRequired(in params: [String: Any]) -> [String] {
        requiredOptions.filter { name in
            ((params[name] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    // MARK: - Catalogue

    static let pcloudSFTP = RemotePreset(
        id: "pcloud-sftp",
        title: "pCloud (SFTP)",
        baseType: "sftp",
        iconProvider: "pcloud",
        fixedParameters: ["port": "22"],
        hostChoices: [
            HostChoice(id: "us", title: "United States (sftp.pcloud.com)", host: "sftp.pcloud.com"),
            HostChoice(id: "eu", title: "Europe (esftp.pcloud.com)", host: "esftp.pcloud.com"),
        ],
        // host and port are prefilled; the gateway takes a password, so the key
        // and agent options can only mislead. Advanced options stay available.
        hiddenOptions: ["host", "port", "key_pem", "key_file", "key_file_pass", "pubkey", "pubkey_file",
                        "key_use_agent", "ask_password", "ssh"],
        requiredOptions: ["user", "pass"],
        fieldHelp: [
            "user": "The email address you sign in to pCloud with.",
            "pass": "Your pCloud password. It is stored obscured, as for every SFTP remote.",
        ],
        footer: [
            "pCloud over SFTP lets apps edit a file on the Enter Space volume in place: a tag written into a film sends just those bytes instead of uploading the film again.",
            "pCloud's Crypto folder is not reachable over SFTP; everything else in the account is.",
            "On the first connection from a new device, pCloud emails you “New login attempt. Is this you?”. Approve it, then connect again if the first attempt was refused.",
        ],
        supportsInPlaceEdits: true
    )

    static let all: [RemotePreset] = [pcloudSFTP]

    /// Provider types whose entry each preset is listed right after. Falls
    /// back to the base backend's entry, then the end of the list.
    private static let anchors: [String: String] = ["pcloud-sftp": "pcloud"]

    static func preset(for providerName: String) -> RemotePreset? {
        let key = providerName.lowercased()
        return all.first { $0.id == key }
    }

    static func isPreset(_ providerName: String) -> Bool {
        preset(for: providerName) != nil
    }

    /// The Add Remote picker's list: rclone's providers with each preset
    /// inserted after its anchor, carrying the base backend's option schema.
    /// A preset whose backend rclone does not offer is left out. Calling this
    /// on its own result adds nothing.
    static func pickerProviders(from providers: [Provider]) -> [Provider] {
        var list = providers.filter { !isPreset($0.typeKey) }
        for preset in all {
            guard let base = list.first(where: { $0.typeKey.lowercased() == preset.baseType }) else { continue }
            let entry = Provider(name: preset.id, description: preset.title, prefix: preset.id, options: base.options)
            let anchorTypes = [anchors[preset.id], preset.baseType].compactMap { $0 }
            if let anchorIndex = anchorTypes.lazy
                .compactMap({ type in list.firstIndex { $0.typeKey.lowercased() == type } }).first {
                list.insert(entry, at: anchorIndex + 1)
            } else {
                list.append(entry)
            }
        }
        return list
    }
}
