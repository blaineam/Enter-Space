//
//  CodeEditorView.swift
//  Enter Space
//
//  Code editor view that uses Keystone for editing functionality.
//  Handles file operations, drafts, and tail follow (Enter Space specific features).
//

import SwiftUI
import Combine
import Keystone
import CryptoKit
import os.log

private let editorLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace",
    category: "CodeEditor"
)

// MARK: - Code Editor Target

/// Represents a file to edit - either local or remote
/// Used to pass file info to macOS windows
struct CodeEditorTarget: Hashable, Codable {
    let fileURL: URL?
    let isRemote: Bool
    let remoteName: String?
    let remotePath: String?

    /// Create a target for a local file
    static func local(_ url: URL) -> CodeEditorTarget {
        CodeEditorTarget(fileURL: url, isRemote: false, remoteName: nil, remotePath: nil)
    }

    /// Create a target for a remote file
    static func remote(name: String, path: String) -> CodeEditorTarget {
        CodeEditorTarget(fileURL: nil, isRemote: true, remoteName: name, remotePath: path)
    }

    /// Resolve a remote file to the best target type:
    ///   1. If the rclone remote is an `alias` backend pointing at a local
    ///      filesystem path, use `.local()` directly. Git ops + everything
    ///      else then "just work" without trying to set up rclone mirroring
    ///      for a folder that already lives on disk.
    ///   2. If the user has set up a Git Mirror for this remote folder, route
    ///      to the local mirror path so Git in the editor lights up.
    ///   3. Otherwise fall back to the remote target.
    @MainActor
    static func remoteOrMirror(name: String, path: String) -> CodeEditorTarget {
        #if !FILE_PROVIDER_EXTENSION
        return remoteOrMirror(
            name: name, path: path,
            aliasRoot: { DirectRcloneInterface.shared.localPathForAliasRemote($0) },
            mirrorFor: { GitMirrorManager.shared.mirror(forRemote: $0, remoteFolder: $1) })
        #else
        return .remote(name: name, path: path)
        #endif
    }

    #if !FILE_PROVIDER_EXTENSION
    /// `remoteOrMirror` with its two lookups injected (alias remote -> local
    /// root; remote folder -> Git Mirror) so the routing is testable without the
    /// owner's rclone config or mirror list.
    @MainActor
    static func remoteOrMirror(
        name: String,
        path: String,
        aliasRoot: (String) -> String?,
        mirrorFor: (String, String) -> GitMirror?
    ) -> CodeEditorTarget {
        // (1) Local-alias remote: treat as a real local file when the resolved
        // path actually exists on disk. If it doesn't (path-construction
        // edge case, alias points to a non-readable dir, etc.) we fall through
        // to the regular remote path so the user still gets a working editor
        // instead of a "file doesn't exist" error.
        if let aliasLocalRoot = aliasRoot(name) {
            var rel = path
            while rel.hasPrefix("/") { rel.removeFirst() }
            let base = aliasLocalRoot.hasSuffix("/")
                ? String(aliasLocalRoot.dropLast())
                : aliasLocalRoot
            // Strip the alias name itself if some upstream path-builder accidentally
            // prepended it (e.g. "MySite/index.html" when MySite IS the alias).
            let aliasLeading = "\(name)/"
            if rel.hasPrefix(aliasLeading) {
                rel = String(rel.dropFirst(aliasLeading.count))
            }
            let fullPath = rel.isEmpty ? base : "\(base)/\(rel)"
            if FileManager.default.fileExists(atPath: fullPath) {
                return .local(URL(fileURLWithPath: fullPath))
            }
            // Fall through to remote when the on-disk file isn't where we'd expect.
        }

        // (2) Git Mirror match.
        var folder = path
        while folder.hasPrefix("/") { folder.removeFirst() }
        let parent = (folder as NSString).deletingLastPathComponent
        if let mirror = mirrorFor(name, parent) {
            var rel = path
            while rel.hasPrefix("/") { rel.removeFirst() }
            let folderPrefix: String = {
                var s = mirror.normalisedRemoteFolder
                if !s.isEmpty { s += "/" }
                return s
            }()
            if !folderPrefix.isEmpty, rel.hasPrefix(folderPrefix) {
                rel = String(rel.dropFirst(folderPrefix.count))
            }
            return .local(mirror.localFolderURL.appendingPathComponent(rel))
        }
        // (3) Fallback: real remote.
        return .remote(name: name, path: path)
    }
    #endif
}

// MARK: - Draft Management

struct DraftInfo: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
    let timestamp: Date
    let displayName: String

    var formattedDate: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: timestamp)
    }
}

