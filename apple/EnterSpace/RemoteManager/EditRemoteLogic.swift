//
//  EditRemoteLogic.swift
//  Enter Space
//
//  The pure decisions behind the Edit Remote screen, split out of
//  `EditRemoteView` so they can be unit-tested without a window: which schema
//  options are shown (and in which section), which edited fields are written
//  back to rclone.conf versus deleted from it, and the Google-credential rules.
//

import Foundation

enum EditRemoteLogic {

    /// Providers whose Edit screen offers "Re-authenticate".
    static let oauthProviders: Set<String> = [
        "drive", "onedrive", "dropbox", "box", "pcloud", "yandex",
        "googlephotos", "sharefile", "putio", "hubic", "google cloud storage"
    ]

    static func requiresOAuth(_ remoteType: String) -> Bool {
        oauthProviders.contains(remoteType.lowercased())
    }

    /// Visible schema options, one per name (the required variant wins when a
    /// provider lists the same option twice), in first-appearance order.
    static func uniqueOptions(_ all: [ProviderOptions]) -> [ProviderOptions] {
        let visible = all.filter { $0.hide == 0 }
        var byName: [String: ProviderOptions] = [:]
        for option in visible {
            if let existing = byName[option.name] {
                if option.optionRequired && !existing.optionRequired {
                    byName[option.name] = option
                }
            } else {
                byName[option.name] = option
            }
        }
        var seen = Set<String>()
        return visible.compactMap { option in
            if seen.contains(option.name) { return nil }
            seen.insert(option.name)
            return byName[option.name]
        }
    }

    /// Required / Optional / Advanced buckets. `forced` names are promoted to
    /// Required regardless of the schema (Google's own-credentials fields).
    static func sections(for unique: [ProviderOptions],
                         forcedRequired forced: Set<String>) -> [EditRemoteView.SectionType: [ProviderOptions]] {
        [
            .required: unique.filter { $0.optionRequired || forced.contains($0.name) },
            .optional: unique.filter { !$0.advanced && !$0.optionRequired && !forced.contains($0.name) },
            .advanced: unique.filter { $0.advanced && !$0.optionRequired && !forced.contains($0.name) },
        ]
    }

    /// What Save writes: `updated` goes to config/update, `deleteKeys` are
    /// physically removed afterwards (rclone ignores empty values on update).
    struct SavePlan {
        var updated: [String: Any] = [:]
        var deleteKeys: [String] = []
    }

    static func savePlan(params: [String: Any],
                         originalParams: [String: String],
                         passwordFields: Set<String>,
                         passwordFieldsWithValues: Set<String>,
                         passwordSentinel: String) -> SavePlan {
        var plan = SavePlan()
        for (key, value) in params {
            if let stringValue = value as? String {
                if passwordFields.contains(key) {
                    if stringValue == passwordSentinel {
                        // Never touched: keep the stored (obscured) password.
                        continue
                    } else if stringValue.isEmpty {
                        // Explicitly cleared: delete, but only if there was one.
                        if passwordFieldsWithValues.contains(key) {
                            plan.deleteKeys.append(key)
                        }
                    } else {
                        plan.updated[key] = stringValue
                    }
                } else if !stringValue.isEmpty {
                    plan.updated[key] = stringValue
                } else if originalParams[key] != nil {
                    plan.deleteKeys.append(key)
                }
            } else if let boolValue = value as? Bool {
                plan.updated[key] = boolValue
            }
        }
        return plan
    }

    private static func trimmed(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// Google remotes must carry both halves of the user's own OAuth client.
    static func googleCredentialsEntered(_ params: [String: Any]) -> Bool {
        !trimmed(params["client_id"] as? String).isEmpty
            && !trimmed(params["client_secret"] as? String).isEmpty
    }

    /// True when the loaded config still lacks its own Google credentials, or
    /// the migration is flagged pending for this remote.
    static func isMissingGoogleCredentials(originalParams: [String: String],
                                           reauthPending: Bool) -> Bool {
        trimmed(originalParams["client_id"]).isEmpty
            || trimmed(originalParams["client_secret"]).isEmpty
            || reauthPending
    }

    /// New Google credentials only complete half the migration: a changed id or
    /// secret chains straight into the browser re-auth after saving.
    static func googleCredentialsChanged(params: [String: Any],
                                         originalParams: [String: String]) -> Bool {
        trimmed(params["client_id"] as? String) != trimmed(originalParams["client_id"])
            || trimmed(params["client_secret"] as? String) != trimmed(originalParams["client_secret"])
    }
}
