//
//  DeepLinkRoute.swift
//  EnterSpaceShared
//
//  The one table that says what an `enterspace://` URL means.
//
//  Every `enterspace://` URL ends in one of two places: a FEATURE (open the
//  code editor, expand a settings section, show the scheduled syncs) or a
//  REMOTE (browse `enterspace://B2/lestone/Documents`). Telling those apart is
//  purely a question of the host, and until this file existed each platform
//  answered it separately — iOS in `processDeepLink`, macOS in the AppDelegate's
//  `application(_:open:)` — with a third, unreachable copy in `handleURL`.
//
//  The two live tables had drifted: `bandwidth`, `settings`, `offline-files`
//  and `request-files` were known to iOS and unknown to macOS, and no table
//  knew `syncs` at all. That mattered because of how both ended: an unmatched
//  host fell through to "this is a remote name", so `enterspace://syncs` opened
//  an empty "Remote Files - syncs" browser and then raised *"Your device
//  couldn't connect to the server"* — an error alert for a URL that never named
//  a server. The hazard was already known in one spot; `share-drained` carries a
//  comment explaining that without its special case the navigation handler would
//  "treat 'share-drained' as a remote name, try to connect to it, fail, and
//  dismiss whatever the user was just viewing". Every host not on the list had
//  that problem, not just that one.
//
//  So: hosts are classified HERE, once, for both platforms, and the fall-through
//  is no longer a guess. A host becomes a remote only when it matches a remote
//  the user has actually configured; anything else is `.unknownHost`, which call
//  sites log and drop. Which remotes exist is an INPUT (`configuredRemotes`)
//  rather than something this file reaches out for, so the table is testable
//  without an rclone config on disk — `configuredRemoteNames()` is the one
//  helper that does the reaching, and call sites pass its result in.
//
//  Classifying is all this does. What a route DOES still belongs to the
//  platform: macOS opens Time Portal in its own NSWindow where iOS posts a
//  notification, and a route a platform has no UI for is logged and dropped
//  rather than forced. That asymmetry is deliberate and pre-existing; what is
//  no longer per-platform is the question of which hosts are known.
//

import Foundation

/// What an `enterspace://` URL is asking for.
enum DeepLinkRoute: Equatable {
    /// Finder Services, the iOS Share Extension and Shortcuts handing us a
    /// *local* path — `ShareEntryDispatcher` owns these.
    case shareEntry(host: String)
    /// Share Extension wake-up. Carries no destination: the app just has to
    /// come forward so the pending-action drain runs.
    case shareDrained
    /// A File Provider Extension action (`?path=remote:path`).
    case fpeAction(host: String)
    /// Open Settings and expand a section (the resolved section name).
    case settingsSection(String)
    /// The Sync Status widget pointing at ONE scheduled sync (`?id=`).
    case scheduledSyncDetail(id: String?)
    /// The scheduled-syncs window itself.
    case scheduledSyncs
    /// Come to the foreground, nothing more.
    case activate
    /// Browse a configured remote.
    case remote(name: String, path: String)
    /// A host that is neither a known feature nor a configured remote. Log it
    /// and stop — the whole point of this type is that this case does NOT
    /// become a connection attempt.
    case unknownHost(String)

    // MARK: - The table

    /// Local-path entry points dispatched by `ShareEntryDispatcher`.
    static let shareEntryHosts: Set<String> = [
        "open-editor", "open-gallery", "open-gallery-folder", "add-folder",
    ]

    /// File Provider Extension actions. All take `?path=remote:path`.
    static let fpeActionHosts: Set<String> = [
        "code-editor", "media-gallery", "public-link", "request-files", "timeportal",
    ]

    /// Hosts that open the scheduled-syncs WINDOW.
    ///
    /// All three spellings are accepted on purpose. `scheduled-sync` (singular,
    /// with `?id=`) is the one the Sync Status widget builds and it means
    /// something narrower — *that* sync's detail — so it is deliberately NOT in
    /// this set. The plural/bare spellings are what a person types into
    /// Shortcuts or Terminal, and guessing wrong between `sync` and `syncs` used
    /// to produce a connection error, so both resolve here along with the
    /// explicit `scheduled-syncs`.
    ///
    /// `sync` previously meant "open Settings at the Offline Files section" on
    /// iOS. Nothing in the app or the widgets ever built that URL, and the
    /// reported intent of `enterspace://sync` is this window; `offline-files`
    /// remains the unambiguous host for that settings section.
    static let scheduledSyncsHosts: Set<String> = [
        "sync", "syncs", "scheduled-syncs",
    ]

