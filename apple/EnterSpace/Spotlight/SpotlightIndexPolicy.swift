//
//  SpotlightIndexPolicy.swift
//  Enter Space
//
//  The single privacy gate for Core Spotlight indexing. EVERY call site
//  that emits a searchable item must pass `shouldIndex(...)` — the rules
//  live here, at the engine level, so no UI (or future caller) can bypass
//  them.
//
//  Hard rules (no toggle, ever):
//  - Hidden content is never indexed: dotfiles, files inside dot-
//    directories (recursive), and anything carrying the on-disk hidden
//    flag (URLResourceKey.isHiddenKey, covers chflags-hidden files whose
//    names don't start with ".").
//  - Private sources are never indexed: remotes the user has marked as
//    hidden (the TV hidden-remotes list — the app's "this remote is
//    private" signal) are excluded entirely, names and all.
//
//  Default-off rule (explicit per-remote opt-in required):
//  - Encrypted sources — rclone "crypt" remotes, plus any remote whose
//    wrapper chain (alias/chunker/compress/hasher/union/combine) reaches a
//    crypt — are NOT indexed at all (no content, no names, no metadata)
//    unless the user opts that specific remote in via
//    SpotlightSettings.enabledEncryptedSources. The global indexing toggle
//    being ON does not override this.
//

import Foundation

enum SpotlightIndexPolicy {

    // MARK: - Hidden content (absolute)

    /// True when any component of a (slash-separated, remote-relative)
    /// path starts with "." — the file itself is a dotfile, or one of its
    /// ancestor directories is hidden. Applies identically to local walks
    /// and rclone listings.
    static func isHiddenPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    /// True when the file itself (or any ancestor up to — not including —
    /// `root`) carries the on-disk hidden flag. Catches chflags-hidden
    /// items whose names don't start with ".".
    static func isHiddenOnDisk(_ url: URL, upTo root: URL? = nil) -> Bool {
        let rootPath = root?.standardizedFileURL.path
        var current = url.standardizedFileURL
        for _ in 0..<64 {
            if let rootPath, current.path == rootPath || !current.path.hasPrefix(rootPath) { break }
            if (try? current.resourceValues(forKeys: [.isHiddenKey]))?.isHidden == true {
                return true
            }
            guard root != nil else { break } // no root: only check the file itself
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return false
    }

    // MARK: - Private sources (absolute)

    /// Remote names the user marked private — the "hidden remotes" list
    /// (surfaced in the UI as remotes locked behind authentication on
    /// Apple TV). Same storage FavoritesManager uses: iCloud KVS with an
    /// app-group defaults fallback.
    static func privateSourceNames() -> Set<String> {
        let key = "enter-space-tv-hidden-remotes"
        // Gated: no iCloud KVS read under `-uiTestNoICloud` (touching `.default`
        // prompts for Apple Account sign-in on an account-less simulator) or in a
        // test host; falls through to the app-group copy.
        if let array = NSUbiquitousKeyValueStore.gatedDefault.array(forKey: key) as? [String], !array.isEmpty {
            return Set(array)
        }
        if let array = SharedData.defaultsGroup?.array(forKey: key) as? [String] {
            return Set(array)
        }
        return []
    }

    // MARK: - Encrypted-source detection

    /// rclone wrapper types that sit on top of exactly one other remote
    /// (their config has a `remote = Target:path` key).
    private static let singleRemoteWrapperTypes: Set<String> = ["alias", "chunker", "compress", "hasher"]
    /// rclone wrapper types that fan out to several remotes
    /// (`upstreams = A: B:` or `upstreams = dir=A:path ...`).
    private static let multiRemoteWrapperTypes: Set<String> = ["union", "combine"]

    /// True when `name` is an encrypted source: its rclone type is "crypt",
    /// or its wrapper chain reaches a crypt remote anywhere. `sections` is
    /// a parsed rclone.conf (see SpotlightIndexManager.parseConfString).
    static func isEncryptedSource(_ name: String, in sections: [String: [String: String]]) -> Bool {
        var visited = Set<String>()

        func resolves(_ current: String, depth: Int) -> Bool {
            guard depth < 8, visited.insert(current).inserted,
                  let config = sections[current], let type = config["type"] else { return false }
            if type == "crypt" { return true }
            if singleRemoteWrapperTypes.contains(type), let target = config["remote"] {
                return resolves(remoteName(fromTarget: target), depth: depth + 1)
            }
            if multiRemoteWrapperTypes.contains(type), let upstreams = config["upstreams"] {
                return upstreams.split(separator: " ").contains { upstream in
                    var target = String(upstream)
                    // combine syntax: dir=Remote:path
                    if let eq = target.firstIndex(of: "=") {
                        target = String(target[target.index(after: eq)...])
                    }
                    return resolves(remoteName(fromTarget: target), depth: depth + 1)
                }
            }
            return false
        }

        return resolves(name, depth: 0)
    }

    /// "Drive:Documents/x" → "Drive"; "/abs/path" stays as-is (and then
    /// simply won't match any config section).
    private static func remoteName(fromTarget target: String) -> String {
        let trimmed = target.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard let colon = trimmed.firstIndex(of: ":") else { return trimmed }
        return String(trimmed[..<colon])
    }

    // MARK: - The gate

    /// Whether a source is in lockdown or built on one that is. Replaced by tests.
    nonisolated(unsafe) static var isInLockdown: (String) -> Bool = defaultIsInLockdown

    static let defaultIsInLockdown: (String) -> Bool = { name in
        #if os(tvOS)
        return false
        #else
        return ESLockdown.shared.hasLockdownRemotes
            && ESLockdown.shared.isGuarded(name, live: ESLockdown.liveLayers())
        #endif
    }

    /// Source-level gate: may ANYTHING from this source be indexed?
    static func shouldIndexSource(_ source: SpotlightSource) -> Bool {
        guard SpotlightSettings.indexingEnabled else { return false }
        // Search results are shown by the system and stay after an unlock ends,
        // so storage in lockdown is never indexed, unlocked or not.
        if isInLockdown(source.name) { return false }
        guard SpotlightSettings.isSourceEnabled(source.name) else { return false }
        // Private sources: never. Not even names.
        if source.isPrivate { return false }
        // Encrypted sources: default OFF, explicit per-remote opt-in only.
        if source.isEncrypted, !SpotlightSettings.isEncryptedSourceOptedIn(source.name) { return false }
        return true
    }

    /// Item-level gate: may THIS entry be indexed? `relativePath` is the
    /// remote-relative path ("Documents/notes.md"); pass `localFileURL`
    /// (plus the crawl root) for on-disk files so the hidden flag is
    /// honored too.
    static func shouldIndex(
        source: SpotlightSource,
        relativePath: String,
        localFileURL: URL? = nil,
        localRootURL: URL? = nil
    ) -> Bool {
        guard shouldIndexSource(source) else { return false }
        if isHiddenPath(relativePath) { return false }
        if let localFileURL, isHiddenOnDisk(localFileURL, upTo: localRootURL) { return false }
        return true
    }
}
