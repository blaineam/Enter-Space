//
//  ShareInbox.swift
//  EnterSpaceShared
//
//  Standalone helper for the iOS Share Extension. Holds the App Group
//  inbox directory + the pending-action queue used to hand work from
//  the extension to the host app. Lives in its own file so the
//  EnterSpaceShare target can include just this (and its trivial
//  dependencies) without dragging in all of SharedData's framework
//  surface (FuzzyAnchorManager, DirectRcloneInterface, etc.).
//
//  The host app's `SharedData` re-exposes the same API for source
//  compatibility with existing call sites.
//

import Foundation

public enum ShareInbox {

    public static let appGroupIdentifier = "group.com.blainemiller.ReSpace"

    /// `title` marked as paid while the app has no plan. The app writes the
    /// localized "%@ (Paid)" (`FreeAccess.paidLabelKey`); with a plan it is gone.
    public static func paidTitle(_ title: String) -> String {
        guard let format = UserDefaults(suiteName: appGroupIdentifier)?.string(forKey: "freeTierPaidLabel"),
              format.contains("%@") else { return title }
        return String(format: format, title)
    }

    public enum PendingShareActionKind: String, Codable {
        case openInCodeEditor
        case openInMediaGallery
        case openMediaGalleryFolder
        case addFolderBookmark
        /// Prime the global clipboard with the shared item so the user
        /// can navigate to any folder in any remote and tap Paste to
        /// upload it there. Reuses the existing copy/paste flow.
        case saveToRemote
        /// Send the shared file/folder via Secure Drop (E2E-encrypted
        /// shared copy). Opens the existing SecureDropView.
        case secureDropSend
        /// Open Time Portal at the version history of the shared path.
        /// The dispatcher in the host app resolves the shared file's
        /// original path back to its covering ScheduledSync (by matching
        /// against `sourcePath`) and opens the Time Portal at
        /// `<destination>:<backupDirPath>/<sync-relative-subpath>`.
        /// If the path isn't covered by any sync the action is shown
        /// disabled in the extension and never reaches the host.
        case openInTimePortal
    }

    public struct PendingShareAction: Codable, Equatable {
        public let kind: PendingShareActionKind
        /// In-place URL the host re-acquires via `bookmarkBase64`, OR
        /// an App Group inbox copy when bookmarking isn't possible
        /// (Photos NSData attachments). When `bookmarkBase64` is
        /// non-nil the host should resolve it and operate in place;
        /// otherwise it owns + cleans `localPath`.
        public let localPath: String
        public let bookmarkBase64: String?
        public let displayName: String
        public let isDirectory: Bool
        public let createdAt: Date

        public init(kind: PendingShareActionKind,
                    localPath: String,
                    bookmarkBase64: String? = nil,
                    displayName: String,
                    isDirectory: Bool,
                    createdAt: Date = Date()) {
            self.kind = kind
            self.localPath = localPath
            self.bookmarkBase64 = bookmarkBase64
            self.displayName = displayName
            self.isDirectory = isDirectory
            self.createdAt = createdAt
        }
    }

    private static let pendingShareActionsKey = "pendingShareActions"
    private static let timePortalEligiblePathsKey = "timePortalEligibleSourcePaths"

    private static var defaultsGroup: UserDefaults? {
        UserDefaults(suiteName: appGroupIdentifier)
    }

    // MARK: - Time Portal eligibility cache
    //
    // Published by the main app every time scheduled syncs change. Holds the
    // set of LOCAL source paths covered by an enabled sync that has backup-dir
    // turned on (i.e. there is a `.previous-versions` tree to browse). The
    // share extensions consult this to decide whether to surface the "Open in
    // Time Portal" action, instead of crossing the App Group boundary to
    // decode the full scheduledSyncs blob on every share invocation.

    /// Replace the entire cached eligibility list. Empty array clears it.
    /// Safe to call from the host app on any thread.
    public static func setTimePortalEligibleSourcePaths(_ paths: [String]) {
        defaultsGroup?.set(paths, forKey: timePortalEligiblePathsKey)
        defaultsGroup?.synchronize()
    }

    /// Read the cached list. Safe to call from either the share extension or
    /// the host app. Returns an empty array when the cache is missing.
    public static func timePortalEligibleSourcePaths() -> [String] {
        defaultsGroup?.synchronize()
        return defaultsGroup?.stringArray(forKey: timePortalEligiblePathsKey) ?? []
    }

    /// Convenience: does any path in the cache cover the supplied local path?
    /// "Covers" means the local path is equal to a cached path OR a descendant
    /// of one (prefix-match with a trailing `/` to avoid `/Users/blaine2` matching
    /// `/Users/blaine`).
    public static func isPathCoveredByTimePortal(_ localPath: String) -> Bool {
        let eligible = timePortalEligibleSourcePaths()
        guard !eligible.isEmpty else { return false }
        let normalized = localPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for raw in eligible {
            let pat = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if normalized == pat { return true }
            if normalized.hasPrefix(pat + "/") { return true }
        }
        return false
    }

    /// Quick gate for the share-extension UI: are there ANY eligible source
    /// paths at all? Used to hide the "Open in Time Portal" action button
    /// entirely when the user has no backup-dir-enabled syncs, since none of
    /// their files can possibly be covered. The per-path check happens later
    /// in the host dispatcher (see ShareEntryDispatcher.openInTimePortal…),
    /// which still toasts on miss — this is just the first-pass filter.
    public static func hasAnyTimePortalEligiblePath() -> Bool {
        return !timePortalEligibleSourcePaths().isEmpty
    }

    /// Append a single pending share action to the queue. Called by the
    /// iOS Share Extension; safe to call from any process that has
    /// access to the App Group.
    public static func appendPendingShareAction(_ action: PendingShareAction) {
        defaultsGroup?.synchronize()
        var current = readPendingShareActions()
        current.append(action)
        writePendingShareActions(current)
    }

    /// Read every pending share action and clear the queue atomically.
    /// The caller is then responsible for processing each entry and
    /// removing the on-disk file at `localPath`.
    public static func drainPendingShareActions() -> [PendingShareAction] {
        defaultsGroup?.synchronize()
        let current = readPendingShareActions()
        guard !current.isEmpty else { return [] }
        defaultsGroup?.removeObject(forKey: pendingShareActionsKey)
        defaultsGroup?.synchronize()
        return current
    }

    private static func readPendingShareActions() -> [PendingShareAction] {
        guard let data = defaultsGroup?.data(forKey: pendingShareActionsKey) else { return [] }
        return (try? JSONDecoder().decode([PendingShareAction].self, from: data)) ?? []
    }

    private static func writePendingShareActions(_ actions: [PendingShareAction]) {
        guard let data = try? JSONEncoder().encode(actions) else { return }
        defaultsGroup?.set(data, forKey: pendingShareActionsKey)
        defaultsGroup?.synchronize()
    }

    /// App Group directory the Share Extension copies inbound files
    /// into. Created on first access. The main app is expected to
    /// clean entries here when it processes pending actions.
    public static func shareInboxDirectory() -> URL? {
        guard let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else { return nil }
        let dir = base.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
