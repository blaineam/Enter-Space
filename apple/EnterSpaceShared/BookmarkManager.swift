//
//  BookmarkManager.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import Foundation
import SwiftUI

// Notification for bookmark changes
extension Notification.Name {
    static let bookmarksChanged = Notification.Name("bookmarksChanged")
}

/// One-shot result holder for `FolderBookmark.resolveURL(timeout:)`. Writes on
/// the worker queue happen-before the semaphore signal and the read happens
/// after the wait, so access is serialized — safe to mark @unchecked Sendable.
private final class ResolveBox: @unchecked Sendable { var url: URL? }

struct FolderBookmark: Codable, Identifiable {
    var id = UUID()
    var name: String
    var bookmarkData: Data
    var isStale: Bool = false
    
    // Security-scoped bookmark options (used for resolution on iOS)
    private static let _NSURLBookmarkCreationWithSecurityScope = URL.BookmarkCreationOptions(rawValue: 1 << 11)
    private static let _NSURLBookmarkCreationSecurityScopeAllowOnlyReadAccess = URL.BookmarkCreationOptions(rawValue: 1 << 12)
    static let _NSURLBookmarkResolutionWithSecurityScope = URL.BookmarkResolutionOptions(rawValue: 1 << 10)

    /// Resolve the bookmark's URL — BOUNDED so a stuck/orphaned File Provider can
    /// never hang the caller. Resolving a security-scoped bookmark into a File
    /// Provider domain does a synchronous XPC round-trip to the provider daemon;
    /// a legacy/orphaned provider blocks it indefinitely, which watchdog-killed
    /// (0x8BADF00D) and SIGABRT'd the app from several call sites (Storage rows,
    /// rclone startup's startAccessingAllBookmarks, background sync). This now
    /// time-boxes the resolve and QUARANTINES any bookmark that times out, so no
    /// path ever hangs on it twice. Returns nil on timeout/failure — every caller
    /// already handles nil.
    func resolveURL() -> URL? {
        return resolveURL(timeout: 4)
    }

    /// Resolve the bookmark WITHOUT the stale-refresh side effect (which mutates
    /// BookmarkManager's @Published state). Safe to call OFF the main thread —
    /// used by BookmarkManager's background resolver so the SwiftUI rows never
    /// resolve inline. Resolving a security-scoped bookmark into a File Provider
    /// domain does a synchronous XPC round-trip to the provider daemon; on a
    /// legacy/orphaned provider that blocks for >10s, which watchdog-killed the
    /// app (0x8BADF00D) when it ran on the main thread during view rendering.
    func resolveURLReadOnly() -> URL? {
        var isStale = false
        let preliminaryURL = try? URL(
            resolvingBookmarkData: bookmarkData, options: [], relativeTo: nil,
            bookmarkDataIsStale: &isStale)
        let isExternalVolume = preliminaryURL?.path.hasPrefix("/Volumes/") ?? false
        #if os(iOS)
        let opts: URL.BookmarkResolutionOptions = [Self._NSURLBookmarkResolutionWithSecurityScope]
        #elseif os(macOS)
        let opts: URL.BookmarkResolutionOptions = isExternalVolume ? [] : [Self._NSURLBookmarkResolutionWithSecurityScope]
        #else
        let opts: URL.BookmarkResolutionOptions = []
        #endif
        return try? URL(
            resolvingBookmarkData: bookmarkData, options: opts, relativeTo: nil,
            bookmarkDataIsStale: &isStale)
    }

    /// Resolve with a HARD timeout. A bookmark pointing into a stuck/orphaned
    /// File Provider can block its synchronous XPC resolution indefinitely —
    /// which hung `startAccessingAllBookmarks()` during `Rclone.setup()` (a
    /// background task) until the OS aborted the process (SIGABRT, "dies in
    /// Settings"). This runs the resolve on a detached queue and abandons it if
    /// it doesn't finish in `timeout`, so one stuck bookmark can't take the app
    /// down — the rest of setup proceeds. The abandoned worker thread is
    /// unavoidable (a synchronous XPC can't be cancelled), but it's harmless.
    func resolveURL(timeout: TimeInterval) -> URL? {
        // Already known-stuck (timed out before)? Don't even dispatch.
        if BookmarkManager.isStuckBookmark(id) { return nil }
        let sem = DispatchSemaphore(value: 0)
        let box = ResolveBox()
        DispatchQueue.global(qos: .userInitiated).async {
            box.url = self.resolveURLReadOnly()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            // The File Provider XPC is stuck — quarantine so nothing retries it.
            // (The abandoned worker thread can't be cancelled, but it happens at
            // most once per bookmark for the app's lifetime.)
            BookmarkManager.markStuckBookmark(id)
            return nil
        }
        return box.url
    }

    static func createBookmark(for url: URL, name: String) -> FolderBookmark? {
        do {
            print("📚 Creating bookmark for '\(name)'")

            // Check if this is an external volume
            let isExternalVolume = url.path.hasPrefix("/Volumes/")

            #if os(macOS)
            // For external volumes, use regular bookmarks (PowerBox access from NSOpenPanel persists)
            // For other paths, use security-scoped bookmarks
            let bookmarkOptions: URL.BookmarkCreationOptions = isExternalVolume ? [] : [.withSecurityScope]

            // NOTE: We do NOT need to call startAccessingSecurityScopedResource() here!
            // When creating a bookmark from NSOpenPanel, we have PowerBox access which is sufficient.
            // The security scope is created by the bookmarkData() call with .withSecurityScope option.
            // Calling startAccessingSecurityScopedResource() on a fresh URL would actually return false.
            #else
            // On iOS, we MUST start accessing the security-scoped resource from the document picker
            // BEFORE creating the bookmark data, otherwise the bookmark won't have access
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            print("📚 iOS: Started accessing security-scoped resource: \(didStartAccessing)")
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            // On iOS, no explicit option needed - the bookmark inherits the security scope
            let bookmarkOptions: URL.BookmarkCreationOptions = []
            #endif

            print("📚 Using bookmark options: \(bookmarkOptions), isExternalVolume: \(isExternalVolume)")

            let bookmarkData = try url.bookmarkData(
                options: bookmarkOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            print("✅ Created bookmark with \(bookmarkData.count) bytes")

            // Verify the bookmark was created with security scope by trying to resolve it
            #if os(macOS)
            var isStale = false
            do {
                _ = try URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withSecurityScope],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                print("✅ Bookmark verification: resolves with security scope")
            } catch {
                print("⚠️ Bookmark verification FAILED: cannot resolve with security scope - \(error.localizedDescription)")
                print("⚠️ This bookmark will NOT work in the File Provider Extension!")
            }
            #endif

            return FolderBookmark(name: name, bookmarkData: bookmarkData)
        } catch {
            print("❌ Failed to create bookmark for '\(name)': \(error)")
            return nil
        }
    }
}

