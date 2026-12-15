//
//  WriteRoutingConfig.swift
//  Enter Space
//
//  Read-only view of the FPE write-routing configuration, plus pure helpers
//  for deciding whether a given item identifier needs root-parent treatment
//  and for building redirected identifiers from root-level create requests.
//
//  Lives in EnterSpaceShared so it's accessible from both the main app and the
//  FPE target. Has no UI or I/O of its own — it only inspects identifier
//  strings + the SharedData-backed settings.
//
//  Identifier conventions inherited from the existing FPE:
//    - Item identifiers are slash-joined: "<remoteName>/<sub>/<path>".
//    - A bare remote name ("pcloud") is the remote's root.
//    - There is no leading slash in identifiers.
//    - Parent derivation drops the last `/`-component, falling back to
//      .rootContainer when only one component remains.
//
//  The routing feature overlays this convention with one rule:
//    A direct child of the configured destination (and only a direct child)
//    "looks like" a child of .rootContainer to NSFileProvider. Deeper
//    descendants behave normally.
//

import Foundation
// FileProvider is iOS/macOS only — tvOS doesn't have it, and this file lives
// in EnterSpaceShared which is compiled into all targets including EnterSpaceTV.
// The only FileProvider-typed surface is the NSFileProviderItemIdentifier
// convenience overload below, which is also gated behind the same condition.
#if canImport(FileProvider)
import FileProvider
#endif

/// Snapshot of the routing configuration at a moment in time.
/// Capture this once at the start of an FPE operation so a setting change
/// mid-flight can't produce inconsistent decisions.
struct WriteRoutingConfig: Equatable {

    /// Master gate. False ⇒ all helpers below behave as if routing is off.
    let isEnabled: Bool

    /// Remote name. nil when no remote is selected.
    let remoteName: String?

    /// Path under the remote, normalized to no leading/trailing slash.
    /// "" means the remote's root.
    let path: String

    /// Snapshot the current config from SharedData. Cheap — just a few
    /// UserDefaults reads — so callers can call this freely.
    static var current: WriteRoutingConfig {
        WriteRoutingConfig(
            isEnabled: SharedData.writeRoutingEnabled,
            remoteName: SharedData.writeRoutingRemote,
            path: SharedData.writeRoutingPath
        )
    }

    /// True when the config is enabled AND has a usable destination. Anywhere
    /// else in the codebase that needs to short-circuit "routing on but broken"
    /// should check this.
    var isFullyConfigured: Bool {
        guard isEnabled, let remote = remoteName, !remote.isEmpty else { return false }
        // The remote must currently be in the enabled-remotes list, otherwise the
        // existing String.remote parser won't recognise it and identifiers built
        // from this config will silently fail to resolve.
        return SharedData.enabledRemotes.contains(remote)
    }

    /// The identifier of the destination folder itself (the thing whose direct
    /// children appear at FPE root). "" path = the remote's root identifier.
    var destinationIdentifier: String? {
        guard let remote = remoteName else { return nil }
        return path.isEmpty ? remote : "\(remote)/\(path)"
    }

    /// Normalize a user-entered path: strip leading/trailing slashes, collapse
    /// duplicate slashes. Used by both the SharedData setter and the settings UI.
    static func normalize(path raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading/trailing slashes
        var s = trimmed
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        // Collapse runs of slashes (defensive — user could paste "Inbox//iOS Saves")
        while s.contains("//") {
            s = s.replacingOccurrences(of: "//", with: "/")
        }
        return s
    }
}

// MARK: - Resolver

/// Pure helpers around a WriteRoutingConfig snapshot. None of these touch
/// UserDefaults — pass in a `current` snapshot at the top of an operation.
enum WriteRoutingResolver {

    /// True if `identifier` is a direct child of the routing destination —
    /// the case where FileProviderItem.parentItemIdentifier should report
    /// .rootContainer instead of the real parent path.
    ///
    /// Direct child means: identifier path == "<destinationIdentifier>/<name>"
    /// for some `name` that doesn't itself contain a slash.
    /// Deeper descendants (e.g. routed/Projects/file.txt) return false here —
    /// only the top level gets re-parented to root.
    static func isDirectChildOfRoutedRoot(_ identifier: String, config: WriteRoutingConfig) -> Bool {
        guard config.isFullyConfigured,
              let dest = config.destinationIdentifier else { return false }
        // Build the prefix we'd expect: "<dest>/"
        let prefix = dest + "/"
        guard identifier.hasPrefix(prefix) else { return false }
        let rest = identifier.dropFirst(prefix.count)
        // Direct child ⇒ no further slash in the remainder
        return !rest.contains("/")
    }

    #if canImport(FileProvider)
    /// Convenience overload that snapshots the current config.
    /// iOS/macOS only — tvOS doesn't have the FileProvider framework.
    static func isDirectChildOfRoutedRoot(_ identifier: NSFileProviderItemIdentifier) -> Bool {
        isDirectChildOfRoutedRoot(identifier.rawValue, config: .current)
    }
    #endif

    /// For a create-at-root request from another app (parentItemIdentifier ==
    /// .rootContainer), produce the identifier the item should ACTUALLY live at.
    /// Returns nil when routing is off / misconfigured / collides with an
    /// existing enabled remote name (remote names win — see SharedData notes).
    ///
    /// - Parameters:
    ///   - filename: The filename the create request supplies.
    ///   - config: Snapshot to consult (defaults to `.current`).
    static func redirectedIdentifierForRootCreate(
        filename: String,
        config: WriteRoutingConfig = .current
    ) -> String? {
        guard config.isFullyConfigured,
              let dest = config.destinationIdentifier else { return nil }
        // Collision rule: a routed item named the same as an enabled remote at root
        // would shadow the remote in browse — but our enumeration rule is "remote
        // names win," so we proactively refuse the create with that name. The caller
        // sees a nil result and surfaces an error (e.g. "filename already exists").
        if SharedData.enabledRemotes.contains(filename) {
            return nil
        }
        // Sanitize: filenames containing slashes would warp the identifier scheme.
        // Reject any such name; the OS rarely sends them but defensive checks here
        // save us from "where did this nested folder come from?" debugging later.
        if filename.contains("/") || filename.isEmpty {
            return nil
        }
        return "\(dest)/\(filename)"
    }

    /// For root enumeration: filter routed-at-root items so that any whose
    /// filename matches an enabled remote name is dropped (remote names win).
    ///
    /// - Parameter routedChildIdentifiers: The list of direct-child identifiers
    ///   under the routing destination (i.e. what an rclone ls of the destination
    ///   would produce, normalized to full identifier form).
    /// - Returns: The same list minus any whose last `/`-component is in `enabledRemotes`.
    static func filterCollisionsWithEnabledRemotes(
        _ routedChildIdentifiers: [String],
        enabledRemotes: [String]
    ) -> [String] {
        let blocked = Set(enabledRemotes)
        return routedChildIdentifiers.filter { id in
            // Take the last `/`-component as the visible filename
            let name = id.split(separator: "/").last.map(String.init) ?? id
            return !blocked.contains(name)
        }
    }
}