class DraftManager {
    static let shared = DraftManager()
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private var draftsDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let draftsDir = caches.appendingPathComponent("CodeEditorDrafts", isDirectory: true)
        if !FileManager.default.fileExists(atPath: draftsDir.path) {
            try? FileManager.default.createDirectory(at: draftsDir, withIntermediateDirectories: true)
        }
        return draftsDir
    }

    /// Get draft directories for re-encryption
    var draftDirectories: [URL] {
        [draftsDirectory]
    }

    private var passwordRollObserver: NSObjectProtocol?

    private init() {
        // Listen for password rotation to re-encrypt drafts
        passwordRollObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("EnterSpacePasswordRolled"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let userInfo = notification.userInfo,
                  let oldPassword = userInfo["oldPassword"] as? String,
                  let newPassword = userInfo["newPassword"] as? String else {
                return
            }

            Task {
                await self.reencryptAllDrafts(oldPassword: oldPassword, newPassword: newPassword)
            }
        }
    }

    deinit {
        if let observer = passwordRollObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Encryption

    private let encryptionSalt = "enter-space-drafts-cache-v1"

    private func getEncryptionKey() -> SymmetricKey? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty else { return nil }

        let combined = password + encryptionSalt
        let hash = SHA256.hash(data: Data(combined.utf8))
        return SymmetricKey(data: hash)
    }

    private func getEncryptionKey(for password: String) -> SymmetricKey? {
        guard !password.isEmpty else { return nil }

        let combined = password + encryptionSalt
        let hash = SHA256.hash(data: Data(combined.utf8))
        return SymmetricKey(data: hash)
    }

    private func encrypt(_ data: Data) -> Data? {
        guard let key = getEncryptionKey() else { return nil }

        do {
            let nonce = AES.GCM.Nonce()
            let sealedBox = try AES.GCM.seal(data, using: key, nonce: nonce)
            return sealedBox.combined
        } catch {
            return nil
        }
    }

    private func decrypt(_ data: Data) -> Data? {
        guard let key = getEncryptionKey() else { return nil }

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            return nil
        }
    }

    private func decrypt(_ data: Data, withPassword password: String) -> Data? {
        guard let key = getEncryptionKey(for: password) else { return nil }

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            return nil
        }
    }

    /// Re-encrypt all drafts when password changes
    func reencryptAllDrafts(oldPassword: String, newPassword: String) async {
        print("🔄 [DraftManager] Starting draft re-encryption...")

        guard let oldKey = getEncryptionKey(for: oldPassword),
              let newKey = getEncryptionKey(for: newPassword) else {
            print("⚠️ [DraftManager] Cannot re-encrypt: missing password")
            return
        }

        var reencryptedCount = 0
        var failedCount = 0

        guard let enumerator = FileManager.default.enumerator(
            at: draftsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        while let fileURL = enumerator.nextObject() as? URL {
            // Only process encrypted files
            guard fileURL.pathExtension == "enc" else { continue }

            do {
                let encryptedData = try Data(contentsOf: fileURL)

                // Decrypt with old key
                let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                let decryptedData = try AES.GCM.open(sealedBox, using: oldKey)

                // Re-encrypt with new key
                let newNonce = AES.GCM.Nonce()
                let newSealedBox = try AES.GCM.seal(decryptedData, using: newKey, nonce: newNonce)

                guard let newEncryptedData = newSealedBox.combined else {
                    throw NSError(domain: "DraftManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Encryption failed"])
                }

                // Write back
                try newEncryptedData.write(to: fileURL, options: .atomic)
                reencryptedCount += 1

            } catch {
                print("⚠️ [DraftManager] Failed to re-encrypt \(fileURL.lastPathComponent): \(error)")
                // Delete files that can't be re-encrypted
                try? FileManager.default.removeItem(at: fileURL)
                failedCount += 1
            }
        }

        print("✅ [DraftManager] Re-encryption complete: \(reencryptedCount) drafts re-encrypted, \(failedCount) drafts removed")
    }

    /// Per-file draft key: the first 128 bits of SHA-256 over the FULL path.
    private func fileIdentifier(for path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// The key older builds used: base64 of the path truncated to 32 characters,
    /// i.e. only the first 24 BYTES of the path. Two files that share a long
    /// directory prefix therefore got the same key, so one file could be offered
    /// (or silently restored from) another file's draft. Kept only so drafts
    /// written by those builds can still be found, and only matched together with
    /// the file's own name (see `findDrafts`).
    private func legacyFileIdentifier(for path: String) -> String {
        let hash = path.data(using: .utf8)!.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .prefix(32)
        return String(hash)
    }

    func draftFilename(for originalFilename: String, identifier: String, at date: Date = Date()) -> String {
        let name = (originalFilename as NSString).deletingPathExtension
        let ext = (originalFilename as NSString).pathExtension
        let timestamp = dateFormatter.string(from: date)
        if ext.isEmpty {
            return "\(identifier)_\(name)-draft-\(timestamp)"
        }
        return "\(identifier)_\(name)-draft-\(timestamp).\(ext)"
    }

    func findDrafts(for fileURL: URL) -> [DraftInfo] {
        let filename = fileURL.lastPathComponent
        let ext = (filename as NSString).pathExtension
        let identifier = fileIdentifier(for: fileURL.path)
        let pattern = "\(identifier)_"
        let stem = (filename as NSString).deletingPathExtension
        let legacyPattern = "\(legacyFileIdentifier(for: fileURL.path))_\(stem)-draft-"

        do {
            let contents = try FileManager.default.contentsOfDirectory(at: draftsDirectory, includingPropertiesForKeys: [.contentModificationDateKey], options: [])

            return contents.compactMap { url -> DraftInfo? in
                var draftName = url.lastPathComponent

                // Handle encrypted files (.enc extension)
                let isEncrypted = draftName.hasSuffix(".enc")
                if isEncrypted {
                    draftName = String(draftName.dropLast(4)) // Remove .enc
                }

                let isCurrent = draftName.hasPrefix(pattern)
                let isLegacy = draftName.hasPrefix(legacyPattern)
                guard (isCurrent || isLegacy) && draftName.contains("-draft-") else { return nil }

                if let range = draftName.range(of: "-draft-") {
                    var timestampPart = String(draftName[range.upperBound...])
                    if !ext.isEmpty {
                        timestampPart = (timestampPart as NSString).deletingPathExtension
                    }

                    if let timestamp = dateFormatter.date(from: timestampPart) {
                        return DraftInfo(
                            url: url,
                            name: url.lastPathComponent,
                            timestamp: timestamp,
                            displayName: "Draft from \(formattedDate(timestamp))"
                        )
                    }
                }
                return nil
            }.sorted { $0.timestamp > $1.timestamp }
        } catch {
            return []
        }
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    func saveDraft(content: String, for fileURL: URL) -> URL? {
        let filename = fileURL.lastPathComponent
        let identifier = fileIdentifier(for: fileURL.path)
        let draftFilename = self.draftFilename(for: filename, identifier: identifier)

        // Convert content to data
        guard let contentData = content.data(using: .utf8) else { return nil }

        // Try to encrypt - if encryption is available, use it
        if let encryptedData = encrypt(contentData) {
            let encryptedURL = draftsDirectory.appendingPathComponent(draftFilename + ".enc")
            do {
                try encryptedData.write(to: encryptedURL, options: .atomic)
                return encryptedURL
            } catch {
                return nil
            }
        } else {
            // Fallback to unencrypted if no password available yet
            let draftURL = draftsDirectory.appendingPathComponent(draftFilename)
            do {
                try content.write(to: draftURL, atomically: true, encoding: .utf8)
                return draftURL
            } catch {
                return nil
            }
        }
    }

    func loadDraft(at url: URL) -> String? {
        // Check if this is an encrypted file
        if url.pathExtension == "enc" {
            guard let encryptedData = try? Data(contentsOf: url),
                  let decryptedData = decrypt(encryptedData),
                  let content = String(data: decryptedData, encoding: .utf8) else {
                return nil
            }
            return content
        } else {
            // Unencrypted file (legacy or no password was available)
            return try? String(contentsOf: url, encoding: .utf8)
        }
    }

    func deleteDraft(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    func deleteAllDrafts(for fileURL: URL) {
        let drafts = findDrafts(for: fileURL)
        for draft in drafts {
            deleteDraft(at: draft.url)
        }
    }
}

// TailFollowManager is now provided by Keystone

// MARK: - Code Editor View

struct CodeEditorView: View {
    let fileURL: URL?
    let isRemote: Bool
    let remoteName: String?
    let remotePath: String?
    /// Optional session id used by the multi-session editor. When set, the
    /// view mirrors its live buffer to `EditorBufferStore` so the session
    /// manager can persist auto-drafts on tab switch / close / app exit, and
    /// the session manager can flag dirty state for the tab strip.
    let sessionID: UUID?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    // Content state. Keystone owns the text; we keep the saved baseline for revert.
    @StateObject private var document = KeystoneDocument()
    @State private var originalContent: String = ""
    @State private var isLoading: Bool = true
    @State private var loadError: String?
    @State private var isSaving: Bool = false
    /// Version-based (no content compare), so it costs nothing per keystroke.
    private var hasUnsavedChanges: Bool { document.isModified }
    /// Set by Discard so cleanup() doesn't write a draft for edits the user threw away.
    @State private var isDiscardingChanges: Bool = false
    @State private var showingDiscardAlert: Bool = false

    // Language detection
    @State private var language: KeystoneLanguage = .plainText

    // Keystone editor state
    @StateObject private var keystoneConfig = KeystoneConfiguration()
    @ObservedObject private var assistSettings = EditorAssistSettings.shared
    @StateObject private var findReplaceManager = FindReplaceManager()
    @State private var cursorPosition = CursorPosition()

    // Draft restore alert
    @State private var showingDraftRestoreAlert: Bool = false
    @State private var pendingDraft: DraftInfo? = nil

    // Draft management
    @State private var availableDrafts: [DraftInfo] = []
    @State private var showingDraftPicker: Bool = false
    @State private var selectedDraft: DraftInfo?
    @State private var lastSavedDraftURL: URL?
    @State private var draftAutoSaveTimer: Timer?
    private let draftAutoSaveInterval: TimeInterval = 30
    /// Tracks when the file was loaded so the auto-restore path can decide
    /// whether the latest draft is safely newer than the on-disk version.
    /// Set when a loaded local file's bytes started with the
    /// `RCLONE_ENCRYPT_V0:` marker. Save path uses this to re-encrypt
    /// before writing back to disk.
    @State private var wasEncryptedConf: Bool = false
    @State private var fileLoadedAt: Date = Date()
    /// Mod time of the on-disk file at load time (local files only). Used to
    /// detect external changes when deciding whether to silently restore the
    /// latest draft on tab reactivation.
    @State private var loadedFileModDate: Date?

    // Tail follow for log files (from Keystone)
    @StateObject private var tailFollow = TailFollowManager()
    /// Triggers scroll to cursor position (used by tail follow to scroll to end)
    @State private var scrollToCursor = false

    // Large file notification
    @State private var showingLargeFileAlert: Bool = false

    // Auto language change notification (e.g., when encoding large base64)
    @State private var showingAutoLanguageAlert: Bool = false
    @State private var autoLanguageAlertMessage: String = ""
    /// Raised when the user saves a file called "rclone.conf" that is NOT the
    /// app's own config, so the save is not silently a no-op to their intent.
    @State private var showingNotTheConfigAlert: Bool = false
    @State private var notTheConfigMessage: String = ""

    // Remote file temp storage
    @State private var tempFileURL: URL?

    // HTML preview state
    @State private var previewTempFileURL: URL?
    #if os(iOS)
    @State private var showingHTMLPreview = false
    @State private var htmlPreviewURL: URL?
    #endif

    // File locking state (remote files only)
    @State private var fileLock: FileLockManager.RemoteLock?
    @State private var isLockedByOther: Bool = false
    @State private var lockOwnerName: String?
    @State private var showingLockWarning: Bool = false
    @State private var lockRenewalTimer: Timer?
    @State private var editSessionIdentifier: String?

    // Conflict detection state
    @State private var showingConflictAlert: Bool = false
    @State private var conflictDetails: (original: String, current: String)?

    /// Set when a git op altered our file on disk while the buffer is
    /// dirty. We pop a confirmation rather than silently clobber the
    /// user's unsaved edits — see `handleGitFilesRestored`.
    @State private var showingGitReloadPrompt: Bool = false

    init(fileURL: URL?,
         isRemote: Bool = false,
         remoteName: String? = nil,
         remotePath: String? = nil,
         sessionID: UUID? = nil) {
        self.fileURL = fileURL
        self.isRemote = isRemote
        self.remoteName = remoteName
        self.remotePath = remotePath
        self.sessionID = sessionID
    }

    private var displayFilename: String {
        if isRemote, let remotePath = remotePath {
            return (remotePath as NSString).lastPathComponent
        }
        return fileURL?.lastPathComponent ?? "Editor"
    }

    var body: some View {
        ConfigLockdownGate(showsConfig: editsConfig, onClose: { dismiss() }) {
            unlockedBody
        }
    }

    /// Whether the file being edited is the rclone config or a copy of it.
    private var editsConfig: Bool {
        guard !isRemote, let fileURL else { return false }
        return fileURL.lastPathComponent == "rclone.conf" || Rclone.getInstance().isCanonicalConfigFile(fileURL)
    }

    @ViewBuilder
    private var unlockedBody: some View {
        #if os(iOS)
        NavigationStack {
            mainContent
                .navigationTitle(navigationTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbarContent }
        }
        .alert("Unsaved Changes", isPresented: $showingDiscardAlert, actions: discardAlertActions, message: discardAlertMessage)
        .alert("Restore Draft?", isPresented: $showingDraftRestoreAlert, actions: restoreAlertActions, message: restoreAlertMessage)
        .alert("Large File", isPresented: $showingLargeFileAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("This file is large. Syntax highlighting and code folding have been disabled for better performance. Core editing features like undo/redo, find/replace, and comment toggle remain available.")
        }
        .alert("Language Changed", isPresented: $showingAutoLanguageAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(autoLanguageAlertMessage)
        }
        // Saving a same-named file used to hijack the real config. Now it does
        // not — but a user who opened this file to change their remotes would
        // otherwise get a successful save and no effect, which is the silent
        // failure the old behaviour at least made loud (wrongly).
        .alert("Saved as a Normal File", isPresented: $showingNotTheConfigAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(notTheConfigMessage)
        }
        .alert("File Locked", isPresented: $showingLockWarning) {
            Button("Edit Anyway (Read-Only Risk)") {
                // Allow editing but warn user they may lose changes
                showingLockWarning = false
            }
            Button("Cancel", role: .cancel) {
                cleanup()
                closeWindow()
            }
        } message: {
            Text("This file is being edited by \(lockOwnerName ?? "another device"). If you edit it, your changes may conflict with theirs.")
        }
        .alert("Conflict Detected", isPresented: $showingConflictAlert) {
            Button("Save as Copy") {
                saveAsConflictCopy()
            }
            Button("Overwrite") {
                forceSaveRemoteFile()
            }
            Button("Cancel", role: .cancel) {
                isSaving = false
            }
        } message: {
            Text("The file has been modified by another source since you started editing. Choose how to handle this conflict.")
        }
        .sheet(isPresented: $showingDraftPicker) { draftPickerSheet }
        // .sheet instead of .fullScreenCover — fullScreenCover's
        // presentation animation races with WKWebView's first-paint
        // and produces a black view until the user manually rotates
        // the device. .sheet uses a different animation path that
        // gives WKWebView a clean layout pass before the render
        // server kicks in. We get full-screen coverage anyway via
        // .presentationDetents([.large]) on iOS.
        .sheet(isPresented: $showingHTMLPreview) {
            if let url = htmlPreviewURL {
                WebView(
                    url: url,
                    onDismiss: {
                        showingHTMLPreview = false
                        htmlPreviewURL = nil
                    }
                )
                #if os(iOS)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
                #endif
            }
        }
        .onAppear(perform: handleAppear)
        .onReceive(NotificationCenter.default.publisher(for: .gitFilesRestored), perform: handleGitFilesRestored)
        .alert("Reload from disk?", isPresented: $showingGitReloadPrompt) {
            Button("Discard My Changes & Reload", role: .destructive) {
                loadFile()
            }
            Button("Keep My Edits", role: .cancel) { }
        } message: {
            Text("A git operation just changed this file on disk. Reloading will discard your unsaved edits.")
        }
        .onChange(of: keystoneConfig.isLargeFileMode) { _, isLarge in
            if isLarge {
                showingLargeFileAlert = true
            }
        }
        .onChange(of: availableDrafts.count) { _, _ in
            handleDraftsChange()
        }
        .onChange(of: isLoading) { _, loading in
            // Remote files set availableDrafts before isLoading flips false;
            // re-evaluate once loading actually finishes so the silent-restore
            // path can run.
            if !loading { handleDraftsChange() }
        }
        .onDisappear(perform: cleanup)
        .onChange(of: scenePhase, handleScenePhaseChange)
        #else
        mainContent
            .navigationTitle(navigationTitle)
            .toolbar {
                // Cancel button - navigation placement (after traffic lights)
                ToolbarItem(placement: .navigation) {
                    Button("Cancel", action: handleCancel)
                        .keyboardShortcut(.cancelAction)
                }

                // Right side items
                ToolbarItemGroup(placement: .primaryAction) {
                    // Keyboard shortcuts help
                    Button(action: { showingKeyboardShortcuts.toggle() }) {
                        Image(systemName: "keyboard")
                    }
                    .help("Keyboard Shortcuts")
                    .popover(isPresented: $showingKeyboardShortcuts) {
                        keyboardShortcutsHelp
                    }

                    // Drafts picker (if available)
                    if !availableDrafts.isEmpty {
                        Button(action: { showingDraftPicker = true }) {
                            Image(systemName: "doc.on.doc")
                        }
                        .help("Version History")
                    }

                    // HTML / SVG preview
                    if isPreviewable {
                        Button(action: openPreview) {
                            Image(systemName: "eye")
                        }
                        .help("Preview in browser")
                    }

                    // Save button
                    Button(action: saveFile) {
                        if isSaving {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else {
                            Text("Save")
                        }
                    }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(isSaving || !hasUnsavedChanges)
                }
            }
            .alert("Unsaved Changes", isPresented: $showingDiscardAlert, actions: discardAlertActions, message: discardAlertMessage)
            .alert("Restore Draft?", isPresented: $showingDraftRestoreAlert, actions: restoreAlertActions, message: restoreAlertMessage)
            .alert("Large File", isPresented: $showingLargeFileAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("This file is large. Syntax highlighting and code folding have been disabled for better performance. Core editing features like undo/redo, find/replace, and comment toggle remain available.")
            }
            .alert("Language Changed", isPresented: $showingAutoLanguageAlert) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(autoLanguageAlertMessage)
            }
            .alert("File Locked", isPresented: $showingLockWarning) {
                Button("Edit Anyway (Read-Only Risk)") {
                    // Allow editing but warn user they may lose changes
                    showingLockWarning = false
                }
                Button("Cancel", role: .cancel) {
                    cleanup()
                    closeWindow()
                }
            } message: {
                Text("This file is being edited by \(lockOwnerName ?? "another device"). If you edit it, your changes may conflict with theirs.")
            }
            .alert("Conflict Detected", isPresented: $showingConflictAlert) {
                Button("Save as Copy") {
                    saveAsConflictCopy()
                }
                Button("Overwrite") {
                    forceSaveRemoteFile()
                }
                Button("Cancel", role: .cancel) {
                    isSaving = false
                }
            } message: {
                Text("The file has been modified by another source since you started editing. Choose how to handle this conflict.")
            }
            .sheet(isPresented: $showingDraftPicker) { draftPickerSheet }
            .onAppear(perform: handleAppear)
            .onReceive(NotificationCenter.default.publisher(for: .gitFilesRestored), perform: handleGitFilesRestored)
        .alert("Reload from disk?", isPresented: $showingGitReloadPrompt) {
            Button("Discard My Changes & Reload", role: .destructive) {
                loadFile()
            }
            Button("Keep My Edits", role: .cancel) { }
        } message: {
            Text("A git operation just changed this file on disk. Reloading will discard your unsaved edits.")
        }
            .onChange(of: keystoneConfig.isLargeFileMode) { _, isLarge in
                if isLarge {
                    showingLargeFileAlert = true
                }
            }
            .onChange(of: availableDrafts.count) { _, _ in
                handleDraftsChange()
            }
            .onChange(of: isLoading) { _, loading in
                if !loading { handleDraftsChange() }
            }
            .onDisappear(perform: cleanup)
            .onChange(of: scenePhase, handleScenePhaseChange)
            // Lowered from 600→320: the previous 600 minWidth was bullying
            // the git panel out of the multi-session HStack on small macOS
            // windows. The wrapping `CodeEditorMultiSessionView` already
            // pins a 720pt window minimum, and 320pt is about as narrow as
            // code stays readable in a monospaced font.
            .frame(minWidth: 320, minHeight: 400)
        #endif
    }

    private var navigationTitle: String {
        hasUnsavedChanges ? "\(displayFilename) •" : displayFilename
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // iOS: the wrapping CodeEditorMultiSessionView already provides
        // the "Done" cancellation button. Showing our own "Cancel" here
        // too gave a confusing "Done | Cancel | Save" trio. Drop the
        // redundant Cancel on iOS; macOS keeps it because the standalone
        // editor window has no parent dismiss affordance.
        #if !os(iOS)
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", action: handleCancel)
        }
        #endif
        ToolbarItem(placement: .confirmationAction) {
            saveButton
        }
        #if os(iOS)
        ToolbarItemGroup(placement: .primaryAction) {
            editorToolbarItems
        }
        #else
        // On macOS, place these in the navigation area (left side) to avoid conflict with save button
        ToolbarItemGroup(placement: .navigation) {
            editorToolbarItems
        }
        #endif
    }

    private var saveButton: some View {
        Button(action: saveFile) {
            if isSaving {
                ProgressView()
            } else {
                Text("Save")
            }
        }
        .disabled(isSaving || !hasUnsavedChanges)
    }

    @ViewBuilder
    private func discardAlertActions() -> some View {
        Button("Save Draft") {
            autoSaveDraft()
            cleanup()
            // Delay close to ensure it runs after alert dismisses
            DispatchQueue.main.async {
                closeWindow()
            }
        }
        Button("Discard", role: .destructive) {
            // Don't let cleanup() auto-save a draft of edits the user just discarded
            isDiscardingChanges = true
            cleanup()
            // Delay close to ensure it runs after alert dismisses
            DispatchQueue.main.async {
                closeWindow()
            }
        }
        Button("Cancel", role: .cancel) {}
    }

    /// Closes the window - on macOS WindowGroup windows, dismiss() doesn't work
    private func closeWindow() {
        #if os(macOS)
        // For WindowGroup windows on macOS, we need to close the NSWindow directly
        NSApplication.shared.keyWindow?.close()
        #else
        dismiss()
        #endif
    }

    private func discardAlertMessage() -> some View {
        Text("What would you like to do with your unsaved changes?")
    }

    @ViewBuilder
    private func restoreAlertActions() -> some View {
        Button("Restore Draft") {
            if let draft = pendingDraft {
                loadDraft(draft)
            }
            pendingDraft = nil
        }
        Button("Ignore", role: .cancel) {
            pendingDraft = nil
        }
    }

    @ViewBuilder
    private func restoreAlertMessage() -> some View {
        if let draft = pendingDraft {
            Text("A draft from \(draft.formattedDate) is available. Would you like to restore it?")
        } else {
            Text("A draft is available. Would you like to restore it?")
        }
    }

    @State private var showingKeyboardShortcuts = false

    #if os(macOS)
    private var keyboardShortcutsHelp: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keyboard Shortcuts")
                .font(.headline)
                .padding(.bottom, 4)

            Group {
                shortcutRow("Save", keys: "⌘S")
                shortcutRow("Undo", keys: "⌘Z")
                shortcutRow("Redo", keys: "⇧⌘Z")
                shortcutRow("Find", keys: "⌘F")
                shortcutRow("Find Next", keys: "⌘G")
                shortcutRow("Find Previous", keys: "⇧⌘G")
                shortcutRow("Go to Line", keys: "⌘L")
                shortcutRow("Go to Symbol", keys: "⇧⌘O")
                shortcutRow("Commands", keys: "⇧⌘P")
                if assistSettings.isAvailable(forRemoteFile: isRemote) {
                    shortcutRow("Inline Assist", keys: "⌘I")
                }
                shortcutRow("Select Next Occurrence", keys: "⌘D")
                shortcutRow("Select All Occurrences", keys: "⇧⌘L")
                shortcutRow("Add Cursor Above / Below", keys: "⌥⌘↑ / ↓")
                shortcutRow("Add Cursor", keys: "⌥ click")
                if canTailFollow {
                    shortcutRow("Toggle Follow", keys: "⇧⌘T")
                }
            }
        }
        .padding()
        .frame(width: 220)
    }

    private func shortcutRow(_ action: String, keys: String) -> some View {
        HStack {
            Text(action)
            Spacer()
            Text(keys)
                .foregroundColor(.secondary)
                .font(.system(.body, design: .monospaced))
        }
    }

    #endif

    private func handleAppear() {
        print("📝 CodeEditorView.onAppear - fileURL: \(String(describing: fileURL))")
        loadFile()
    }

    /// Reload from disk when a git op (discard / pull / merge / checkout /
    /// revert / undo / stash pop) modified the working tree. Two userInfo
    /// shapes are accepted:
    ///   - `paths: [String]` absolute paths whose working-tree copy moved.
    ///     We only reload when our file is in the list.
    ///   - `paths` missing or empty → "any file in this workdir might have
    ///     moved" (covers checkout/pull/merge where listing every changed
    ///     path is expensive). Reload if we live inside that workdir.
    ///
    /// Buffer-dirty branch: pop a confirmation alert instead of silently
    /// reloading, so we don't blow away the user's in-flight edits.
    private func handleGitFilesRestored(_ note: Notification) {
        guard let info = note.userInfo else { return }
        let myPath: String? = fileURL?.resolvingSymlinksInPath().path
        guard let me = myPath else { return }

        let pathsHit: Bool
        if let restored = info["paths"] as? [String], !restored.isEmpty {
            let resolved = restored.map { ($0 as NSString).resolvingSymlinksInPath }
            pathsHit = resolved.contains(me)
        } else if let workdir = info["workdir"] as? String {
            // No specific paths — check whether our file lives under this
            // repo's workdir.
            let normalizedWorkdir = (workdir as NSString).resolvingSymlinksInPath
            let prefix = normalizedWorkdir.hasSuffix("/") ? normalizedWorkdir : normalizedWorkdir + "/"
            pathsHit = me == normalizedWorkdir || me.hasPrefix(prefix)
        } else {
            return
        }
        guard pathsHit else { return }

        if hasUnsavedChanges {
            // Dirty — ask the user. The freshly-checked-out disk copy may
            // be wildly different from their buffer (different branch,
            // pulled remote, etc.), so silently clobbering is wrong.
            showingGitReloadPrompt = true
            return
        }
        loadFile()
    }

    private func handleDraftsChange() {
        guard let latestDraft = availableDrafts.first,
              pendingDraft == nil,
              !isLoading
        else { return }

        // Silent restore when safe: the latest draft was written AFTER the
        // file we just loaded was last modified on disk. That means the draft
        // is strictly newer than what's on disk and there's no risk of the
        // user's unsaved edits being older than an external change. This is
        // the seamless tab-switch behavior the user expects — no extra alert
        // tap.
        if let loadedMod = loadedFileModDate, latestDraft.timestamp > loadedMod {
            loadDraft(latestDraft)
            editorLogger.debug("silently restored newer draft for \(LogRedaction.name(displayFilename), privacy: .public)")
            return
        }

        // For remote files we don't have a local mod time; if the draft is
        // newer than when we loaded the file (this session) AND was written
        // by a previous session of THIS view (i.e. the file load happened
        // before the draft was made), restore silently. Otherwise fall back
        // to the confirmation alert so the user can decide.
        if loadedFileModDate == nil, latestDraft.timestamp > fileLoadedAt {
            loadDraft(latestDraft)
            editorLogger.debug("silently restored draft for remote file \(LogRedaction.name(displayFilename), privacy: .public)")
            return
        }

        pendingDraft = latestDraft
        showingDraftRestoreAlert = true
    }

    /// Called on every editor change. Mirrors the live buffer to
    /// EditorBufferStore so the session manager can persist a draft on tab
    /// switch / close / app exit, updates the per-tab dirty indicator, and
    /// resets the idle auto-save timer (so we get one save ~30s after typing
    /// stops rather than on every keystroke).
    private func handleTextDidChange() {
        if let sessionID, EditorBufferStore.shared.snapshot(for: sessionID) != nil {
            // O(1): the snapshot reads the document on demand.
            EditorBufferStore.shared.refresh(sessionID, from: document)
        } else {
            publishBufferSnapshot()
        }
        if let sessionID {
            CodeEditorSessionManager.shared.setDirty(sessionID, hasUnsavedChanges)
        }
        scheduleIdleDraftSave()
    }

    /// Push the current view state into the shared buffer mirror.
    private func publishBufferSnapshot() {
        guard let sessionID else { return }
        let target: CodeEditorTarget = {
            if isRemote, let remoteName, let remotePath {
                return .remote(name: remoteName, path: remotePath)
            }
            return .local(fileURL ?? URL(fileURLWithPath: "/"))
        }()
        EditorBufferStore.shared.update(EditorBufferSnapshot(
            sessionID: sessionID,
            target: target,
            document: document,
            originalContent: originalContent,
            loadedAt: fileLoadedAt
        ))
    }

    /// Reset (and start) the idle auto-save timer. Each keystroke pushes the
    /// fire time out by `draftAutoSaveInterval` so we only write to disk
    /// during real editing pauses.
    private func scheduleIdleDraftSave() {
        draftAutoSaveTimer?.invalidate()
        guard hasUnsavedChanges else { return }
        draftAutoSaveTimer = Timer.scheduledTimer(
            withTimeInterval: draftAutoSaveInterval,
            repeats: false
        ) { [self] _ in
            Task { @MainActor in
                idleDraftSaveDidFire()
            }
        }
    }

    private func idleDraftSaveDidFire() {
        guard hasUnsavedChanges else { return }
        // Prefer the manager when this view is hosted in a tabbed session —
        // it surfaces the "Draft saved" hint on the tab strip. Fall back to
        // the view's own draft path for standalone (non-tabbed) windows.
        if let sessionID {
            publishBufferSnapshot()
            _ = CodeEditorSessionManager.shared.autoSaveDirty(sessionID: sessionID)
        } else {
            autoSaveDraft()
        }
        editorLogger.debug("idle auto-save fired for \(LogRedaction.name(displayFilename), privacy: .public)")
    }

    private func handleScenePhaseChange(_ oldPhase: ScenePhase, _ newPhase: ScenePhase) {
        // Save draft when app goes to background or becomes inactive (e.g., user switches apps).
        // Tabbed sessions are also covered by the session manager's
        // willResignActive/willTerminate observer, which saves ALL dirty tabs
        // in one shot — but firing here too is safe (DraftManager writes a
        // unique timestamped file; the manager-level save will be a no-op if
        // we already cleared the dirty bit).
        if (newPhase == .background || newPhase == .inactive) && hasUnsavedChanges, sessionID == nil {
            autoSaveDraft()
        }
    }

    private func handleCancel() {
        if hasUnsavedChanges {
            showingDiscardAlert = true
        } else {
            cleanup()
            closeWindow()
        }
    }

    // MARK: - Editor Content

    /// Whether tail follow can be enabled (local file with URL or remote file with path)
    private var canTailFollow: Bool {
        (fileURL != nil) || (isRemote && remoteName != nil && remotePath != nil)
    }

    @ViewBuilder
    private var editorContent: some View {
        let editor = keystoneEditor.commands(hostEditorCommands)
        if assistSettings.isAvailable(forRemoteFile: isRemote) {
            let isRemoteFile = isRemote
            editor.inlineAssist { request in
                try await EditorAssistService.shared.rewrite(request, isRemoteFile: isRemoteFile)
            }
        } else {
            editor
        }
    }

    /// Enter Space's own entries in the editor's command palette (⌘⇧P).
    private var hostEditorCommands: [EditorCommand] {
        var commands: [EditorCommand] = []
        if hasUnsavedChanges {
            commands.append(EditorCommand(id: "es.save", title: String(localized: "Save"), systemImage: "square.and.arrow.down", shortcut: "⌘S") { saveFile() })
        }
        if isPreviewable {
            commands.append(EditorCommand(id: "es.preview", title: String(localized: "Preview in Browser"), systemImage: "eye") { openPreview() })
        }
        if !availableDrafts.isEmpty {
            commands.append(EditorCommand(id: "es.drafts", title: String(localized: "Version History"), systemImage: "doc.on.doc") { showingDraftPicker = true })
        }
        return commands
    }

    private var keystoneEditor: KeystoneEditor {
        KeystoneEditor(
            document: document,
            language: $language,
            configuration: keystoneConfig,
            findReplaceManager: findReplaceManager,
            cursorPosition: $cursorPosition,
            scrollToCursor: $scrollToCursor,
            isTailFollowEnabled: canTailFollow ? $tailFollow.isEnabled : nil,
            onChange: { _ in
                handleTextDidChange()
            },
            onToggleTailFollow: canTailFollow ? toggleTailFollow : nil,
            onConvertLineEndings: { _ in
                // The conversion is an edit; the document is already marked modified
                handleTextDidChange()
            },
            onConvertIndentation: { _ in
                handleTextDidChange()
            },
            onAutoLanguageChange: { _, message in
                autoLanguageAlertMessage = message
                showingAutoLanguageAlert = true
            }
        )
    }

    // MARK: - Main Content

    @ViewBuilder
    private var mainContent: some View {
        VStack(spacing: 0) {
            if isLoading {
                loadingView
            } else if let error = loadError {
                errorView(error)
            } else {
                editorContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Toolbar Items

    @ViewBuilder
    private var editorToolbarItems: some View {
        // Drafts (if available)
        if !availableDrafts.isEmpty {
            Button(action: { showingDraftPicker = true }) {
                Label("Drafts", systemImage: "doc.on.doc")
            }
        }

        // Preview (HTML / SVG only — re-exports the live editor buffer
        // each tap so unsaved edits show up immediately).
        if isPreviewable {
            Button(action: openPreview) {
                Label("Preview", systemImage: "eye")
            }
            .help("Preview in browser")
        }
    }

    // MARK: - HTML Preview

    /// File types that get a Preview button. SVG renders fine in WKWebView too.
    private static let previewExtensions: Set<String> = ["html", "htm", "svg", "xhtml"]
    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    /// Render the live buffer as Markdown → HTML and load into the
    /// preview WebView. Uses Apple's Foundation `AttributedString`
    /// markdown parser for correctness on common syntax (headers,
    /// bold/italic, links, lists, code spans + fences, blockquotes)
    /// and wraps the result in a small styled HTML document so it's
    /// readable in dark mode.
    private func openMarkdownPreview() {
        let html = Self.renderMarkdownToHTML(document.text, title: displayFilename)
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("es-md-preview-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let stem = (displayFilename as NSString).deletingPathExtension
        let target = tempDir.appendingPathComponent("\(stem).html")
        do {
            try html.write(to: target, atomically: true, encoding: .utf8)
        } catch {
            editorLogger.error("markdown preview write failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return
        }
        if let prior = previewTempFileURL { try? FileManager.default.removeItem(at: prior) }
        previewTempFileURL = target
        launchPreview(url: target)
    }

    /// Convert raw markdown to a self-contained styled HTML document.
    /// Handles the common subset (ATX headers, **bold**, *italic*,
    /// backtick code, fenced code blocks, links, lists, blockquotes,
    /// horizontal rules, paragraphs). Not a full CommonMark parser —
    /// nested lists and reference links aren't perfect — but covers
    /// 95% of typical README / notes content. Embeds dark-mode CSS so
    /// the preview reads cleanly on iPhone + Mac in either appearance.
    static func renderMarkdownToHTML(_ markdown: String, title: String) -> String {
        var body = ""
        var inCodeFence = false
        var codeLang = ""
        var codeBuffer: [String] = []
        var inList = false
        var listKind: String = "ul"
        var paragraphBuffer: [String] = []
        // Table parsing state — we collect a header row + separator row
        // then any number of body rows until a non-pipe line.
        var tableHeader: [String]?
        var tableRows: [[String]] = []
        var tableAlign: [String] = []   // "left" | "center" | "right" | ""

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let text = paragraphBuffer.joined(separator: " ")
            body += "<p>\(applyInlineMarkdown(text))</p>\n"
            paragraphBuffer.removeAll()
        }
        func closeList() {
            if inList { body += "</\(listKind)>\n"; inList = false }
        }
        func splitRow(_ s: String) -> [String] {
            // Trim leading/trailing pipes then split on pipe. Filter
            // out the empty leading/trailing cell that strict GitHub
            // tables produce.
            var trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("|") { trimmed.removeFirst() }
            if trimmed.hasSuffix("|") { trimmed.removeLast() }
            return trimmed.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func flushTable() {
            guard let header = tableHeader else { return }
            body += "<table>\n<thead><tr>"
            for (idx, cell) in header.enumerated() {
                let align = idx < tableAlign.count ? tableAlign[idx] : ""
                let style = align.isEmpty ? "" : " style=\"text-align:\(align)\""
                body += "<th\(style)>\(applyInlineMarkdown(cell))</th>"
            }
            body += "</tr></thead>\n<tbody>\n"
            for row in tableRows {
                body += "<tr>"
                for (idx, cell) in row.enumerated() {
                    let align = idx < tableAlign.count ? tableAlign[idx] : ""
                    let style = align.isEmpty ? "" : " style=\"text-align:\(align)\""
                    body += "<td\(style)>\(applyInlineMarkdown(cell))</td>"
                }
                body += "</tr>\n"
            }
            body += "</tbody></table>\n"
            tableHeader = nil
            tableRows.removeAll()
            tableAlign.removeAll()
        }

        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        var i = 0
        while i < lines.count {
            let line = String(lines[i])
            // Code fence start/end
            if line.hasPrefix("```") {
                flushTable()
                if inCodeFence {
                    let escaped = codeBuffer.joined(separator: "\n")
                        .replacingOccurrences(of: "&", with: "&amp;")
                        .replacingOccurrences(of: "<", with: "&lt;")
                        .replacingOccurrences(of: ">", with: "&gt;")
                    body += "<pre><code class=\"lang-\(codeLang)\">\(escaped)</code></pre>\n"
                    codeBuffer.removeAll()
                    inCodeFence = false
                    codeLang = ""
                } else {
                    flushParagraph(); closeList()
                    inCodeFence = true
                    codeLang = String(line.dropFirst(3))
                }
                i += 1; continue
            }
            if inCodeFence { codeBuffer.append(line); i += 1; continue }

            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // GitHub-flavored Markdown tables: header line | separator | body rows
            // Detected by: current line contains a pipe AND the *next* line
            // is a separator like `| --- | :---: | ---: |` or `---|---`.
            if tableHeader == nil,
               trimmed.contains("|"),
               i + 1 < lines.count {
                let next = String(lines[i + 1]).trimmingCharacters(in: .whitespaces)
                if next.contains("|"),
                   next.range(of: #"^\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)+\|?$"#, options: .regularExpression) != nil {
                    flushParagraph(); closeList()
                    tableHeader = splitRow(trimmed)
                    let separators = splitRow(next)
                    tableAlign = separators.map { spec -> String in
                        let l = spec.hasPrefix(":")
                        let r = spec.hasSuffix(":")
                        switch (l, r) {
                        case (true, true):  return "center"
                        case (false, true): return "right"
                        case (true, false): return "left"
                        default:            return ""
                        }
                    }
                    i += 2
                    continue
                }
            }
            // Continuation of a table?
            if tableHeader != nil {
                if trimmed.contains("|") {
                    tableRows.append(splitRow(trimmed))
                    i += 1; continue
                }
                // Non-pipe line ends the table.
                flushTable()
            }

            // Blank line ends paragraphs / lists
            if trimmed.isEmpty {
                flushParagraph(); closeList()
                i += 1; continue
            }
            // ATX headers
            if let match = trimmed.range(of: #"^(#{1,6})\s+(.+)$"#, options: .regularExpression) {
                flushParagraph(); closeList()
                let content = String(trimmed[match])
                let hashes = content.prefix(while: { $0 == "#" })
                let level = min(6, hashes.count)
                let text = content.dropFirst(level).trimmingCharacters(in: .whitespaces)
                body += "<h\(level)>\(applyInlineMarkdown(text))</h\(level)>\n"
                i += 1; continue
            }
            // Horizontal rule
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph(); closeList()
                body += "<hr/>\n"
                i += 1; continue
            }
            // Blockquote
            if trimmed.hasPrefix("> ") {
                flushParagraph(); closeList()
                let inner = String(trimmed.dropFirst(2))
                body += "<blockquote><p>\(applyInlineMarkdown(inner))</p></blockquote>\n"
                i += 1; continue
            }
            // Unordered list
            if let m = trimmed.range(of: #"^[-*+]\s+(.+)$"#, options: .regularExpression) {
                flushParagraph()
                if !inList || listKind != "ul" {
                    closeList()
                    body += "<ul>\n"
                    inList = true; listKind = "ul"
                }
                let content = String(trimmed[m])
                let item = String(content.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                body += "<li>\(applyInlineMarkdown(item))</li>\n"
                i += 1; continue
            }
            // Ordered list
            if let m = trimmed.range(of: #"^\d+\.\s+(.+)$"#, options: .regularExpression) {
                flushParagraph()
                if !inList || listKind != "ol" {
                    closeList()
                    body += "<ol>\n"
                    inList = true; listKind = "ol"
                }
                let content = String(trimmed[m])
                if let dot = content.firstIndex(of: ".") {
                    let item = String(content[content.index(after: dot)...]).trimmingCharacters(in: .whitespaces)
                    body += "<li>\(applyInlineMarkdown(item))</li>\n"
                }
                i += 1; continue
            }
            // Default: paragraph text accumulator
            paragraphBuffer.append(trimmed)
            i += 1
        }
        flushParagraph(); closeList(); flushTable()
        if inCodeFence {
            let escaped = codeBuffer.joined(separator: "\n")
                .replacingOccurrences(of: "<", with: "&lt;")
            body += "<pre><code>\(escaped)</code></pre>\n"
        }

        return Self.markdownPreviewShell(title: title, body: body)
    }

    /// Inline-style markdown: **bold**, *italic*, `code`, [link](url),
    /// ![alt](src) images (so GitHub-style badges work), and a
    /// link-around-image form `[![alt](src)](url)` since shields.io
    /// badges are usually wrapped in their target link.
    static func applyInlineMarkdown(_ s: String) -> String {
        var out = s
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        // Inline code first so its contents aren't transformed further.
        out = out.replacingOccurrences(
            of: #"`([^`]+)`"#,
            with: "<code>$1</code>",
            options: .regularExpression
        )
        // Bold
        out = out.replacingOccurrences(
            of: #"\*\*([^*]+)\*\*"#,
            with: "<strong>$1</strong>",
            options: .regularExpression
        )
        // Italic
        out = out.replacingOccurrences(
            of: #"\*([^*]+)\*"#,
            with: "<em>$1</em>",
            options: .regularExpression
        )
        // Linked image: [![alt](src)](url) — GitHub badges
        out = out.replacingOccurrences(
            of: #"\[!\[([^\]]*)\]\(([^)]+)\)\]\(([^)]+)\)"#,
            with: "<a href=\"$3\"><img src=\"$2\" alt=\"$1\"/></a>",
            options: .regularExpression
        )
        // Plain image: ![alt](src)
        out = out.replacingOccurrences(
            of: #"!\[([^\]]*)\]\(([^)]+)\)"#,
            with: "<img src=\"$2\" alt=\"$1\"/>",
            options: .regularExpression
        )
        // Markdown links [text](url)
        out = out.replacingOccurrences(
            of: #"\[([^\]]+)\]\(([^)]+)\)"#,
            with: "<a href=\"$2\">$1</a>",
            options: .regularExpression
        )
        return out
    }

    /// Escape text for use inside an HTML element (the preview page title is a file name).
    static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func markdownPreviewShell(title: String, body: String) -> String {
        // Inline CSS so the preview has reasonable typography without
        // an external stylesheet. Adapts to dark mode via prefers-color-scheme.
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0" />
        <title>\(Self.escapeHTML(title))</title>
        <style>
        :root { color-scheme: light dark; }
        body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
               max-width: 760px; margin: 0 auto; padding: 24px;
               line-height: 1.55; color: #1d1d1f; background: #ffffff; }
        h1, h2, h3, h4, h5, h6 { font-weight: 600; line-height: 1.25; margin-top: 1.6em; }
        h1 { font-size: 2.0em; border-bottom: 1px solid #e1e4e8; padding-bottom: 0.3em; }
        h2 { font-size: 1.5em; border-bottom: 1px solid #e1e4e8; padding-bottom: 0.3em; }
        h3 { font-size: 1.2em; }
        a { color: #0a84ff; text-decoration: none; }
        a:hover { text-decoration: underline; }
        code { background: rgba(135, 131, 120, 0.15); padding: 2px 6px; border-radius: 4px;
               font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 0.92em; }
        pre { background: rgba(135, 131, 120, 0.10); padding: 12px 14px; border-radius: 8px;
              overflow-x: auto; font-family: ui-monospace, "SF Mono", Menlo, monospace;
              font-size: 0.88em; }
        pre code { background: transparent; padding: 0; border-radius: 0; }
        blockquote { border-left: 4px solid #d0d7de; margin: 1em 0; padding: 0 1em; color: #57606a; }
        ul, ol { padding-left: 1.6em; }
        li { margin: 0.3em 0; }
        hr { border: none; height: 1px; background: #d0d7de; margin: 2em 0; }
        img { max-width: 100%; height: auto; vertical-align: middle; }
        table { border-collapse: collapse; margin: 1em 0; display: block; overflow-x: auto;
                max-width: 100%; }
        thead th { background: rgba(135, 131, 120, 0.10); }
        th, td { border: 1px solid #d0d7de; padding: 6px 12px; text-align: left;
                 vertical-align: top; }
        @media (prefers-color-scheme: dark) {
          body { color: #e6edf3; background: #0d1117; }
          h1, h2 { border-bottom-color: #30363d; }
          code, pre { background: rgba(110, 118, 129, 0.4); }
          a { color: #2f81f7; }
          blockquote { border-left-color: #3d444c; color: #8b949e; }
          hr { background: #30363d; }
          th, td { border-color: #30363d; }
          thead th { background: rgba(110, 118, 129, 0.25); }
        }
        </style>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """
    }

    private var isPreviewable: Bool {
        let ext = (displayFilename as NSString).pathExtension.lowercased()
        return Self.previewExtensions.contains(ext) || Self.markdownExtensions.contains(ext)
    }

    private func openPreview() {
        let ext = (displayFilename as NSString).pathExtension.lowercased()

        // Markdown files take a different path: render the buffer to
        // HTML in-process and load that rendered HTML into the
        // preview. Always uses the live editor buffer so changes show
        // up immediately — no need to save first like HTML preview.
        if Self.markdownExtensions.contains(ext) {
            openMarkdownPreview()
            return
        }

        let safeExt = Self.previewExtensions.contains(ext) ? ext : "html"

        // REMOTE + clean buffer: hand the rclone HTTP server URL to the in-app
        // browser. This is the same approach the file-row "Open in Browser"
        // action uses — relative paths, fetch() calls, and nested-page links
        // all work because the browser is hitting a real HTTP server, not a
        // file:// URL.
        if isRemote, !hasUnsavedChanges, let remote = remoteName, let path = remotePath {
            Task { await openRemoteHTTPPreview(remote: remote, path: path) }
            return
        }

        // LOCAL files: PRIORITIZE the rclone HTTP URL when this local path
        // is inside an alias-to-local remote — otherwise file:// resolves
        // relative paths from the document's own folder only and breaks
        // cross-folder asset loading (e.g. /styles/main.css from /pages/x.html).
        // Falls back to file:// when no matching alias is found.
        if !isRemote, !hasUnsavedChanges, let orig = fileURL,
           let (aliasName, relPath) = Self.aliasRemoteForLocalPath(orig.path) {
            Task { await openRemoteHTTPPreview(remote: aliasName, path: relPath) }
            return
        }
        if !isRemote, let orig = fileURL {
            let urlToOpen: URL
            if !hasUnsavedChanges {
                urlToOpen = orig
            } else {
                let parent = orig.deletingLastPathComponent()
                let stem = orig.deletingPathExtension().lastPathComponent
                let sibling = parent.appendingPathComponent(".\(stem).es-preview.\(safeExt)")
                do { try document.text.write(to: sibling, atomically: true, encoding: .utf8) } catch { return }
                if let prior = previewTempFileURL { try? FileManager.default.removeItem(at: prior) }
                previewTempFileURL = sibling
                urlToOpen = sibling
            }
            launchPreview(url: urlToOpen)
            return
        }

        // REMOTE files: download the file PLUS its sibling assets (CSS / JS /
        // images / fonts in the same folder) into a fresh temp dir so the
        // browser can resolve relative paths. Without this, every <img>/<link>
        // 404s and the page looks blank.
        guard let remote = remoteName, let remotePath = remotePath else { return }
        Task { await prepareRemotePreview(remote: remote, remotePath: remotePath, ext: safeExt) }
    }

    /// Materialize the remote document + its companion assets into a temp dir,
    /// then open the in-app browser at the document. We download a CONSERVATIVE
    /// set of types (style/script/image/font) only, capped per-file by size,
    /// and skip the file we already have in the editor buffer (we write the
    /// live buffer contents on top).
    private func prepareRemotePreview(remote: String, remotePath: String, ext: String) async {
        let parent = (remotePath as NSString).deletingLastPathComponent
        let docName = (remotePath as NSString).lastPathComponent

        // Fresh dir per preview so an old run doesn't leak.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("es-preview-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Write the live editor buffer as the document.
        let docURL = dir.appendingPathComponent(docName)
        try? document.text.write(to: docURL, atomically: true, encoding: .utf8)

        // List the parent folder and download companion assets up to a cap.
        let assetExts: Set<String> = [
            "css", "js", "mjs", "map",
            "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "avif",
            "woff", "woff2", "ttf", "otf", "eot",
            "json"
        ]
        let maxFiles = 60
        let maxBytesPerFile: Int64 = 5 * 1024 * 1024  // 5 MB sanity cap

        let files: [DirectRemoteFile] = await withCheckedContinuation { cont in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: parent) { result in
                if case .success(let f) = result { cont.resume(returning: f) }
                else { cont.resume(returning: []) }
            }
        }

        let companions = files
            .filter { !$0.isDirectory && $0.name != docName }
            .filter { assetExts.contains(($0.name as NSString).pathExtension.lowercased()) }
            .filter { $0.size <= maxBytesPerFile }
            .prefix(maxFiles)

        await withTaskGroup(of: Void.self) { group in
            for f in companions {
                group.addTask {
                    let remoteFilePath = parent.isEmpty ? f.name : "\(parent)/\(f.name)"
                    let dest = dir.appendingPathComponent(f.name)
                    try? await DirectRcloneInterface.shared.downloadFile(
                        remote: remote,
                        remotePath: remoteFilePath,
                        localPath: dest.path
                    )
                }
            }
        }

        await MainActor.run {
            if let prior = previewTempFileURL?.deletingLastPathComponent(),
               prior.lastPathComponent.hasPrefix("es-preview-") {
                try? FileManager.default.removeItem(at: prior)
            }
            previewTempFileURL = docURL
            launchPreview(url: docURL)
        }
    }

    /// Find an rclone alias-to-local remote whose target path contains
    /// `localPath`, returning (alias name, path-relative-to-alias-root).
    /// Returns nil when no alias covers the path. Used by the HTML preview
    /// path so a file living under e.g. `~/Documents/scripts/blaineam.github.io`
    /// can be served via the alias remote's rclone HTTP endpoint, letting
    /// cross-folder assets resolve correctly.
    static func aliasRemoteForLocalPath(
        _ localPath: String,
        config injectedConfig: String? = nil
    ) -> (alias: String, relativePath: String)? {
        let canonical = (localPath as NSString).resolvingSymlinksInPath
        let config = injectedConfig ?? DirectRcloneInterface.shared.loadConfigFromAllSources()
        let lines = config.components(separatedBy: .newlines)
        var bestAlias: String? = nil
        var bestRel: String = ""
        var bestPrefixLen = 0
        var currentSection: String? = nil
        var sectionType: String? = nil
        var sectionRemoteValue: String? = nil

        func evaluateCurrent() {
            guard let name = currentSection,
                  sectionType == "alias",
                  var value = sectionRemoteValue else { return }
            // Strip wrapping quotes (handles """…""").
            while value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
            }
            if value.contains(":") || value.isEmpty { return }
            if value.hasPrefix("~/") {
                let home: String
                #if os(macOS)
                home = FileManager.default.homeDirectoryForCurrentUser.path
                #else
                home = NSHomeDirectory()
                #endif
                value = home + String(value.dropFirst(1))
            }
            let aliasRoot = (value as NSString).resolvingSymlinksInPath
            let prefix = aliasRoot.hasSuffix("/") ? aliasRoot : aliasRoot + "/"
            if canonical == aliasRoot || canonical.hasPrefix(prefix) {
                if prefix.count > bestPrefixLen {
                    bestAlias = name
                    if canonical == aliasRoot {
                        bestRel = ""
                    } else {
                        bestRel = String(canonical.dropFirst(prefix.count))
                    }
                    bestPrefixLen = prefix.count
                }
            }
        }

        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                evaluateCurrent()
                currentSection = String(trimmed.dropFirst().dropLast())
                sectionType = nil
                sectionRemoteValue = nil
                continue
            }
            guard currentSection != nil else { continue }
            if trimmed.hasPrefix("type") && trimmed.contains("=") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    sectionType = String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
            if trimmed.hasPrefix("remote") && trimmed.contains("=") {
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    sectionRemoteValue = String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        evaluateCurrent()
        guard let alias = bestAlias else { return nil }
        return (alias, bestRel)
    }

    /// Mirror of RemoteFilesView.openInBrowser — builds the rclone HTTP URL
    /// for `<remote>:<path>` and opens it in the in-app browser. Lets the
    /// preview load nested pages, CSS / JS / fetch() etc. against a real
    /// HTTP server instead of a file:// dump that breaks every relative URL.
    private func openRemoteHTTPPreview(remote: String, path: String) async {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else {
            return
        }
        let encodedPath = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let browserURL = components.url else { return }
        await MainActor.run { launchPreview(url: browserURL) }
    }

    private func launchPreview(url: URL) {
        #if os(macOS)
        InAppBrowserWindowManager.shared.open(url: url, title: displayFilename)
        #else
        htmlPreviewURL = url
        showingHTMLPreview = true
        #endif
    }

    // MARK: - Loading/Error Views

    private var loadingView: some View {
        VStack {
            ProgressView()
            Text("Loading file...")
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorView(_ error: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundColor(.orange)
            Text("Error Loading File")
                .font(.headline)
            Text(error)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            Button("Retry") {
                loadFile()
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Draft Picker

    private var draftPickerSheet: some View {
        NavigationStack {
            List {
                // Current/Original version section
                Section {
                    Button(action: {
                        // Revert to original content
                        document.replaceAll(with: originalContent, markSaved: true)
                        showingDraftPicker = false
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Original Version")
                                    .font(.headline)
                                Text(!document.isModified ? "Currently viewing" : "Revert to saved version")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if !document.isModified {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!document.isModified)
                } header: {
                    Text("Saved Version")
                }

                // Drafts section
                if !availableDrafts.isEmpty {
                    Section {
                        ForEach(availableDrafts) { draft in
                            Button(action: {
                                loadDraft(draft)
                                showingDraftPicker = false
                            }) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(draft.displayName)
                                            .font(.headline)
                                        Text(draft.formattedDate)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    deleteDraft(draft)
                                } label: {
                                    Label("Delete Draft", systemImage: "trash")
                                }
                            }
                        }
                        .onDelete { indexSet in
                            for index in indexSet {
                                DraftManager.shared.deleteDraft(at: availableDrafts[index].url)
                            }
                            availableDrafts.remove(atOffsets: indexSet)
                        }
                    } header: {
                        HStack {
                            Text("Saved Drafts")
                            Spacer()
                            if availableDrafts.count > 1 {
                                Button("Delete All", role: .destructive) {
                                    deleteAllDrafts()
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            #if os(macOS)
            .listStyle(.inset)
            #endif
            .navigationTitle("Version History")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingDraftPicker = false
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 300)
        #endif
    }

    private func deleteDraft(_ draft: DraftInfo) {
        DraftManager.shared.deleteDraft(at: draft.url)
        availableDrafts.removeAll { $0.id == draft.id }
    }

    private func deleteAllDrafts() {
        for draft in availableDrafts {
            DraftManager.shared.deleteDraft(at: draft.url)
        }
        availableDrafts.removeAll()
    }

    // MARK: - File Operations

    private func loadFile() {
        print("📝 loadFile() called - fileURL: \(String(describing: fileURL)), isRemote: \(isRemote), remotePath: \(String(describing: remotePath))")

        isLoading = true
        loadError = nil

        // Screenshot automation: the Keystone `codeeditor` scene must show real
        // highlighted code, but there is no remote to fetch bytes from in
        // screenshot mode (and loadRemoteFile spins on locks / file-info / a
        // native download). Inject a small, self-contained Swift sample
        // directly so the editor renders syntax highlighting immediately.
        if EnterSpaceScreenshotMode.isActive && isRemote {
            let demo = EnterSpaceScreenshotMode.codeEditorDemoContent
            language = KeystoneLanguage.detect(
                from: (EnterSpaceScreenshotMode.codeEditorDemoPath as NSString).lastPathComponent)
            document.replaceAll(with: demo, markSaved: true)
            originalContent = demo
            keystoneConfig.detectSettings(from: demo)
            fileLoadedAt = Date()
            isLoading = false
            publishBufferSnapshot()
            return
        }

        if isRemote {
            // For remote files, use remotePath instead of fileURL
            guard let remotePath = remotePath, let remoteName = remoteName else {
                print("📝 loadFile() - remote file but missing remotePath or remoteName")
                loadError = "Missing remote configuration"
                isLoading = false
                return
            }

            // Extract filename from remote path for language detection
            let filename = (remotePath as NSString).lastPathComponent
            language = KeystoneLanguage.detect(from: filename)

            // For drafts, create a pseudo-URL from remote path
            let pseudoURL = URL.remotePath("/remote/\(remoteName)/\(remotePath)")
            availableDrafts = DraftManager.shared.findDrafts(for: pseudoURL)

            loadRemoteFile()
        } else {
            // For local files, require fileURL
            guard let url = fileURL else {
                print("📝 loadFile() - local file but fileURL is nil")
                loadError = "No file URL provided"
                isLoading = false
                return
            }

            print("📝 loadFile() - loading local file: \(url.path)")
            language = KeystoneLanguage.detect(from: url.lastPathComponent)
            availableDrafts = DraftManager.shared.findDrafts(for: url)
            loadLocalFile(url)
        }
    }

    /// Validates that content is actually parseable for the detected language.
    /// For JSON files, checks if content is valid JSON. For large files with invalid JSON
    /// (like base64 strings), falls back to plainText to prevent parser hangs.
    private func validateLanguageForContent(_ content: String) {
        language = Self.languageAfterValidating(language, content: content)
    }

    /// Pure core of `validateLanguageForContent`: the language the editor
    /// should actually use for `content` given the extension-detected one.
    static func languageAfterValidating(_ detected: KeystoneLanguage, content: String) -> KeystoneLanguage {
        var language = detected
        // Only validate JSON files to prevent parser hangs on large invalid content
        guard language == .json else { return language }

        // Quick check: valid JSON should start with { or [ (after trimming whitespace)
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstChar = trimmed.first else {
            print("📝 Empty content, keeping JSON language")
            return language
        }

        // If it doesn't look like JSON structure at all, switch to plain text
        if firstChar != "{" && firstChar != "[" {
            print("📝 File doesn't start with JSON structure, switching to plainText")
            language = .plainText
            return language
        }

        // For large files (>1MB), do a quick validation to avoid parser hangs
        if content.count > 1_000_000 {
            // Try parsing a small prefix to validate JSON
            let sampleSize = min(content.count, 10_000)
            let sampleStart = content.index(content.startIndex, offsetBy: sampleSize)
            let sample = String(content[..<sampleStart])

            // Check if sample looks like valid JSON (has matching braces/brackets pattern)
            let openBraces = sample.filter { $0 == "{" || $0 == "[" }.count
            let closeBraces = sample.filter { $0 == "}" || $0 == "]" }.count

            // If heavily imbalanced or very few structures for the size, likely not JSON
            if openBraces == 0 || (closeBraces == 0 && openBraces > 2) {
                print("📝 Large file (\(content.count) chars) doesn't look like valid JSON, switching to plainText")
                language = .plainText
                return language
            }

            // Also check for base64 patterns - long strings of alphanumeric without JSON structure
            let alphanumericRatio = Double(sample.filter { $0.isLetter || $0.isNumber }.count) / Double(sample.count)
            let structureRatio = Double(sample.filter { "{}[]:,\"".contains($0) }.count) / Double(sample.count)

            if alphanumericRatio > 0.9 && structureRatio < 0.05 {
                print("📝 Large file appears to be base64 or similar encoding, switching to plainText")
                language = .plainText
                return language
            }
        }

        print("📝 JSON validation passed, keeping JSON language")
        return language
    }

    private func loadLocalFile(_ url: URL) {
        print("📝 loadLocalFile() - url: \(url.path)")
        do {
            // Encrypted-rclone.conf detect-and-decrypt. Reading raw bytes
            // first so the marker check works even on files that aren't
            // valid UTF-8 (encrypted blobs aren't).
            let rawData = try Data(contentsOf: url)
            let content: String
            if RcloneConfCrypto.isEncrypted(rawData) {
                wasEncryptedConf = true
                guard let pw = RcloneConfPasswordManager.password, !pw.isEmpty else {
                    throw RcloneConfCrypto.CryptoError.missingPassword
                }
                content = try RcloneConfCrypto.decrypt(at: url, password: pw)
            } else {
                wasEncryptedConf = false
                guard let utf8 = String(data: rawData, encoding: .utf8) else {
                    throw RcloneConfCrypto.CryptoError.invalidUTF8
                }
                content = utf8
            }
            print("📝 loadLocalFile() - loaded \(content.count) characters\(wasEncryptedConf ? " (decrypted)" : "")")
            validateLanguageForContent(content)
            document.replaceAll(with: content, markSaved: true)
            originalContent = content
            keystoneConfig.detectSettings(from: content)
            // Capture load timing + on-disk mod time so the auto-restore path
            // can decide whether the latest draft is safely newer than disk.
            fileLoadedAt = Date()
            loadedFileModDate = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            isLoading = false
            publishBufferSnapshot()
            print("📝 loadLocalFile() - success, isLoading = false\(wasEncryptedConf ? " (encrypted conf)" : "")")
        } catch {
            print("📝 loadLocalFile() - ERROR: \(error.localizedDescription)")
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    private func loadRemoteFile() {
        guard let remoteName = remoteName, let remotePath = remotePath else {
            loadError = "Missing remote configuration"
            isLoading = false
            return
        }

        let filename = (remotePath as NSString).lastPathComponent

        Task {
            // Generate a unique identifier for this edit session
            let sessionId = "\(remoteName):\(remotePath)"
            await MainActor.run {
                editSessionIdentifier = sessionId
            }

            // Step 1: Check for existing lock and try to acquire one
            print("🔒 [Editor] Checking lock for \(remotePath)")
            if let existingLock = await FileLockManager.shared.checkLock(remote: remoteName, path: remotePath) {
                if existingLock.lockedBy != DeviceIdentifier.shared.id {
                    // Locked by another device - show warning
                    await MainActor.run {
                        print("🔒 [Editor] File is locked by \(existingLock.deviceName)")
                        fileLock = existingLock
                        isLockedByOther = true
                        lockOwnerName = existingLock.deviceName
                        showingLockWarning = true
                    }
                }
            }

            // Try to acquire lock (will renew if we already have it)
            let lockResult = await FileLockManager.shared.acquireLock(remote: remoteName, path: remotePath)
            let hasLock: Bool
            switch lockResult {
            case .success:
                print("🔒 [Editor] Lock acquired successfully")
                hasLock = true
                await MainActor.run {
                    startLockRenewalTimer()
                }
            case .failure(let error):
                print("🔒 [Editor] Failed to acquire lock: \(error.localizedDescription)")
                hasLock = false
            }

            // Step 2: Get file info for version tracking
            var fileModTime: String = ""
            var fileSize: Int64 = 0

            do {
                let fileInfo = try await getRemoteFileInfo(remote: remoteName, path: remotePath)
                fileModTime = fileInfo.modTime
                fileSize = fileInfo.size
                print("📝 [Editor] File info - modTime: \(fileModTime), size: \(fileSize)")
            } catch {
                print("⚠️ [Editor] Could not get file info for version tracking: \(error)")
            }

            // Step 3: Start edit session for version tracking
            FileLockManager.shared.startEditSession(
                identifier: sessionId,
                remote: remoteName,
                path: remotePath,
                modTime: fileModTime,
                size: fileSize,
                hasLock: hasLock
            )

            // Step 4: Download the file
            let tempDir = FileManager.default.temporaryDirectory
            let tempURL = tempDir.appendingPathComponent(UUID().uuidString + "_" + filename)
            await MainActor.run {
                self.tempFileURL = tempURL
            }

            let fullRemotePath = "\(remoteName):\(remotePath)"
            print("📝 loadRemoteFile() - downloading: \(fullRemotePath) to \(tempURL.path)")

            let progressPath = FileManager.default.temporaryDirectory.appendingPathComponent(".download_progress_\(UUID().uuidString)").path
            let error = Rclone.getInstance().readFileNative(remotePath: fullRemotePath, destPath: tempURL.path, progressPath: progressPath)

            if let error = error {
                await MainActor.run {
                    print("📝 loadRemoteFile() - error: \(error.localizedDescription)")
                    loadError = error.localizedDescription
                    isLoading = false
                }
            } else {
                do {
                    let content = try String(contentsOf: tempURL, encoding: .utf8)
                    await MainActor.run {
                        print("📝 loadRemoteFile() - loaded \(content.count) characters")
                        validateLanguageForContent(content)
                        document.replaceAll(with: content, markSaved: true)
                        originalContent = content
                        keystoneConfig.detectSettings(from: content)
                        fileLoadedAt = Date()
                        // Remote files: no local mod date — auto-restore uses
                        // fileLoadedAt as the comparison basis.
                        loadedFileModDate = nil
                        isLoading = false
                        publishBufferSnapshot()
                    }
                } catch {
                    await MainActor.run {
                        print("📝 loadRemoteFile() - read error: \(error.localizedDescription)")
                        loadError = error.localizedDescription
                        isLoading = false
                    }
                }
            }
        }
    }

    /// Get remote file info for version tracking
    private func getRemoteFileInfo(remote: String, path: String) async throws -> (modTime: String, size: Int64) {
        return try await withCheckedThrowingContinuation { continuation in
            let json: [String: Any] = [
                // "name:" -- a bare name is a LOCAL relative path to rclone, so
                // the stat never reached the remote and version tracking
                // silently saw no file.
                "fs": remote.hasSuffix(":") ? remote : "\(remote):",
                "remote": path
            ]

            guard let jsonData = try? JSONSerialization.data(withJSONObject: json) else {
                continuation.resume(throwing: NSError(domain: "CodeEditor", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to serialize JSON"]))
                return
            }

            Rclone.getInstance().request(queryString: "operations/stat", jsonData: jsonData, timeout: 30, decodeAs: FileStatResponse.self) { response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let response = response {
                    continuation.resume(returning: (modTime: response.item.modTime, size: response.item.size))
                } else {
                    continuation.resume(throwing: NSError(domain: "CodeEditor", code: -1, userInfo: [NSLocalizedDescriptionKey: "No response"]))
                }
            }
        }
    }

    /// Response type for stat operation
    private struct FileStatResponse: Codable {
        let item: FileStatItem

        struct FileStatItem: Codable {
            let modTime: String
            let size: Int64

            enum CodingKeys: String, CodingKey {
                case modTime = "ModTime"
                case size = "Size"
            }
        }
    }

    private func saveFile() {
        isSaving = true

        if isRemote {
            saveRemoteFile()
        } else {
            guard let url = fileURL else {
                isSaving = false
                return
            }
            saveLocalFile(url)
        }
    }

    private func saveLocalFile(_ url: URL) {
        // One snapshot of the buffer for the whole save.
        let textContent = document.text
        do {
            if wasEncryptedConf {
                // Round-trip: re-encrypt the editor buffer back into the
                // RCLONE_ENCRYPT_V0: framed bytes before persisting, so
                // the on-disk file stays encrypted exactly as it was.
                guard let pw = RcloneConfPasswordManager.password, !pw.isEmpty else {
                    throw RcloneConfCrypto.CryptoError.missingPassword
                }
                try RcloneConfCrypto.encryptAndSave(plaintext: textContent, to: url, password: pw)
            } else {
                try textContent.write(to: url, atomically: true, encoding: .utf8)
            }
            originalContent = textContent
            document.markSaved()
            // Refresh load timestamp + mod date so the auto-restore path
            // doesn't see an in-flight save as "external change".
            fileLoadedAt = Date()
            loadedFileModDate = (try? FileManager.default
                .attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            publishBufferSnapshot()
            if let sessionID {
                CodeEditorSessionManager.shared.setDirty(sessionID, false)
            }

            // Clean up drafts after successful save
            DraftManager.shared.deleteAllDrafts(for: url)
            availableDrafts = []

            // If this is THE rclone.conf — the app's own working copy — persist
            // through the canonical path so this manual edit is stamped with a
            // FRESH generation and written to every synced store + working copy
            // (Keychain, iCloud KVS, the app-group-root copy). Doing the
            // Keychain/KVS writes by hand here (as before) left this edit
            // un-generationed, so cross-device reconciliation could resurrect
            // the old config over it.
            //
            // IDENTITY, NOT NAME. This used to match on `lastPathComponent`
            // alone, which made every file called "rclone.conf" anywhere on the
            // disk authoritative over the app's own config. There are at least
            // three on a normal install — the canonical app-group-root copy,
            // a stale one in the app-group Documents folder (which is exactly
            // what the in-app file browser puts in front of you, next to
            // EnterSpace.log), and the rclone CLI's own at
            // ~/.config/rclone/rclone.conf. Opening either of the other two and
            // saving took ITS contents, stamped them `.authored` — which
            // clears the tombstone of every section in the file — and gave them
            // a newer generation than the real config. Deleted remotes came
            // back, and the storage list flipped between two variants
            // depending on which write landed last. Reported as: "the menu bar
            // sometimes loads an outdated rclone.conf... it should not have 2
            // variations that it is switching between."
            //
            // The identity test lives on Rclone, next to `configPath`, so there
            // is one definition of "is this the config" and it is unit-tested.
            let isCanonicalConfig = Rclone.getInstance().isCanonicalConfigFile(url)
            if !isCanonicalConfig, url.lastPathComponent == "rclone.conf" {
                notTheConfigMessage = "This file is named rclone.conf but it isn't the "
                    + "one Enter Space uses, so your remotes are unchanged. It was saved "
                    + "where it is like any other file.\n\nEnter Space's configuration "
                    + "lives at:\n\(Rclone.getInstance().configPath.path)"
                showingNotTheConfigAlert = true
            }
            if isCanonicalConfig {
                // Reset crash count so this fresh config gets a clean slate.
                Rclone.getInstance().recordSuccessfulStartup()
                // `.authored`: the user typed this file. Every section in it
                // is an explicit statement that the remote should exist, so
                // hand-editing a previously-deleted remote back in works.
                _ = Rclone.getInstance().updateConfig(textContent, intent: .authored)

                NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)
            }

            // If this file lives in a Local Mirror with auto-sync enabled, fire
            // the sync-up in the background. Errors are surfaced via the
            // mirror panel's lastSyncStatus rather than blocking the save UI.
            triggerMirrorAutoSyncIfNeeded(for: url)

            isSaving = false
            // Reload the in-app browser preview if the user has it open —
            // makes the editor feel like a true "live web preview" loop:
            // edit, save (Cmd+S), see your change in the browser instantly.
            #if os(macOS)
            InAppBrowserWindowManager.shared.reloadIfOpen()
            #endif
            // Refresh the git panel so the freshly-modified file shows up
            // in the working-tree status without the user having to hit
            // the manual refresh button. Kicks off a background async
            // refresh against any GitService cached for this repo.
            refreshGitPanelIfApplicable(for: url)
            // NOTE: previously this called cleanup() + dismiss() to close the
            // editor on save. Removed so the user can keep editing and watch
            // the live-preview reload — closing on save was always a UX bug.
        } catch {
            isSaving = false
            // Show error alert
        }
    }

    /// If the saved file is inside a known git repo, kick a background
    /// refresh on its cached GitService so the side panel's status list
    /// updates immediately. Walks the path looking for `.git` once; if
    /// found we ask GitServiceCache for the matching service.
    private func refreshGitPanelIfApplicable(for url: URL) {
        #if !FILE_PROVIDER_EXTENSION
        guard let repo = GitRepository.discover(from: url) else { return }
        Task { @MainActor in
            let svc = GitServiceCache.shared.service(for: repo)
            await svc.refresh()
        }
        #endif
    }

    private func triggerMirrorAutoSyncIfNeeded(for url: URL) {
        #if !FILE_PROVIDER_EXTENSION
        guard let mirror = GitMirrorManager.shared.mirror(for: url),
              mirror.autoSyncOnSave else { return }
        Task.detached {
            do {
                switch mirror.direction {
                case .bisync:
                    try await GitMirrorManager.shared.bisync(mirror, resync: false)
                case .localToRemote:
                    try await GitMirrorManager.shared.pushUp(mirror)
                case .remoteToLocal:
                    // Pull-only mirror: an explicit auto-sync is a no-op for
                    // pushing changes back. Skip silently.
                    return
                }
            } catch {
                // Manager already records lastSyncStatus on failure.
            }
        }
        #endif
    }

    private func saveRemoteFile() {
        guard let tempURL = tempFileURL,
              let remoteName = remoteName,
              let remotePath = remotePath else {
            isSaving = false
            return
        }

        // Create pseudo-URL for draft management
        let pseudoURL = URL.remotePath("/remote/\(remoteName)/\(remotePath)")

        Task {
            // Step 1: Check for conflicts before saving
            if let sessionId = editSessionIdentifier {
                let conflictResult = await FileLockManager.shared.checkForConflict(identifier: sessionId)

                switch conflictResult {
                case .conflict(let original, let current, _):
                    print("⚠️ [Editor] Conflict detected! Original: \(original), Current: \(current)")
                    await MainActor.run {
                        conflictDetails = (original: original, current: current)
                        showingConflictAlert = true
                    }
                    return

                case .noConflict:
                    print("✅ [Editor] No conflict, proceeding with save")

                case .noSession:
                    print("⚠️ [Editor] No edit session found, proceeding without conflict check")

                case .checkFailed(let error, _):
                    print("⚠️ [Editor] Conflict check failed: \(error), proceeding with save")
                }
            }

            // Step 2: Perform the save
            await performRemoteSave(tempURL: tempURL, remoteName: remoteName, remotePath: remotePath, pseudoURL: pseudoURL, releaseLock: true)
        }
    }

    /// Force save without conflict checking (used when user chooses "Overwrite")
    private func forceSaveRemoteFile() {
        guard let tempURL = tempFileURL,
              let remoteName = remoteName,
              let remotePath = remotePath else {
            isSaving = false
            return
        }

        let pseudoURL = URL.remotePath("/remote/\(remoteName)/\(remotePath)")

        Task {
            await performRemoteSave(tempURL: tempURL, remoteName: remoteName, remotePath: remotePath, pseudoURL: pseudoURL, releaseLock: true)
        }
    }

    /// Save as a conflict copy with timestamp in filename
    private func saveAsConflictCopy() {
        guard let tempURL = tempFileURL,
              let remoteName = remoteName,
              let remotePath = remotePath else {
            isSaving = false
            return
        }

        // Generate conflict filename
        let conflictPath = FileLockManager.shared.generateConflictFilename(originalPath: remotePath)
        print("📝 [Editor] Saving as conflict copy: \(conflictPath)")

        let pseudoURL = URL.remotePath("/remote/\(remoteName)/\(conflictPath)")

        Task {
            await performRemoteSave(tempURL: tempURL, remoteName: remoteName, remotePath: conflictPath, pseudoURL: pseudoURL, releaseLock: false)
        }
    }

    /// Perform the actual remote save operation
    private func performRemoteSave(tempURL: URL, remoteName: String, remotePath: String, pseudoURL: URL, releaseLock: Bool) async {
        // One snapshot of the buffer for the whole save.
        let textContent = document.text
        do {
            // Write to temp file
            try textContent.write(to: tempURL, atomically: true, encoding: .utf8)

            // Backup existing file if versioning is enabled
            if SharedData.isVersioningEnabled(for: remoteName) {
                do {
                    let didBackup = try await DirectRcloneInterface.shared.backupBeforeModify(remote: remoteName, path: remotePath)
                    if didBackup {
                        print("📝 saveRemoteFile() - backed up existing file before save")
                    }
                } catch {
                    print("⚠️ saveRemoteFile() - failed to backup file (continuing): \(error.localizedDescription)")
                }
            }

            // Upload via rclone native method
            let fullRemotePath = "\(remoteName):\(remotePath)"
            print("📝 saveRemoteFile() - uploading to: \(fullRemotePath)")
            let progressPath = FileManager.default.temporaryDirectory.appendingPathComponent(".upload_progress_\(UUID().uuidString)").path
            let error = Rclone.getInstance().writeFileNative(sourcePath: tempURL.path, remotePath: fullRemotePath, progressPath: progressPath)
            // Clean up progress file
            try? FileManager.default.removeItem(atPath: progressPath)

            await MainActor.run {
                if error == nil {
                    print("📝 saveRemoteFile() - success")
                    originalContent = textContent
                    document.markSaved()
                    fileLoadedAt = Date()
                    publishBufferSnapshot()
                    if let sessionID {
                        CodeEditorSessionManager.shared.setDirty(sessionID, false)
                    }
                    DraftManager.shared.deleteAllDrafts(for: pseudoURL)
                    availableDrafts = []
                    isSaving = false

                    // Release lock if requested
                    if releaseLock, let rn = self.remoteName, let rp = self.remotePath {
                        Task {
                            await FileLockManager.shared.releaseLock(remote: rn, path: rp)
                        }
                    }

                    // Live-reload the preview (same as local save path).
                    // Editor stays open so the user can keep iterating.
                    #if os(macOS)
                    InAppBrowserWindowManager.shared.reloadIfOpen()
                    #endif
                    // Auto-refresh the editor's git panel so the modified
                    // file appears in the working-tree status without the
                    // user manually clicking Refresh.
                    if let local = self.fileURL {
                        self.refreshGitPanelIfApplicable(for: local)
                    }
                } else {
                    print("📝 saveRemoteFile() - error: \(error!.localizedDescription)")
                    isSaving = false
                }
            }
        } catch {
            await MainActor.run {
                print("📝 saveRemoteFile() - write error: \(error.localizedDescription)")
                isSaving = false
            }
        }
    }

    // MARK: - Draft Operations

    private func autoSaveDraft() {
        guard hasUnsavedChanges, !isDiscardingChanges else { return }

        let draftURL: URL
        if isRemote, let remoteName = remoteName, let remotePath = remotePath {
            draftURL = URL.remotePath("/remote/\(remoteName)/\(remotePath)")
        } else if let url = fileURL {
            draftURL = url
        } else {
            return
        }

        lastSavedDraftURL = DraftManager.shared.saveDraft(content: document.text, for: draftURL)
    }

    private func loadDraft(_ draft: DraftInfo) {
        if let content = DraftManager.shared.loadDraft(at: draft.url) {
            // Keeps undo so the restore itself can be undone; the version bump marks it modified.
            document.replaceAll(with: content, preservingUndo: true)
            publishBufferSnapshot()
            if let sessionID {
                CodeEditorSessionManager.shared.setDirty(sessionID, true)
            }
        }
    }

    // MARK: - Tail Follow

    /// Timer for remote tail follow polling
    @State private var remoteTailTimer: Timer?

    private func toggleTailFollow() {
        // Capture current state before any changes
        let wasEnabled = tailFollow.isEnabled

        if wasEnabled {
            // Stop tail follow
            tailFollow.stop()
            remoteTailTimer?.invalidate()
            remoteTailTimer = nil
        } else {
            // Immediately scroll to bottom when enabling
            scrollToEnd()

            // Start tail follow
            if isRemote, let remoteName = remoteName, let remotePath = remotePath {
                // Remote file - use polling with rclone
                startRemoteTailFollow(remoteName: remoteName, remotePath: remotePath)
            } else if let url = fileURL {
                // Local file - use TailFollowManager
                // Use weak reference to avoid retain issues with SwiftUI view struct
                tailFollow.start(fileURL: url) { [weak tailFollow] newContent in
                    Task { @MainActor in
                        // Only update if tail follow is still enabled
                        guard tailFollow?.isEnabled == true else { return }
                        // Only update if content actually changed (avoid expensive UI updates)
                        guard newContent.utf16.count != self.document.utf16Length || newContent != self.document.text else { return }
                        // Tail follow is reading from source, not user edits: it is the saved state
                        self.document.replaceAll(with: newContent, markSaved: true)
                        self.originalContent = newContent
                        self.scrollToEnd()
                    }
                }
            }
        }
    }

    private func scrollToEnd() {
        // Set cursor to end first, then request scroll
        // Order matters: cursor position must be set before scrollToCursor is read by updateNSView
        // O(log lines) through the document's line index
        cursorPosition = document.position(atOffset: document.utf16Length)
        // Request scroll to cursor - this triggers the actual scroll in updateNSView
        scrollToCursor = true
    }

    private func startRemoteTailFollow(remoteName: String, remotePath: String) {
        tailFollow.isEnabled = true

        // Poll every 2 seconds for remote files (slower than local to reduce API calls)
        remoteTailTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [self] _ in
            Task {
                await fetchRemoteFileForTail(remoteName: remoteName, remotePath: remotePath)
            }
        }
    }

    // MARK: - Lock Renewal

    private func startLockRenewalTimer() {
        // Stop any existing timer
        lockRenewalTimer?.invalidate()

        guard let remoteName = remoteName, let remotePath = remotePath else { return }

        // Renew lock every 30 minutes (locks expire after 1 hour)
        // Capture remoteName and remotePath by value since they're already unwrapped
        lockRenewalTimer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            Task {
                let result = await FileLockManager.shared.renewLock(remote: remoteName, path: remotePath)
                switch result {
                case .success:
                    print("🔄 [Editor] Lock renewed successfully")
                case .failure(let error):
                    print("⚠️ [Editor] Failed to renew lock: \(error.localizedDescription)")
                }
            }
        }
    }

    private func stopLockRenewalTimer() {
        lockRenewalTimer?.invalidate()
        lockRenewalTimer = nil
    }

    private func fetchRemoteFileForTail(remoteName: String, remotePath: String) async {
        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir.appendingPathComponent("tail_\(UUID().uuidString)")

        let fullRemotePath = "\(remoteName):\(remotePath)"

        // Create progress file path (not monitored for tail, just for Go to write to)
        let progressPath = FileManager.default.temporaryDirectory.appendingPathComponent(".download_progress_\(UUID().uuidString)").path
        let error = Rclone.getInstance().readFileNative(remotePath: fullRemotePath, destPath: tempURL.path, progressPath: progressPath)

        if error == nil {
            if let content = try? String(contentsOf: tempURL, encoding: .utf8) {
                await MainActor.run {
                    // Only update if content changed
                    if content.utf16.count != document.utf16Length || content != document.text {
                        // Tail follow is reading from source, not user edits: it is the saved state
                        document.replaceAll(with: content, markSaved: true)
                        originalContent = content
                        scrollToEnd()
                    }
                }
            }
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    // MARK: - Cleanup

    private func cleanup() {
        // Save draft before cleaning up if there are unsaved changes.
        //
        // For tabbed sessions, the session manager already flushes a draft
        // in its `activeSessionID.willSet` and in `close(_:)`, so the common
        // tab-switch / tab-close paths are already covered without writing a
        // duplicate timestamped draft file. The local fallback only runs for
        // standalone (non-tabbed) editor windows.
        if hasUnsavedChanges, sessionID == nil {
            autoSaveDraft()
        }

        tailFollow.stop()
        remoteTailTimer?.invalidate()
        draftAutoSaveTimer?.invalidate()
        draftAutoSaveTimer = nil

        // Stop lock renewal timer
        stopLockRenewalTimer()

        // End edit session and release lock for remote files
        if isRemote, let remoteName = remoteName, let remotePath = remotePath {
            // End the edit session
            if let sessionId = editSessionIdentifier {
                FileLockManager.shared.endEditSession(identifier: sessionId)
            }

            // Release the lock (fire and forget)
            Task {
                await FileLockManager.shared.releaseLock(remote: remoteName, path: remotePath)
                print("🔓 [Editor] Lock released on cleanup")
            }
        }

        // Clean up temp file for remote files
        if let tempURL = tempFileURL {
            try? FileManager.default.removeItem(at: tempURL)
        }

        // Clean up HTML preview temp file (if any)
        if let previewURL = previewTempFileURL {
            try? FileManager.default.removeItem(at: previewURL)
            previewTempFileURL = nil
        }
    }
}

// MARK: - Preview

#Preview("Code Editor") {
    CodeEditorView(fileURL: nil)
}