class BookmarkManager: ObservableObject {
    static let shared = BookmarkManager()

    @Published var bookmarks: [FolderBookmark] = []
    @Published var hasHomeFolderAccess: Bool = false

    // MARK: - Non-blocking bookmark resolution (for SwiftUI rows)
    //
    // Resolving a security-scoped bookmark that points into a File Provider
    // domain blocks on a synchronous XPC call to the provider daemon; a
    // legacy/orphaned provider can hang it for >10s, which watchdog-killed the
    // app (0x8BADF00D) when the Storage rows resolved bookmarks inline on the
    // main thread. These cache the resolution and do the actual work on a
    // background queue; rows read the cache (instant) and re-render when it
    // populates.
    @Published private(set) var resolvedBookmarkURLs: [UUID: URL] = [:]
    @Published private(set) var failedBookmarkIDs: Set<UUID> = []

    // Bookmarks whose resolution TIMED OUT (a stuck/orphaned File Provider that
    // blocks the synchronous resolve XPC indefinitely). Once quarantined here,
    // EVERY resolution path returns nil immediately instead of re-hanging — so a
    // single orphaned bookmark can't watchdog/SIGABRT the app no matter which
    // call site (render, rclone startup, background sync, …) touches it. The set
    // is process-wide and thread-safe.
    private static let stuckLock = NSLock()
    nonisolated(unsafe) private static var stuckBookmarkIDs: Set<UUID> = []
    static func isStuckBookmark(_ id: UUID) -> Bool {
        stuckLock.lock(); defer { stuckLock.unlock() }
        return stuckBookmarkIDs.contains(id)
    }
    static func markStuckBookmark(_ id: UUID) {
        stuckLock.lock(); stuckBookmarkIDs.insert(id); stuckLock.unlock()
    }
    /// Clear the in-memory "stuck" quarantine for a bookmark so an explicit,
    /// user-initiated operation (e.g. a scheduled sync that reads/writes through
    /// this bookmark's alias remote) can retry the resolve. The quarantine exists
    /// to protect UI paths from a hung File Provider XPC — one slow resolve at
    /// app startup must not permanently veto sync access for the whole session.
    static func clearStuckBookmark(_ id: UUID) {
        stuckLock.lock(); stuckBookmarkIDs.remove(id); stuckLock.unlock()
    }
    private var resolvingBookmarkIDs: Set<UUID> = []

    /// Cached resolved URL for `bookmark`, or nil if not resolved yet / failed.
    /// On the first miss it kicks off a one-time BACKGROUND resolve. Never blocks.
    func displayURL(for bookmark: FolderBookmark) -> URL? {
        if let url = resolvedBookmarkURLs[bookmark.id] { return url }
        if !failedBookmarkIDs.contains(bookmark.id) { ensureResolving(bookmark) }
        return nil
    }

    /// True when this bookmark names a volume that simply is not plugged in.
    ///
    /// An unplugged drive is NOT a broken link, and the dashboard used to treat
    /// them identically: red "Folder link broken — tap to fix" plus an orange
    /// warning triangle, for a disk sitting in a drawer working perfectly.
    /// Reported as: "dont treat external volume bookmarks as broken when the
    /// drive is just not connected... just have it be a muted message that the
    /// bookmark is currently unavailable."
    ///
    /// Read WITHOUT resolving. `URL.resourceValues(forKeys:fromBookmarkData:)`
    /// returns the values recorded when the bookmark was made, so this costs no
    /// I/O, cannot block on a stuck File Provider, and — critically — will not
    /// ask the system to MOUNT the volume just to find out whether it is
    /// mounted.
    func isOnDetachedVolume(_ bookmark: FolderBookmark) -> Bool {
        guard let path = Self.recordedPath(for: bookmark) else { return false }
        // Only /Volumes paths can be detached; the boot volume never is, and a
        // path under it that fails to resolve really is a permissions problem.
        guard path.hasPrefix("/Volumes/") else { return false }
        let volumeRoot = "/Volumes/" + path
            .dropFirst("/Volumes/".count)
            .prefix(while: { $0 != "/" })
        return !Self.mountedVolumePaths().contains(volumeRoot)
    }

    /// The volume name to show in "… is not connected", when we can name it.
    func detachedVolumeName(_ bookmark: FolderBookmark) -> String? {
        guard let path = Self.recordedPath(for: bookmark), path.hasPrefix("/Volumes/") else {
            return nil
        }
        let name = String(path.dropFirst("/Volumes/".count).prefix(while: { $0 != "/" }))
        return name.isEmpty ? nil : name
    }