    // MARK: - Routing

    /// Classify `url`. Returns `nil` when this is not an `enterspace:` URL at
    /// all (a `file://` open, say) so callers can keep their own handling.
    ///
    /// `configuredRemotes` is the set of remote names from rclone.conf — see
    /// `configuredRemoteNames()`. An empty set means no remote can be named,
    /// so every unmatched host is `.unknownHost`.
    static func route(for url: URL, configuredRemotes: Set<String>) -> DeepLinkRoute? {
        guard url.scheme == "enterspace" else { return nil }

        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems

        if let host = url.host, !host.isEmpty {
            if shareEntryHosts.contains(host) { return .shareEntry(host: host) }
            if host == "share-drained" { return .shareDrained }
            if fpeActionHosts.contains(host) { return .fpeAction(host: host) }
            // Singular-with-id before the plural window hosts: different route,
            // adjacent spelling.
            if host == "scheduled-sync" {
                return .scheduledSyncDetail(
                    id: queryItems?.first(where: { $0.name == "id" })?.value)
            }
            if scheduledSyncsHosts.contains(host) { return .scheduledSyncs }
            if let section = settingsSection(for: host, queryItems: queryItems) {
                return .settingsSection(section)
            }
            // The File Provider UI's "Open Enter Space" button after an auth
            // failure. Its `?path=` is not consumed yet; bringing the app
            // forward is the whole of the button's promise.
            if host == "open" { return .activate }
        }

        // Navigation: `enterspace://<remote>/<path>`, or the `enterspace:<remote>/<path>`
        // form the app builds for itself when the FPE reports a failed path.
        guard let (name, path) = remoteAndPath(in: url) else {
            // Bare `enterspace://` — the extension's plain "open the app" link.
            return .activate
        }
        guard configuredRemotes.contains(name) else { return .unknownHost(name) }
        return .remote(name: name, path: path)
    }

    /// Settings hosts and the disclosure section each expands.
    private static func settingsSection(
        for host: String, queryItems: [URLQueryItem]?
    ) -> String? {
        switch host {
        case "bandwidth":
            return "bandwidth"
        case "offline-files":
            return "sync"
        case "settings":
            return queryItems?.first(where: { $0.name == "section" })?.value ?? "sync"
        default:
            return nil
        }
    }

    /// Split a navigation URL into its remote name and path, percent-decoding
    /// both. `nil` when there is nothing to split (bare `enterspace://`).
    ///
    /// The remote name is decoded here because it is percent-ENCODED at the
    /// other end — `WidgetSnapshotBridge.storageDeepLink` has to, or a remote
    /// called "My Drive" breaks host parsing.
    private static func remoteAndPath(in url: URL) -> (name: String, path: String)? {
        let fullPath: String
        if let host = url.host, !host.isEmpty {
            fullPath = host + url.path
        } else {
            let urlString = url.absoluteString
            guard let schemeRange = urlString.range(of: "enterspace:") else { return nil }
            fullPath = String(urlString[schemeRange.upperBound...])
        }

        let components = fullPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard !components.isEmpty else { return nil }

        let rawName = String(components[0])
        let name = rawName.removingPercentEncoding ?? rawName
        let path: String
        if components.count > 1 {
            let rawPath = String(components[1])
            path = "/" + (rawPath.removingPercentEncoding ?? rawPath)
        } else {
            path = "/"
        }
        return (name, path)
    }

    // MARK: - Configured remotes

    /// The remote names the user actually has, read from the plaintext working
    /// copy of rclone.conf. Empty when there is no config to read — which is
    /// the honest answer: with no config, no host names a remote.
    ///
    /// Read straight from disk rather than from an `RcloneManager` because URLs
    /// arrive before any manager exists (a cold launch *is* the URL open), and
    /// `RcloneManager` is instantiated per-view with no shared instance to ask.
    static func configuredRemoteNames() -> Set<String> {
        guard let confURL = RcloneWorkingConfig.confURL,
              let text = try? String(contentsOf: confURL, encoding: .utf8) else {
            return []
        }
        return Set(sectionNames(in: text))
    }

    /// `[name]` headers of an INI config, in order.
    static func sectionNames(in config: String) -> [String] {
        config.components(separatedBy: .newlines).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 else {
                return nil
            }
            return String(trimmed.dropFirst().dropLast())
        }
    }
}
