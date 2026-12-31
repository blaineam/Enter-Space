//
//  ShareEntryDispatcher.swift
//  EnterSpace
//
//  Single entry point for opening external files / folders inside Enter Space.
//  Used by:
//   - The custom URL scheme handler (`enterspace://open-editor?path=…`)
//   - The macOS NSServices provider (right-click in Finder → Services)
//   - The iOS Share Extension drain on `applicationDidBecomeActive`
//
//  Each entry call is idempotent and safe to invoke from any thread; work
//  hops to MainActor as needed.
//

import Foundation
import SwiftUI
import os

#if os(macOS)
import AppKit
#endif

private let dispatchLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace",
    category: "ShareEntryDispatcher"
)

@MainActor
enum ShareEntryDispatcher {

    // MARK: - Public Entry Points

    /// Open a single local file in the Code Editor. Transient — does
    /// NOT persist a bookmark in the user's local sidebar. The earlier
    /// auto-bookmark behaviour leaked phantom entries that broke on
    /// re-tap (file URLs treated as folders). Long-lived "I want this
    /// in my sidebar" goes through `addFolderBookmark` only.
    ///
    /// When the URL is a FOLDER, we present a transient local file
    /// browser into that folder so the user can pick which file(s)
    /// to open in the editor. The shared folder's security scope
    /// stays alive (via ShareScopeRetainer) for as long as any
    /// editor session has a file from inside it open — closes drop
    /// the count, and dismissing the browser without opening
    /// anything releases the scope without leaving a phantom local
    /// bookmark behind.
    static func openInCodeEditor(localURL url: URL, isDirectoryHint: Bool? = nil) {
        dispatchLogger.info("openInCodeEditor: \(LogRedaction.name(url.path), privacy: .public) (hint=\(LogRedaction.text(isDirectoryHint.map(String.init) ?? "nil"), privacy: .public))")

        // Prefer the caller-supplied hint when present (the share
        // extension already proved isDirectory at queue time when it
        // owned sandbox scope). Fall back to a fresh probe for the
        // URL-scheme path that has no hint.
        let isFolder: Bool
        if let hint = isDirectoryHint {
            isFolder = hint
        } else {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            isFolder = exists && isDir.boolValue
        }

        if isFolder {
            #if os(iOS)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                NotificationCenter.default.post(
                    name: .shareEntryBrowseFolderForEditor,
                    object: nil,
                    userInfo: ["url": url]
                )
            }
            #else
            // macOS: open the in-app Local Files browser into the
            // shared folder so the user can pick files to send to
            // the code editor (which can preview via the rclone rc
            // server like normal). Earlier this dropped to Finder,
            // which broke the in-app preview path entirely.
            AppDelegate.shared?.openWindow(id: "share-local-folder-window", value: url.path)
            NSApp.activate(ignoringOtherApps: true)
            #endif
            return
        }

        CodeEditorSessionManager.shared.open(.local(url))
        #if os(macOS)
        openWindowByID("text-editor-window")
        NSApp.activate(ignoringOtherApps: true)
        #else
        // Tiny delay so SwiftUI has time to mount its onReceive
        // observers on a cold launch — without this the share-extension
        // path could fire the notification before ContentView attached
        // its `.onReceive(.shareEntryOpenInCodeEditor)` listener and the
        // file would silently never open.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(
                name: .shareEntryOpenInCodeEditor,
                object: nil,
                userInfo: ["url": url]
            )
        }
        #endif
    }

    /// Open a single local file in the Media Gallery. Transient — see
    /// `openInCodeEditor` rationale. Bookmarks are not persisted.
    static func openInMediaGallery(localURL url: URL) {
        dispatchLogger.info("openInMediaGallery (file): \(LogRedaction.name(url.path), privacy: .public)")
        let target = EphemeralMediaGallery.target(forLocal: url, isDirectory: false)
        presentMediaGallery(target: target)
    }

    /// Open a folder in the Media Gallery. Transient — see
    /// `openInCodeEditor` rationale.
    static func openMediaGalleryFolder(localURL url: URL) {
        dispatchLogger.info("openMediaGalleryFolder: \(LogRedaction.name(url.path), privacy: .public)")
        let target = EphemeralMediaGallery.target(forLocal: url, isDirectory: true)
        presentMediaGallery(target: target)
    }

    /// Capture a security-scoped bookmark for an Open-With URL so the
    /// app can keep reading the file/folder after the temporary scope
    /// granted by Launch Services expires. macOS's "Open With" grants a
    /// short-lived scope; we have to either start access immediately
    /// AND keep the URL alive, or persist a bookmark. Bookmarking is
    /// the right call when the URL might be opened from Files / Finder
    /// many times — the user only granted permission once.
    ///
    /// Best-effort: failures are logged and ignored. The user gets the
    /// permission error from the eventual file read instead of a
    /// silent crash.
    private static func registerOpenWithBookmark(for url: URL) {
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let added = BookmarkManager.shared.addBookmark(url: url, name: name)
        if !added {
            dispatchLogger.error("registerOpenWithBookmark: failed to bookmark \(LogRedaction.name(url.path), privacy: .public)")
        }
    }

    /// Add a folder to the user's Bookmark list.
    /// On macOS this is what powers Finder → "Add to Enter Space".
    @discardableResult
    static func addFolderBookmark(localURL url: URL) -> Bool {
        dispatchLogger.info("addFolderBookmark: \(LogRedaction.name(url.path), privacy: .public)")
        let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let success = BookmarkManager.shared.addBookmark(url: url, name: name)
        if !success {
            dispatchLogger.error("addFolderBookmark failed for \(LogRedaction.name(url.path), privacy: .public)")
        }
        return success
    }

    // MARK: - Drain Pending Share Actions (iOS)

    /// Drain pending actions written by the iOS Share Extension.
    ///
    /// Two flavors:
    ///   • In-place — `bookmarkBase64` is non-nil. We resolve the
    ///     security-scoped bookmark to re-acquire access to the
    ///     ORIGINAL file/folder location and operate there. Editing
    ///     and viewing happen in place; nothing is copied.
    ///   • Inbox copy — `bookmarkBase64` is nil. The file lives inside
    ///     the App Group's ShareInbox (Photos/data shares only). We
    ///     leave cleanup to the consuming surface.
    static func drainPendingShareActions() {
        let actions = SharedData.drainPendingShareActions()
        guard !actions.isEmpty else { return }
        dispatchLogger.info("Draining \(actions.count) pending share actions")

        // ClipboardManager.addItems REPLACES the clipboard, so queuing
        // each saveToRemote item individually left only the last one
        // (bulk shares from Photos/Files imported a single item). Collect
        // them and prime the clipboard once.
        var saveToRemoteBatch: [(url: URL, isDirectory: Bool)] = []

        for action in actions {
            let resolvedURL = resolveActionURL(action)
            switch action.kind {
            case .openInCodeEditor:
                // Trust action.isDirectory rather than re-running
                // FileManager.fileExists(isDirectory:): under sandbox
                // the file-system probe can return false for folders
                // we DO have access to (race during scope handoff),
                // which silently falls through to opening the folder
                // AS a file in the editor. The share extension wrote
                // the correct flag at queue time when it owned scope.
                openInCodeEditor(localURL: resolvedURL, isDirectoryHint: action.isDirectory)
            case .openInMediaGallery:
                openInMediaGallery(localURL: resolvedURL)
            case .openMediaGalleryFolder:
                openMediaGalleryFolder(localURL: resolvedURL)
            case .addFolderBookmark:
                _ = addFolderBookmark(localURL: resolvedURL)
            case .saveToRemote:
                saveToRemoteBatch.append((resolvedURL, action.isDirectory))
            case .secureDropSend:
                presentSecureDropForLocal(localURL: resolvedURL,
                                         isDirectory: action.isDirectory)
            case .openInTimePortal:
                openInTimePortalForLocalPath(localURL: resolvedURL,
                                             isDirectory: action.isDirectory)
            }
        }

        if !saveToRemoteBatch.isEmpty {
            primeClipboardForSaveToRemote(items: saveToRemoteBatch)
        }
    }

    /// Open Time Portal at the version history for a local file/folder, by
    /// finding which scheduled sync covers it and projecting onto that sync's
    /// `.previous-versions` (or configured backup-dir) on the destination remote.
    ///
    /// If nothing covers the path we surface a quick toast — the user almost
    /// certainly meant to invoke this on a file they're backing up, so silently
    /// doing nothing would be confusing.
    private static func openInTimePortalForLocalPath(localURL: URL, isDirectory: Bool) {
        dispatchLogger.info("openInTimePortal: \(LogRedaction.name(localURL.path), privacy: .public)")
        let localPath = localURL.standardizedFileURL.path

        // Find a sync whose sourcePath is a prefix of (or equal to) the local
        // path. Multiple syncs may cover the same path; we pick the one whose
        // source is the LONGEST match (most specific), which is also the one
        // whose backup-dir is most likely to contain a useful version history.
        let candidate = ScheduledSyncManager.shared.scheduledSyncs
            .filter { sync in
                guard sync.sourceRemote == nil, sync.backupDirEnabled else { return false }
                let src = sync.sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let normLocal = localPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return normLocal == src || normLocal.hasPrefix(src + "/")
            }
            .max(by: { lhs, rhs in lhs.sourcePath.count < rhs.sourcePath.count })

        guard let sync = candidate else {
            dispatchLogger.info("openInTimePortal: no covering sync for \(LogRedaction.name(localURL.path), privacy: .public)")
            NotificationCenter.default.post(
                name: .shareEntryToast,
                object: nil,
                userInfo: ["message": "No backup covers this file — set one up first."]
            )
            return
        }

        // Project the local path onto the destination. Subpath under the sync's
        // source becomes the same subpath under the destination's backup-dir.
        let srcPrefix = sync.sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
        let normLocal = localPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relativeSubpath: String = {
            if normLocal == sync.sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                return ""
            }
            if normLocal.hasPrefix(srcPrefix) {
                return String(normLocal.dropFirst(srcPrefix.count))
            }
            return ""
        }()

        // TimePortalView's "backup directory path" mode browses the backup-dir
        // tree directly — see TimePortalView.swift's date-folder enumeration.
        let backupDirBase = sync.backupDirPath ?? ".previous-versions"
        let portalPath = relativeSubpath.isEmpty ? backupDirBase : "\(backupDirBase)/\(relativeSubpath)"
        let remoteName = sync.destinationRemote ?? ""
        dispatchLogger.info("openInTimePortal: opening for \(LogRedaction.name(remoteName), privacy: .public):\(LogRedaction.name(portalPath), privacy: .public)")

        #if os(macOS)
        // Open a dedicated TimePortal window directly — same pattern as the
        // FPE timeportal URL-action handler in EnterSpaceApp.swift, but with
        // isBackupDirectoryPath / sourcePath set so it knows it's looking at
        // a sync's backup-dir rather than a regular folder.
        Task { @MainActor in
            let portalView = TimePortalView(
                remoteName: remoteName,
                currentPath: portalPath,
                selectedFilePath: nil,
                isBackupDirectoryPath: true,
                sourceRemote: nil,
                sourcePath: sync.sourcePath
            )
            .requiresPlan(.tools, onClose: { NSApp.keyWindow?.performClose(nil) })
            .frame(minWidth: 600, minHeight: 500)

            let hostingController = NSHostingController(rootView: portalView)
            let window = NSWindow(contentViewController: hostingController)
            window.title = "Time Portal — \(URL(fileURLWithPath: localPath).lastPathComponent)"
            window.setContentSize(NSSize(width: 700, height: 600))
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.center()
            AppDelegate.shared?.retainWindow(window)
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { note in
                if let closingWindow = note.object as? NSWindow {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        AppDelegate.shared?.releaseWindow(closingWindow)
                    }
                }
            }
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        #else
        // iOS: post a notification with everything ContentView needs to
        // construct the sheet. Uses the same broad-strokes channel as
        // openTimePortalFromFPE but with the extra backup-dir context.
        NotificationCenter.default.post(
            name: .openTimePortalForBackupPath,
            object: nil,
            userInfo: [
                "remote": remoteName,
                "path": portalPath,
                "sourcePath": sync.sourcePath,
                "isBackupDirectoryPath": true,
            ]
        )
        #endif
    }

    /// "Save to Remote" — drop the shared item into the global
    /// clipboard as a copy operation, then post a notification so the
    /// root view can show a "Navigate to your destination and tap
    /// Paste" hint banner. Reuses the existing remote files paste flow
    /// rather than building a separate destination picker.
    private static func primeClipboardForSaveToRemote(items: [(url: URL, isDirectory: Bool)]) {
        // Sending to a location is a copy job.
        guard FreeAccess.require(.copying) else { return }
        dispatchLogger.info("primeClipboardForSaveToRemote: \(items.count) item(s)")
        let stubs = items.map { item in
            RemoteFile(
                path: item.url.path,
                name: item.url.lastPathComponent,
                size: 0,
                mimeType: "",
                modTime: "",
                isDir: item.isDirectory
            )
        }
        // sourceRemote = "local" tells RemoteFilesView's paste path
        // to copy from the local file system rather than between
        // remotes. isTemporaryImport=true so the file gets cleaned up
        // after a successful paste.
        ClipboardManager.shared.addItems(
            stubs,
            from: "local",
            operation: .copy,
            isTemporaryImport: true
        )
        let first = items[0]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(
                name: .shareEntrySaveToRemote,
                object: nil,
                userInfo: [
                    "name": first.url.lastPathComponent,
                    "count": items.count,
                    "isDirectory": first.isDirectory
                ]
            )
        }
    }

    /// "Send via Secure Drop" — SecureDropView wants a REMOTE source.
    /// For a local URL we route through the existing two-step flow:
    /// the user picks a remote+folder via Save-to-Remote, then opens
    /// the new remote file's context menu to launch Secure Drop. Real
    /// one-shot integration (auto-launch SecureDropView right after
    /// the upload finishes) is a follow-up; this just wires the entry
    /// point so the share-sheet button works today.
    private static func presentSecureDropForLocal(localURL: URL, isDirectory: Bool) {
        // Sending to a location is a copy job.
        guard FreeAccess.require(.copying) else { return }
        dispatchLogger.info("presentSecureDropForLocal: \(LogRedaction.name(localURL.path), privacy: .public)")
        #if os(macOS)
        // Mac: open the dedicated Secure Drop window directly. The
        // ContentView host that catches the iOS notification only
        // exists when the menu-bar popup is open, so the notification
        // path silently no-ops on macOS — fixed by going straight to
        // the WindowGroup that owns SecureDropView.
        let target = ShareSecureDropWindowTarget(url: localURL, isDirectory: isDirectory)
        AppDelegate.shared?.openWindow(id: "share-secure-drop-window", value: target)
        NSApp.activate(ignoringOtherApps: true)
        #else
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(
                name: .shareEntrySecureDrop,
                object: nil,
                userInfo: [
                    "url": localURL,
                    "isDirectory": isDirectory
                ]
            )
        }
        #endif
    }

    /// Bridge call from the Secure-Drop alert that the user accepted —
    /// hand the URL over to the same clipboard-prime path that the
    /// "Save to Remote" share action uses.
    static func shareEntrySecureDropAfterSave(url: URL, isDirectory: Bool) {
        primeClipboardForSaveToRemote(items: [(url, isDirectory)])
    }

    /// If the action carries a security-scoped bookmark, resolve it
    /// (re-acquiring scope on the ORIGINAL location). Otherwise fall
    /// back to the App Group inbox path. We also start access on the
    /// resolved URL — the consuming view (editor / gallery) is
    /// responsible for `stopAccessingSecurityScopedResource()` when it
    /// closes the file. The matching bookmark is also persisted via
    /// `BookmarkManager` so subsequent app launches can re-open it
    /// without going back through the share sheet.
    private static func resolveActionURL(_ action: SharedData.PendingShareAction) -> URL {
        #if os(macOS)
        // Mac: the share extension hands the URL to the host via
        // Launch Services (NSWorkspace.open(_:withApplicationAt:...)),
        // which fires application(_:open:URLs:). That handler retained
        // the URL in ShareScopeRetainer with active sandbox scope BEFORE
        // calling drainPendingShareActions, so by the time we get here
        // the scoped URL is sitting in the retainer keyed by path.
        // Cross-bundle bookmarks DON'T grant access on macOS — this is
        // the only zero-copy path for share-extension folders.
        if let scopedURL = ShareScopeRetainer.shared.ancestorRetained(for: action.localPath) {
            return scopedURL
        }
        #endif
        if let b64 = action.bookmarkBase64,
           let data = Data(base64Encoded: b64) {
            do {
                var stale = false
                // macOS share extension minted the bookmark with
                // `.withSecurityScope`; resolution MUST mirror that
                // flag or the returned URL won't actually grant access
                // and `startAccessingSecurityScopedResource` is a
                // silent no-op. iOS bookmarks don't support the flag —
                // gate it.
                #if os(macOS)
                let resolveOpts: URL.BookmarkResolutionOptions = [.withSecurityScope]
                #else
                let resolveOpts: URL.BookmarkResolutionOptions = []
                #endif
                let url = try URL(
                    resolvingBookmarkData: data,
                    options: resolveOpts,
                    relativeTo: nil,
                    bookmarkDataIsStale: &stale
                )
                // ShareScopeRetainer (instead of one-shot
                // startAccessingSecurityScopedResource) — keeps the
                // URL alive AND the security scope active for as long
                // as any open editor session / gallery view still
                // needs it. Releases when retain count hits zero.
                // Without this the URL went out of ARC scope as soon
                // as dispatch returned and the editor's next save hit
                // "Operation not permitted".
                ShareScopeRetainer.shared.retain(url)
                if stale {
                    dispatchLogger.info("Share bookmark for \(LogRedaction.name(url.path), privacy: .public) was stale but resolved")
                }
                return url
            } catch {
                dispatchLogger.error("Bookmark resolve failed: \(LogRedaction.text(error.localizedDescription), privacy: .public) — falling back to inbox path")
            }
        }
        return URL(fileURLWithPath: action.localPath)
    }

    // MARK: - URL Scheme

    /// Handle one of the share-entry URL hosts. Returns true if the URL was
    /// recognized and acted on; false otherwise (in which case the caller can
    /// fall through to its existing scheme handlers).
    @discardableResult
    static func handleURL(_ url: URL) -> Bool {
        guard url.scheme == "enterspace", let host = url.host else { return false }

        guard let handler = URLHost(rawValue: host) else { return false }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        guard let pathParam = comps?.queryItems?.first(where: { $0.name == "path" })?.value,
              let decoded = pathParam.removingPercentEncoding else {
            dispatchLogger.error("URL \(LogRedaction.name(url.absoluteString), privacy: .public) missing path param")
            return true // we recognized the host but couldn't act
        }

        let fileURL = URL(fileURLWithPath: decoded)
        switch handler {
        case .openEditor:
            openInCodeEditor(localURL: fileURL)
        case .openGallery:
            openInMediaGallery(localURL: fileURL)
        case .openGalleryFolder:
            openMediaGalleryFolder(localURL: fileURL)
        case .addFolder:
            _ = addFolderBookmark(localURL: fileURL)
        }
        return true
    }

    private enum URLHost: String {
        case openEditor = "open-editor"
        case openGallery = "open-gallery"
        case openGalleryFolder = "open-gallery-folder"
        case addFolder = "add-folder"
    }

    // MARK: - Internals

    private static func presentMediaGallery(target: MediaGalleryTarget) {
        #if os(macOS)
        AppDelegate.shared?.openWindow(id: "media-gallery-window", value: target)
        NSApp.activate(ignoringOtherApps: true)
        #else
        // Same cold-launch race fix as openInCodeEditor — give SwiftUI
        // a chance to mount its onReceive observer before we post.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(
                name: .shareEntryOpenInMediaGallery,
                object: nil,
                userInfo: ["target": target]
            )
        }
        #endif
    }

    #if os(macOS)
    /// SwiftUI's `openWindow` action lives on the environment, so we route via
    /// AppDelegate which already caches the action set up in `setup(...)`.
    private static func openWindowByID(_ id: String) {
        AppDelegate.shared?.openWindow(id: id)
    }
    #endif
}