    /// Path recorded in the bookmark blob at creation time. No resolution, no
    /// mounting, no XPC.
    static func recordedPath(for bookmark: FolderBookmark) -> String? {
        URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark.bookmarkData)?.path
    }

    /// Currently mounted volume roots. Cached for a beat because the storage
    /// list asks once per row and this is a syscall.
    private static var mountedCache: (paths: Set<String>, at: Date)?
    private static let mountedCacheLock = NSLock()

    static func mountedVolumePaths() -> Set<String> {
        mountedCacheLock.lock()
        defer { mountedCacheLock.unlock() }
        if let c = mountedCache, Date().timeIntervalSince(c.at) < 2 { return c.paths }
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: [.skipHiddenVolumes]) ?? []
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        mountedCache = (paths, Date())
        return paths
    }

    /// True once a background resolve finished and FAILED (access denied/stale).
    /// Distinguishes "couldn't resolve" from "still resolving" so the row only
    /// shows "Access denied" when it genuinely failed.
    func resolutionFailed(for bookmark: FolderBookmark) -> Bool {
        failedBookmarkIDs.contains(bookmark.id)
    }

    private func ensureResolving(_ bookmark: FolderBookmark) {
        guard resolvedBookmarkURLs[bookmark.id] == nil,
              !resolvingBookmarkIDs.contains(bookmark.id) else { return }
        resolvingBookmarkIDs.insert(bookmark.id)
        let id = bookmark.id
        // Capture only Sendable values (the bookmark struct + id); route the
        // result back through the shared instance on the main actor so we never
        // capture the non-Sendable manager in the background task.
        Task.detached(priority: .utility) {
            // Bounded + quarantine-aware: a stuck bookmark returns nil after the
            // timeout (and is quarantined) rather than hanging this task forever.
            let url = bookmark.resolveURL(timeout: 8)
            await MainActor.run {
                BookmarkManager.shared.applyResolution(id: id, url: url)
            }
        }
    }

    /// Store a completed background resolution (main-actor only).
    func applyResolution(id: UUID, url: URL?) {
        resolvingBookmarkIDs.remove(id)
        if let url { resolvedBookmarkURLs[id] = url }
        else { failedBookmarkIDs.insert(id) }
    }

    /// Forget a cached resolution (e.g. after the bookmark's data changes) so
    /// the next access re-resolves.
    func invalidateResolution(for id: UUID) {
        resolvedBookmarkURLs.removeValue(forKey: id)
        failedBookmarkIDs.remove(id)
        resolvingBookmarkIDs.remove(id)
    }

    private let bookmarksKey = "LocalFolderBookmarks"
    private let iCloudBookmarkAliasesKey = "enter-space-bookmark-aliases"
    private let homeFolderBookmarkKey = "HomeFolderBookmark"
    private var homeFolderURL: URL?
    private var accessedBookmarkURLs: [String: URL] = [:] // Maps bookmark name to accessed URL
    private let accessQueue = DispatchQueue(label: "com.blainemiller.EnterSpace.bookmarkAccess", attributes: [])

    private init() {
        loadBookmarks()
        loadHomeFolderBookmark()

        // Refresh bookmarks with security scope on startup (fixes bookmarks created before security scope was added)
        // Background: each resolve can block (File Provider XPC) and this init
        // runs on the main thread at launch.
        refreshAllBookmarksInBackground()

        // Create rclone aliases for existing bookmarks on app start
        Task {
            await createAliasesForExistingBookmarks()
        }
    }
    
    func loadBookmarks() {
        guard let data = UserDefaults.appGroup.data(forKey: bookmarksKey),
              let decoded = try? JSONDecoder().decode([FolderBookmark].self, from: data) else {
            bookmarks = []
            return
        }
        bookmarks = decoded
    }
    
    func saveBookmarks() {
        guard let encoded = try? JSONEncoder().encode(bookmarks) else { return }
        UserDefaults.appGroup.set(encoded, forKey: bookmarksKey)
        
        // Also save bookmark names to iCloud for remote filtering
        syncBookmarkAliasesToiCloud()
    }
    
    private func syncBookmarkAliasesToiCloud() {
        let aliasNames = bookmarks.map { $0.name }
        let keyValueStore = NSUbiquitousKeyValueStore.gatedDefault
        
        if let aliasData = try? JSONEncoder().encode(aliasNames) {
            keyValueStore.set(aliasData, forKey: iCloudBookmarkAliasesKey)
            keyValueStore.synchronize()
            UserDefaults.appGroup.set(aliasData, forKey: iCloudBookmarkAliasesKey)
            print("📡 Synced \(aliasNames.count) bookmark aliases to iCloud: \(aliasNames)")
        }
    }
    
    static func getBookmarkAliasNamesFromiCloud() -> [String] {
        guard let aliasData = ICloudKVSGate.dataFallingBackToAppGroup(forKey: "enter-space-bookmark-aliases"),
              let aliases = try? JSONDecoder().decode([String].self, from: aliasData) else {
            print("📡 No bookmark aliases found in iCloud")
            return []
        }
        
        print("📡 Retrieved \(aliases.count) bookmark aliases from iCloud: \(aliases)")
        return aliases
    }
    
    func addBookmark(url: URL, name: String) -> Bool {
        guard let bookmark = FolderBookmark.createBookmark(for: url, name: name) else {
            return false
        }

        // Create rclone alias config for this bookmark
        Task {
            let formattedPath = url.path().removingPercentEncoding ?? url.path()
            await createRcloneAlias(for: bookmark, path: formattedPath)
        }

        // Re-adding a folder with the same name REPLACES the stored bookmark.
        // The alias remote is keyed by name, so a stale grant is healed by
        // re-picking the folder — appending would leave the dead bookmark first
        // in the array where every name lookup keeps finding it.
        if let existing = bookmarks.firstIndex(where: { $0.name == name }) {
            let oldId = bookmarks[existing].id
            Self.clearStuckBookmark(oldId)
            accessQueue.sync { _ = accessedBookmarkURLs.removeValue(forKey: name) }
            bookmarks[existing] = bookmark
            print("♻️ Replaced existing bookmark '\(name)' with a fresh grant")
        } else {
            bookmarks.append(bookmark)
        }
        saveBookmarks()

        // Start accessing the newly added bookmark immediately
        #if os(macOS)
        let isExternalVolume = url.path.hasPrefix("/Volumes/")
        if !isExternalVolume && url.startAccessingSecurityScopedResource() {
            accessQueue.sync {
                accessedBookmarkURLs[name] = url
            }
            print("✅ Started accessing newly added bookmark '\(name)'")
        }
        #elseif targetEnvironment(macCatalyst)
        if url.startAccessingSecurityScopedResource() {
            accessQueue.sync {
                accessedBookmarkURLs[name] = url
            }
            print("✅ Started accessing newly added bookmark '\(name)'")
        }
        #else
        // On iOS, resolve the bookmark we just created and start accessing it
        // This ensures the rclone alias can access the folder immediately
        if let resolvedURL = bookmark.resolveURL() {
            if resolvedURL.startAccessingSecurityScopedResource() {
                accessQueue.sync {
                    accessedBookmarkURLs[name] = resolvedURL
                }
                print("✅ Started accessing newly added bookmark '\(name)' on iOS")
            } else {
                // Even without security scope starting, track it for cleanup
                accessQueue.sync {
                    accessedBookmarkURLs[name] = resolvedURL
                }
                print("📱 Tracked newly added bookmark '\(name)' on iOS (security scope returned false)")
            }
        }
        #endif

        // Post notification to refresh remotes list
        NotificationCenter.default.post(name: .bookmarksChanged, object: nil)

        print("✅ Added bookmark for '\(name)'")
        return true
    }
    
    func updateBookmarkData(for bookmark: FolderBookmark, with newData: Data) {
        if let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
            bookmarks[index].bookmarkData = newData
            bookmarks[index].isStale = false
            saveBookmarks()
        }
    }
    
    func removeBookmark(_ bookmark: FolderBookmark) {
        // Stop accessing the bookmark if it's currently accessed (thread-safe)
        let urlToStop = accessQueue.sync {
            return accessedBookmarkURLs[bookmark.name]
        }

        if let url = urlToStop {
            url.stopAccessingSecurityScopedResource()
            accessQueue.sync {
                _ = accessedBookmarkURLs.removeValue(forKey: bookmark.name)
            }
            print("✅ Stopped accessing removed bookmark '\(bookmark.name)'")
        }

        // Remove rclone alias config and wait for completion
        Task {
            await removeRcloneAlias(for: bookmark)

            // Remove from bookmarks array and save after rclone config is updated
            await MainActor.run {
                bookmarks.removeAll { $0.id == bookmark.id }
                saveBookmarks() // This will also sync to iCloud

                // Post notification to refresh remotes list
                NotificationCenter.default.post(name: .bookmarksChanged, object: nil)
            }
        }
    }
    
    func renameBookmark(_ bookmark: FolderBookmark, newName: String) {
        if let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }) {
            let oldName = bookmarks[index].name
            bookmarks[index].name = newName
            saveBookmarks() // This will also sync to iCloud

            // Update the accessed bookmarks dictionary if this bookmark is currently accessed (thread-safe)
            accessQueue.sync {
                if let url = accessedBookmarkURLs[oldName] {
                    accessedBookmarkURLs.removeValue(forKey: oldName)
                    accessedBookmarkURLs[newName] = url
                    print("✅ Updated accessed bookmark name from '\(oldName)' to '\(newName)'")
                }
            }

            // Update rclone alias config
            Task {
                await renameRcloneAlias(oldName: oldName, newName: newName)

                // Post notification to refresh remotes list after rename
                await MainActor.run {
                    NotificationCenter.default.post(name: .bookmarksChanged, object: nil)
                }
            }
        }
    }

    /// Re-creates ONE bookmark with proper security scope. Returns the new
    /// bookmark data, or nil when it couldn't be resolved / re-created.
    ///
    /// `nonisolated static` and free of manager state so it can run on a
    /// background queue: `URL(resolvingBookmarkData:)` into a File Provider
    /// domain is a synchronous XPC call that can hang for 10s+ on an
    /// orphaned provider.
    nonisolated private static func refreshedBookmarkData(for bookmark: FolderBookmark) -> Data? {
        print("🔄 Processing bookmark '\(bookmark.name)'...")

        // Try to resolve the bookmark (first without security scope to get the URL)
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark.bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            print("❌ Failed to resolve bookmark '\(bookmark.name)'")
            return nil
        }

        print("📁 Bookmark '\(bookmark.name)' resolved successfully")

        // Re-create the bookmark with security scope
        #if os(macOS)
        let isExternalVolume = url.path.hasPrefix("/Volumes/")
        let bookmarkOptions: URL.BookmarkCreationOptions = isExternalVolume ? [] : [.withSecurityScope]

        // For non-external volumes, we need security scope access to create the bookmark
        if !isExternalVolume {
            // Try to get access via the existing bookmark first
            let didStart = url.startAccessingSecurityScopedResource()
            defer {
                if didStart {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            if !didStart {
                print("⚠️ Could not access '\(bookmark.name)' - may need to re-add via file picker")
                // Still try to create the bookmark, it might work
            }
        }
        #else
        // On iOS, security scope is implicit - no explicit option needed
        let bookmarkOptions: URL.BookmarkCreationOptions = []
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        }
        #endif

        do {
            let newBookmarkData = try url.bookmarkData(
                options: bookmarkOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            print("✅ Refreshed bookmark '\(bookmark.name)' with security scope")
            return newBookmarkData
        } catch {
            print("❌ Failed to create security-scoped bookmark for '\(bookmark.name)': \(error)")
            return nil
        }
    }

    /// Refreshes all bookmarks by re-creating them with proper security-scoped access.
    /// This is needed when bookmarks were created without security scope or became stale.
    /// Returns the number of bookmarks successfully refreshed.
    ///
    /// Synchronous — blocks on every bookmark's resolve. Launch uses
    /// `refreshAllBookmarksInBackground()` instead.
    @discardableResult
    func refreshAllBookmarks() -> Int {
        print("🔄 Refreshing all bookmarks with security scope...")
        var refreshedCount = 0

        for i in bookmarks.indices {
            if let data = Self.refreshedBookmarkData(for: bookmarks[i]) {
                bookmarks[i].bookmarkData = data
                bookmarks[i].isStale = false
                refreshedCount += 1
            }
        }

        saveBookmarks()
        print("🔄 Bookmark refresh complete. Refreshed \(refreshedCount)/\(bookmarks.count) bookmarks")

        // Post notification
        NotificationCenter.default.post(name: .bookmarksChanged, object: nil)

        return refreshedCount
    }

    /// Same refresh, but the (potentially hanging) resolves happen on a
    /// background queue; results are applied on the main thread by bookmark id,
    /// so a bookmark the user added/removed meanwhile is neither lost nor
    /// resurrected.
    func refreshAllBookmarksInBackground() {
        let snapshot = bookmarks
        guard !snapshot.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            var refreshed: [UUID: Data] = [:]
            for bookmark in snapshot {
                if let data = Self.refreshedBookmarkData(for: bookmark) {
                    refreshed[bookmark.id] = data
                }
            }
            DispatchQueue.main.async { [self] in
                for i in bookmarks.indices {
                    guard let data = refreshed[bookmarks[i].id] else { continue }
                    bookmarks[i].bookmarkData = data
                    bookmarks[i].isStale = false
                }
                saveBookmarks()
                print("🔄 Bookmark refresh complete. Refreshed \(refreshed.count)/\(snapshot.count) bookmarks")
                if refreshed.count < snapshot.count {
                    print("⚠️ Some bookmarks could not be refreshed. They may need to be re-added via the file picker.")
                }
                NotificationCenter.default.post(name: .bookmarksChanged, object: nil)
            }
        }
    }

    // MARK: - Home Folder Access

    /// The resolved real home folder URL, if access has been granted and the bookmark
    /// is still valid. Always returns the user's actual home (e.g. `/Users/blaine`),
    /// not the sandbox container path that `NSHomeDirectory()` would return.
    ///
    /// Callers should not call `startAccessingSecurityScopedResource()` on the returned
    /// URL — `loadHomeFolderBookmark()` already started access on the cached URL.
    var resolvedHomeFolderURL: URL? {
        return homeFolderURL
    }

    private func loadHomeFolderBookmark() {
        guard let data = UserDefaults.appGroup.data(forKey: homeFolderBookmarkKey) else {
            hasHomeFolderAccess = false
            return
        }

        do {
            var isStale = false
            #if os(macOS)
            let resolutionOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let resolutionOptions: URL.BookmarkResolutionOptions = []
            #endif

            let url = try URL(
                resolvingBookmarkData: data,
                options: resolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            if url.startAccessingSecurityScopedResource() {
                homeFolderURL = url
                hasHomeFolderAccess = true
                print("✅ Started accessing home folder")
            } else {
                print("⚠️ Failed to start accessing home folder")
                hasHomeFolderAccess = false
            }
        } catch {
            print("❌ Failed to resolve home folder bookmark: \(error)")
            hasHomeFolderAccess = false
        }
    }

    func grantHomeFolderAccess(url: URL) -> Bool {
        do {
            #if os(macOS)
            guard url.startAccessingSecurityScopedResource() else {
                print("❌ Failed to access security scoped resource for home folder")
                return false
            }
            defer { url.stopAccessingSecurityScopedResource() }

            let bookmarkData = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )

            UserDefaults.appGroup.set(bookmarkData, forKey: homeFolderBookmarkKey)

            // Start accessing it immediately
            if url.startAccessingSecurityScopedResource() {
                // Stop accessing previous URL if it exists
                if let previousURL = homeFolderURL {
                    previousURL.stopAccessingSecurityScopedResource()
                }

                homeFolderURL = url
                hasHomeFolderAccess = true
                print("✅ Granted home folder access")
                return true
            } else {
                print("⚠️ Failed to start accessing home folder after granting")
                return false
            }
            #else
            print("⚠️ Home folder access is only available on macOS")
            return false
            #endif
        } catch {
            print("❌ Failed to create home folder bookmark: \(error)")
            return false
        }
    }

    func revokeHomeFolderAccess() {
        if let url = homeFolderURL {
            url.stopAccessingSecurityScopedResource()
        }
        homeFolderURL = nil
        hasHomeFolderAccess = false
        UserDefaults.appGroup.removeObject(forKey: homeFolderBookmarkKey)
        print("✅ Revoked home folder access")
    }

    // MARK: - Bookmark Security Scope Management

    /// Returns the security-scoped URL of the bookmark whose resolved path is
    /// an ancestor of `targetPath`, plus the relative path from that bookmark
    /// to the target. Returns nil when no bookmark contains the target.
    ///
    /// This is the missing piece for sandboxed access from "fresh" URLs
    /// (constructed via `URL(fileURLWithPath:)`). macOS sandbox grants are
    /// keyed off the *bookmark's* URL — a bare path-built URL never passes
    /// `startAccessingSecurityScopedResource`. The git toolbar in the code
    /// editor was hitting this exact wall on alias-to-local remotes.
    ///
    /// Caller is responsible for `startAccessingSecurityScopedResource()` and
    /// the matching stop on the returned URL when it needs to perform
    /// FileManager / Process work that would otherwise be blocked.
    func bookmarkContainingPath(_ targetPath: String) -> (bookmarkURL: URL, relativePath: String)? {
        // Resolve real path so symlink-vs-realpath differences don't cause a
        // valid match to look like a non-match. Both sides are canonicalised.
        let resolvedTarget = (targetPath as NSString).resolvingSymlinksInPath
        var best: (URL, String)? = nil
        var bestPrefixLen = 0
        for bookmark in bookmarks {
            guard let url = bookmark.resolveURL() else { continue }
            let bookmarkPath = (url.path as NSString).resolvingSymlinksInPath
            // Exact match or descendant.
            if resolvedTarget == bookmarkPath {
                if bookmarkPath.count > bestPrefixLen {
                    best = (url, "")
                    bestPrefixLen = bookmarkPath.count
                }
                continue
            }
            let prefix = bookmarkPath.hasSuffix("/") ? bookmarkPath : bookmarkPath + "/"
            if resolvedTarget.hasPrefix(prefix) {
                if prefix.count > bestPrefixLen {
                    let rel = String(resolvedTarget.dropFirst(prefix.count))
                    best = (url, rel)
                    bestPrefixLen = prefix.count
                }
            }
        }
        return best
    }

    /// Starts accessing security-scoped resources for all bookmarks
    /// This should be called when rclone initializes to ensure all local bookmarks
    /// are immediately accessible for rclone operations without manual user intervention
    @discardableResult
    func startAccessingAllBookmarks() -> Int {
        print("🔓 Starting to access all bookmarks for rclone...")
        var accessedCount = 0

        for bookmark in bookmarks {
            // Time-boxed: a bookmark into a stuck/orphaned File Provider would
            // otherwise block this synchronous resolve forever and get the
            // background task (Rclone.setup) killed (SIGABRT). Skip the slow one.
            guard let url = bookmark.resolveURL(timeout: 4) else {
                print("⚠️ Failed to resolve bookmark '\(bookmark.name)' (or timed out)")
                continue
            }

            // Check if already accessed (thread-safe)
            let alreadyAccessed = accessQueue.sync {
                return accessedBookmarkURLs[bookmark.name] != nil
            }

            if alreadyAccessed {
                print("✓ Bookmark '\(bookmark.name)' already accessed")
                accessedCount += 1
                continue
            }

            #if os(macOS)
            // On macOS, only start accessing if it's not an external volume
            // External volumes use PowerBox access which persists automatically
            let isExternalVolume = url.path.hasPrefix("/Volumes/")
            if isExternalVolume {
                print("📁 Bookmark '\(bookmark.name)' is on external volume, skipping security scope (PowerBox access)")
                continue
            }

            if url.startAccessingSecurityScopedResource() {
                accessQueue.sync {
                    accessedBookmarkURLs[bookmark.name] = url
                }
                accessedCount += 1
                print("✅ Started accessing bookmark '\(bookmark.name)'")
            } else {
                print("❌ Failed to start accessing bookmark '\(bookmark.name)'")
            }
            #elseif targetEnvironment(macCatalyst)
            // On Mac Catalyst, always use security scope
            if url.startAccessingSecurityScopedResource() {
                accessQueue.sync {
                    accessedBookmarkURLs[bookmark.name] = url
                }
                accessedCount += 1
                print("✅ Started accessing bookmark '\(bookmark.name)'")
            } else {
                print("❌ Failed to start accessing bookmark '\(bookmark.name)'")
            }
            #else
            // On iOS, still call startAccessingSecurityScopedResource for bookmarks
            // This ensures rclone alias remotes have access on init
            if url.startAccessingSecurityScopedResource() {
                accessQueue.sync {
                    accessedBookmarkURLs[bookmark.name] = url
                }
                accessedCount += 1
                print("✅ Started accessing bookmark '\(bookmark.name)'")
            } else {
                // Even without security scope starting, we may still have access
                // Track it anyway so stopAccessingAllBookmarks can clean up
                accessQueue.sync {
                    accessedBookmarkURLs[bookmark.name] = url
                }
                print("📱 Bookmark '\(bookmark.name)' ready (security scope returned false, may still have access)")
            }
            #endif
        }

        print("🔓 Finished accessing bookmarks: \(accessedCount) bookmarks now accessible")
        return accessedCount
    }

    /// Resolve + start security-scoped access for one named local-folder bookmark,
    /// returning the resolved URL (nil when the bookmark is missing or won't resolve).
    ///
    /// Used by the scheduled-sync executor to guarantee that a sync reading or
    /// writing through a device-local ALIAS remote actually holds sandbox access
    /// before rclone starts. `startAccessingAllBookmarks()` covers app startup, but
    /// it silently skips bookmarks that failed or timed out (quarantine) — and a
    /// sync that then writes through the alias fails every transfer with
    /// "operation not permitted" and nothing explaining why.
    ///
    /// A scope-start that returns false is NOT fatal here: iOS ubiquity URLs and
    /// some legacy grants return false while access still works. Callers must
    /// verify with a real read/write probe — that is the ground truth.
    /// The local-folder bookmark whose folder contains `path` (deepest wins),
    /// matched on the path RECORDED in each bookmark — no resolution, so this
    /// cannot block on a stuck File Provider or ask the system to mount a
    /// detached drive. Used to open the scope a bare-path remote (e.g. a crypt
    /// whose `remote` is a path inside a Local Folder) depends on.
    func bookmarkName(coveringPath path: String) -> String? {
        let target = (path as NSString).standardizingPath
        var best: (name: String, length: Int)?
        for bookmark in bookmarks {
            guard let recorded = Self.recordedPath(for: bookmark) else { continue }
            let root = (recorded as NSString).standardizingPath
            let covers = target == root || target.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            if covers, root.count > (best?.length ?? -1) {
                best = (bookmark.name, root.count)
            }
        }
        return best?.name
    }

    /// True when a local-folder bookmark with this exact name exists.
    func hasBookmark(named name: String) -> Bool {
        return bookmarks.contains { $0.name == name }
    }

    func ensureAccess(bookmarkNamed name: String) -> URL? {
        // Fast path: already accessed this session.
        if let url = accessQueue.sync(execute: { accessedBookmarkURLs[name] }) {
            return url
        }
        guard let bookmark = bookmarks.first(where: { $0.name == name }) else {
            print("⚠️ ensureAccess: no local-folder bookmark named '\(name)'")
            return nil
        }
        // This bookmark is explicitly needed now — lift any quarantine and retry
        // with a longer budget than the UI's 4 s.
        Self.clearStuckBookmark(bookmark.id)
        guard let url = bookmark.resolveURL(timeout: 15) else {
            print("❌ ensureAccess: could not resolve bookmark '\(name)'")
            return nil
        }
        #if os(macOS)
        // External volumes keep their PowerBox grant without an explicit scope.
        if url.path.hasPrefix("/Volumes/") { return url }
        #endif
        if url.startAccessingSecurityScopedResource() {
            accessQueue.sync { accessedBookmarkURLs[name] = url }
            print("✅ ensureAccess: started security scope for '\(name)'")
        } else {
            print("⚠️ ensureAccess: scope start returned false for '\(name)' — caller's probe decides")
        }
        return url
    }

    /// Stops accessing security-scoped resources for all bookmarks
    /// This should be called when rclone stops or the app terminates
    func stopAccessingAllBookmarks() {
        print("🔒 Stopping access to all bookmarks...")

        // Get a copy of the dictionary (thread-safe)
        let urlsToStop = accessQueue.sync {
            return accessedBookmarkURLs
        }

        var stoppedCount = 0
        for (name, url) in urlsToStop {
            url.stopAccessingSecurityScopedResource()
            stoppedCount += 1
            print("✅ Stopped accessing bookmark '\(name)'")
        }

        // Clear the dictionary (thread-safe)
        accessQueue.sync {
            accessedBookmarkURLs.removeAll()
        }

        print("🔒 Stopped access to \(stoppedCount) bookmarks")
    }

    // MARK: - Rclone Integration
    
    private func createRcloneAlias(for bookmark: FolderBookmark, path: String) async {
        do {
            let parameters: [String: Any] = [
                "remote": path
            ]

            // Add device prefix to the remote name
            let devicePrefixedName = DeviceIdentifier.shared.addPrefix(to: bookmark.name)

            let json: [String: Any] = [
                "name": devicePrefixedName,
                "type": "alias",
                "parameters": parameters
            ]
            
            let jsonData = try JSONSerialization.data(withJSONObject: json)
            
            await withCheckedContinuation { continuation in
                Rclone.getInstance().request(queryString: "config/create", jsonData: jsonData, timeout: .infinity, decodeAs: Empty.self) { _, error in
                    if let error = error {
                        print("❌ Failed to create rclone alias for '\(bookmark.name)': \(error)")
                    } else {
                        print("✅ Created rclone alias '\(devicePrefixedName)' (user-visible: '\(bookmark.name)') -> '\(path)'")
                        
                        // Update the config
                        Rclone.getInstance().request(queryString: "config/dump", timeout: 30 ) { config, err in
                            guard let conf = config else {
                                print("No config found")
                                return
                            }
                            guard let iniConf = jsonToIni(jsonString: conf) else {
                                return
                            }
                            // This alias was just created here, so it may
                            // clear a tombstone from an earlier bookmark of
                            // the same device-prefixed name.
                            Rclone.getInstance().updateConfig(
                                iniConf, intent: .creating([devicePrefixedName])
                            )
                        }
                    }
                    continuation.resume()
                }
            }
        } catch {
            print("❌ Failed to serialize JSON for rclone alias '\(bookmark.name)': \(error)")
        }
    }
    
    private func removeRcloneAlias(for bookmark: FolderBookmark) async {
        await withCheckedContinuation { continuation in
            // Add device prefix — no URL encoding needed since we use JSON body
            let devicePrefixedName = DeviceIdentifier.shared.addPrefix(to: bookmark.name)
            let deleteParams: [String: Any] = ["name": devicePrefixedName]
            let deleteData = try? JSONSerialization.data(withJSONObject: deleteParams)

            Rclone.getInstance().request(queryString: "config/delete", jsonData: deleteData, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    print("❌ Failed to remove rclone alias for '\(bookmark.name)': \(error)")
                } else {
                    print("✅ Removed rclone alias '\(bookmark.name)'")
                    
                    // Update the config after deletion to ensure it's persisted
                    Rclone.getInstance().request(queryString: "config/dump", timeout: 30 ) { config, err in
                        guard let conf = config else {
                            print("❌ No config found after deletion")
                            return
                        }
                        guard let iniConf = jsonToIni(jsonString: conf) else {
                            print("❌ Failed to convert config to INI format")
                            return
                        }
                        Rclone.getInstance().updateConfig(iniConf)
                        print("✅ Updated rclone.conf after removing '\(bookmark.name)'")
                    }
                }
                continuation.resume()
            }
        }
    }
    
    private func renameRcloneAlias(oldName: String, newName: String) async {
        let devicePrefixedOldName = DeviceIdentifier.shared.addPrefix(to: oldName)
        let devicePrefixedNewName = DeviceIdentifier.shared.addPrefix(to: newName)

        // First, update any encrypted remotes that reference this bookmark
        await updateEncryptedRemotesForRenamedBookmark(oldRemoteName: devicePrefixedOldName, newRemoteName: devicePrefixedNewName)

        // Then remove the old alias
        await withCheckedContinuation { continuation in
            let deleteParams: [String: Any] = ["name": devicePrefixedOldName]
            let deleteData = try? JSONSerialization.data(withJSONObject: deleteParams)

            Rclone.getInstance().request(queryString: "config/delete", jsonData: deleteData, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    print("❌ Failed to remove old rclone alias '\(oldName)': \(error)")
                }
                continuation.resume()
            }
        }

        // Find the bookmark with the new name and recreate the alias
        if let bookmark = bookmarks.first(where: { $0.name == newName }),
           let url = bookmark.resolveURL() {
            // Start accessing security scoped resource for alias creation
            guard url.startAccessingSecurityScopedResource() else {
                print("❌ Failed to access security scoped resource for alias creation")
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }

            let formattedPath = url.path().removingPercentEncoding ?? url.path()
            await createRcloneAlias(for: bookmark, path: formattedPath)
        }
    }

    private func updateEncryptedRemotesForRenamedBookmark(oldRemoteName: String, newRemoteName: String) async {
        print("🔄 Checking for encrypted remotes that reference '\(oldRemoteName)'...")

        await withCheckedContinuation { continuation in
            // Get the current config
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                guard let configString = config else {
                    print("❌ No config found")
                    continuation.resume()
                    return
                }

                do {
                    // Parse the JSON config
                    guard let configData = configString.data(using: .utf8),
                          let configDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                        print("❌ Failed to parse config JSON")
                        continuation.resume()
                        return
                    }

                    var updatedConfig = configDict
                    var foundEncryptedRemotes: [(name: String, oldPath: String, newPath: String)] = []

                    // Check each remote to see if it's an encrypted remote referencing the old bookmark
                    for (remoteName, remoteConfigAny) in configDict {
                        guard var remoteConfig = remoteConfigAny as? [String: Any],
                              let remoteType = remoteConfig["type"] as? String,
                              remoteType == "crypt",
                              let remotePath = remoteConfig["remote"] as? String else {
                            continue
                        }

                        // Check if this encrypted remote references the old bookmark name
                        // Format is: __device_<uuid>__oldName:/path or __device_<uuid>__oldName:
                        if remotePath.hasPrefix(oldRemoteName + ":") {
                            // Extract the path after the colon
                            let pathComponent = String(remotePath.dropFirst(oldRemoteName.count))
                            let newPath = newRemoteName + pathComponent

                            foundEncryptedRemotes.append((name: remoteName, oldPath: remotePath, newPath: newPath))

                            // Update the remote parameter
                            remoteConfig["remote"] = newPath
                            updatedConfig[remoteName] = remoteConfig
                        }
                    }

                    if !foundEncryptedRemotes.isEmpty {
                        print("📦 Found \(foundEncryptedRemotes.count) encrypted remote(s) to update:")
                        for item in foundEncryptedRemotes {
                            print("  - '\(item.name)': \(item.oldPath) -> \(item.newPath)")
                        }

                        // Convert back to INI format and update
                        let updatedJson = try JSONSerialization.data(withJSONObject: updatedConfig)
                        if let updatedJsonString = String(data: updatedJson, encoding: .utf8),
                           let iniConf = jsonToIni(jsonString: updatedJsonString) {
                            Rclone.getInstance().updateConfig(iniConf)
                            print("✅ Updated encrypted remotes to reference new bookmark name")
                        } else {
                            print("❌ Failed to convert updated config to INI format")
                        }
                    } else {
                        print("ℹ️ No encrypted remotes found that reference '\(oldRemoteName)'")
                    }

                } catch {
                    print("❌ Error updating encrypted remotes: \(error)")
                }

                continuation.resume()
            }
        }
    }
    
    // Helper method to check if a remote name is a bookmark alias for this device
    static func isBookmarkAlias(_ remoteName: String) -> Bool {
        // Check if this remote belongs to this device
        guard DeviceIdentifier.shared.belongsToThisDevice(remoteName) else {
            return false
        }

        // Strip the device prefix to get the user-visible name
        guard let userVisibleName = DeviceIdentifier.shared.removePrefix(from: remoteName) else {
            return false
        }

        return shared.bookmarks.contains { $0.name == userVisibleName }
    }
    
    private func createAliasesForExistingBookmarks() async {
        print("🔄 Creating rclone aliases for existing bookmarks...")
        
        // First, fix any existing bookmark configurations to ensure they use exactly 3 quotes
        await fixBookmarkQuotesInConfig()
        
        for bookmark in bookmarks {
            if let url = bookmark.resolveURL() {
                // Start accessing security scoped resource for alias creation.
                // On iOS, startAccessingSecurityScopedResource may return false for iCloud Documents
                // (the app already has ubiquity access). Fall back to checking readability.
                let didStart = url.startAccessingSecurityScopedResource()
                #if os(iOS)
                let isAccessible = didStart || FileManager.default.isReadableFile(atPath: url.path)
                guard isAccessible else {
                    print("❌ Bookmark '\(bookmark.name)' not accessible via security scope or direct read")
                    continue
                }
                if !didStart {
                    print("📱 Bookmark '\(bookmark.name)' security scope returned false but path is readable - proceeding")
                }
                defer { if didStart { url.stopAccessingSecurityScopedResource() } }
                #else
                guard didStart else {
                    print("❌ Failed to access security scoped resource for existing bookmark '\(bookmark.name)'")
                    continue
                }
                defer { url.stopAccessingSecurityScopedResource() }
                #endif

                let formattedPath = url.path().removingPercentEncoding ?? url.path()
                await createRcloneAlias(for: bookmark, path: formattedPath)
            } else {
                print("⚠️ Cannot create alias for bookmark '\(bookmark.name)' - path not accessible")
            }
        }
        
        print("✅ Finished creating rclone aliases for bookmarks")

        await cleanupOrphanedDeviceAliases()
    }

    /// Deletes THIS device's alias sections that no longer correspond to a
    /// bookmark. They accumulate when a bookmark delete/rename never reached
    /// the config (crash, race, old bugs) and are invisible junk: alias-type
    /// device-prefixed sections are hidden from every list (they're meant to
    /// be merged into their bookmark's row, which no longer exists), yet they
    /// still claim their name — so creating a remote with the same name fails
    /// with "already exists" the user can't see or fix.
    private func cleanupOrphanedDeviceAliases() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                guard let configString = config,
                      let configData = configString.data(using: .utf8),
                      let configDict = try? JSONSerialization.jsonObject(with: configData) as? [String: [String: Any]] else {
                    print("⚠️ [AliasCleanup] No config to scan")
                    continuation.resume()
                    return
                }

                let prefix = DeviceIdentifier.shared.prefix
                let bookmarkNames = Set(self.bookmarks.map { $0.name })

                let orphans = configDict.filter { name, section in
                    guard name.hasPrefix(prefix),
                          (section["type"] as? String) == "alias" else { return false }
                    let visibleName = String(name.dropFirst(prefix.count))
                    // Internal helpers (e.g. ".flash-previewer") are device-
                    // prefixed aliases by design, never bookmarks.
                    guard !visibleName.hasPrefix(".") else { return false }
                    guard !bookmarkNames.contains(visibleName) else { return false }
                    // Never delete a section some other section still points
                    // at (crypt "remote", combine "upstreams", …). The device
                    // UUID makes plain substring matching unambiguous.
                    let isReferenced = configDict.contains { otherName, otherSection in
                        otherName != name && otherSection.values.contains {
                            ($0 as? String)?.contains("\(name):") == true
                        }
                    }
                    return !isReferenced
                }.keys

                guard !orphans.isEmpty else {
                    continuation.resume()
                    return
                }
                print("🧹 [AliasCleanup] Removing \(orphans.count) orphaned alias(es): \(Array(orphans))")

                let group = DispatchGroup()
                for name in orphans {
                    group.enter()
                    let deleteData = try? JSONSerialization.data(withJSONObject: ["name": name])
                    Rclone.getInstance().request(queryString: "config/delete", jsonData: deleteData, timeout: 30, decodeAs: Empty.self) { _, error in
                        if let error = error {
                            print("⚠️ [AliasCleanup] Failed to delete '\(name)': \(error)")
                        }
                        group.leave()
                    }
                }
                group.notify(queue: .global()) {
                    // Persist the pruned config the same way alias removal does.
                    Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { conf, _ in
                        if let conf = conf, let iniConf = jsonToIni(jsonString: conf) {
                            _ = Rclone.getInstance().updateConfig(iniConf)
                            print("✅ [AliasCleanup] Persisted config after pruning orphaned aliases")
                        }
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func fixBookmarkQuotesInConfig() async {
        print("🔧 Checking and fixing bookmark quotes in rclone.conf...")
        
        await withCheckedContinuation { continuation in
            // Get the current config
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { config, err in
                guard let configString = config else {
                    print("❌ No config found to fix")
                    continuation.resume()
                    return
                }
                
                do {
                    // Parse the JSON config
                    guard let configData = configString.data(using: .utf8),
                          let configDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                        print("❌ Failed to parse config JSON")
                        continuation.resume()
                        return
                    }
                    
                    var needsUpdate = false
                    var updatedConfig = configDict
                    
                    // Check each bookmark to see if it needs fixing
                    for bookmark in self.bookmarks {
                        let devicePrefixedName = DeviceIdentifier.shared.addPrefix(to: bookmark.name)
                        if var remoteConfig = configDict[devicePrefixedName] as? [String: Any],
                           let remoteType = remoteConfig["type"] as? String,
                           remoteType == "alias",
                           let remotePath = remoteConfig["remote"] as? String {
                            
                            // Check if the path doesn't have exactly 3 quotes on each side
                            let quoteMark = "\u{0022}" // Unicode for double quote
                            let tripleQuote = quoteMark + quoteMark + quoteMark
                            let hasCorrectQuotes = remotePath.hasPrefix(tripleQuote) && remotePath.hasSuffix(tripleQuote)
                            
                            if !hasCorrectQuotes {
                                // Extract the actual path (remove any existing quotes)
                                let cleanPath = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                                
                                // Re-add exactly 3 quotes using Unicode concatenation
                                let correctlyQuotedPath = tripleQuote + cleanPath + tripleQuote
                                
                                print("🔧 Fixing quotes for '\(devicePrefixedName)': \(remotePath) -> \(correctlyQuotedPath)")

                                remoteConfig["remote"] = correctlyQuotedPath
                                updatedConfig[devicePrefixedName] = remoteConfig
                                needsUpdate = true
                            }
                        }
                    }
                    
                    if needsUpdate {
                        // Convert back to INI format and update
                        let updatedJson = try JSONSerialization.data(withJSONObject: updatedConfig)
                        if let updatedJsonString = String(data: updatedJson, encoding: .utf8),
                           let iniConf = jsonToIni(jsonString: updatedJsonString) {
                            Rclone.getInstance().updateConfig(iniConf)
                            print("✅ Fixed bookmark quotes in rclone.conf")
                        } else {
                            print("❌ Failed to convert updated config to INI format")
                        }
                    } else {
                        print("✅ All bookmarks already have correct quotes")
                    }
                    
                } catch {
                    print("❌ Error fixing bookmark quotes: \(error)")
                }
                
                continuation.resume()
            }
        }
    }
}
