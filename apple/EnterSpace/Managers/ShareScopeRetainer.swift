//
//  ShareScopeRetainer.swift
//  EnterSpace
//
//  Reference-counted holder for security-scoped URLs handed in via the
//  iOS Share Extension. Keeps the URL alive (and its security scope
//  active) for as long as any open editor session / media gallery view
//  is still using it. Without this, ARC releases the URL the moment
//  the share-drain code returns and the next read/write fails with
//  "Operation not permitted" — even though the user explicitly chose
//  Open in Editor.
//
//  Folders are reference-counted by their canonical path so opening N
//  files inside a shared folder produces N retains on the folder URL
//  and the scope only drops once every child is closed.
//

import Foundation
import os.log

private let scopeLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "ShareScope")

@MainActor
final class ShareScopeRetainer {
    static let shared = ShareScopeRetainer()

    private init() {}

    private struct Entry {
        let url: URL
        var refCount: Int
    }

    private var scopes: [String: Entry] = [:]

    /// Increment the retain count on `url`'s security scope. Starts
    /// scope on the first retain. Safe to call multiple times — the
    /// matching `release(_:)` count must be balanced.
    func retain(_ url: URL) {
        let key = url.standardizedFileURL.path
        if var entry = scopes[key] {
            entry.refCount += 1
            scopes[key] = entry
            scopeLogger.debug("[scope] retain \(LogRedaction.text(key), privacy: .public) → \(LogRedaction.text(entry.refCount), privacy: .public)")
        } else {
            let started = url.startAccessingSecurityScopedResource()
            scopes[key] = Entry(url: url, refCount: 1)
            scopeLogger.debug("[scope] retain \(LogRedaction.text(key), privacy: .public) → 1 (start scope: \(LogRedaction.text(started), privacy: .public))")
        }
    }

    /// Decrement the retain count. Stops scope and drops the URL when
    /// the count hits zero. No-op if the URL was never retained.
    func release(_ url: URL) {
        let key = url.standardizedFileURL.path
        guard var entry = scopes[key] else {
            scopeLogger.debug("[scope] release \(LogRedaction.text(key), privacy: .public) — no entry")
            return
        }
        entry.refCount -= 1
        if entry.refCount <= 0 {
            entry.url.stopAccessingSecurityScopedResource()
            scopes.removeValue(forKey: key)
            scopeLogger.debug("[scope] release \(LogRedaction.text(key), privacy: .public) → 0 (stop scope)")
        } else {
            scopes[key] = entry
            scopeLogger.debug("[scope] release \(LogRedaction.text(key), privacy: .public) → \(LogRedaction.text(entry.refCount), privacy: .public)")
        }
    }

    /// Find the longest-prefix-matching retained URL for `path`.
    /// When the share extension hands in a folder and the editor
    /// later opens a child file, the child URL is NOT itself
    /// retained — but it inherits scope from its retained ancestor.
    /// Callers can use this to know which ancestor to retain when
    /// they open the child so the ancestor's count tracks usage.
    ///
    /// Path canonicalization MUST match what `retain(_:)` stored as
    /// the key — namely `URL.standardizedFileURL.path`, which
    /// resolves /var/... → /private/var/... etc. The earlier
    /// NSString.standardizingPath fallback didn't resolve symlinks,
    /// which silently lost lookups for share-extension URLs that
    /// macOS rewrote between the extension and the host process.
    func ancestorRetained(for path: String) -> URL? {
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        var bestKey: String?
        for key in scopes.keys {
            let prefix = key.hasSuffix("/") ? key : key + "/"
            if target == key || target.hasPrefix(prefix) {
                if let current = bestKey {
                    if key.count > current.count { bestKey = key }
                } else {
                    bestKey = key
                }
            }
        }
        return bestKey.flatMap { scopes[$0]?.url }
    }
}