extension Notification.Name {
    /// iOS only — the dispatcher posts this when it cannot reach SwiftUI's
    /// openWindow on the active scene; ContentView observes and presents.
    static let shareEntryOpenInCodeEditor = Notification.Name("shareEntryOpenInCodeEditor")
    static let shareEntryOpenInMediaGallery = Notification.Name("shareEntryOpenInMediaGallery")
    /// Posted when the share extension queued a folder for the Code
    /// Editor — ContentView presents `LocalFilesView` into that
    /// folder so the user can pick file(s) to open.
    static let shareEntryBrowseFolderForEditor = Notification.Name("shareEntryBrowseFolderForEditor")
    /// Posted after the share extension primed the clipboard for a
    /// "Save to Remote" action — the root view shows a banner telling
    /// the user to navigate + tap Paste.
    static let shareEntrySaveToRemote = Notification.Name("shareEntrySaveToRemote")
    /// Posted when the share extension queued a Secure Drop send for a
    /// local URL — the root view presents `SecureDropView` with the
    /// local source.
    static let shareEntrySecureDrop = Notification.Name("shareEntrySecureDrop")
    /// Posted when something wants the user to see a transient "toast"-style
    /// banner — used by the openInTimePortal flow when the shared path isn't
    /// covered by any backup sync, since silently doing nothing would be confusing.
    static let shareEntryToast = Notification.Name("shareEntryToast")
    /// iOS-only Time Portal opener for the backup-dir browse mode. macOS opens
    /// a dedicated window directly. userInfo: remote, path, sourcePath, isBackupDirectoryPath.
    static let openTimePortalForBackupPath = Notification.Name("openTimePortalForBackupPath")
}

/// Identifiable wrapper around URL so SwiftUI's `.fullScreenCover(item:)` can
/// drive editor presentation off a single optional state value.
struct ShareEntryEditorTarget: Identifiable, Equatable {
    let id = UUID()
    let url: URL
}

/// Identifiable wrapper for a Secure-Drop send queued from the share
/// extension. ContentView stashes one of these and shows the secure
/// drop sheet — the sheet handles uploading the local file to the
/// user's chosen remote and creating the encrypted shared copy.
struct ShareEntrySecureDropTarget: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let isDirectory: Bool
}

/// Codable target for the macOS `share-secure-drop-window` WindowGroup.
/// SwiftUI's `WindowGroup(for:)` requires the value type to be Codable +
/// Hashable so the window state can be persisted/restored — `URL` and
/// `Bool` both satisfy that, but we wrap them so future fields can
/// extend without changing the WindowGroup signature.
struct ShareSecureDropWindowTarget: Codable, Hashable {
    let url: URL
    let isDirectory: Bool
}
