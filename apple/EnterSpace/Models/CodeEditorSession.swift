//
//  CodeEditorSession.swift
//  EnterSpace
//
//  Multi-session model for the in-app code editor. v1 wraps the existing
//  CodeEditorView as a single tab; macOS already opens each session in its
//  own NSWindow via WindowGroup(for: CodeEditorTarget.self), so the manager
//  here primarily backs the iOS tabbed multi-session UI and gives a stable
//  identity for follow-up work (per-session git state, dirty indicators,
//  recently-opened list, etc).
//

import Foundation
import SwiftUI
import os.log

#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

private let sessionLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace",
    category: "CodeEditorSession"
)

/// One open editor session. Identity is the (target, openedAt) pair; the same
/// file opened twice produces two distinct sessions because we do not want to
/// silently steal focus from a session the user has unsaved work in.
struct CodeEditorSession: Identifiable, Hashable {
    let id: UUID
    let target: CodeEditorTarget
    let openedAt: Date
    var displayName: String
    /// Mutated by the editor view via the session manager when the document
    /// becomes dirty / clean. Defaults to false.
    var isDirty: Bool
    /// Wall-clock time of the most recent successful auto-draft save for this
    /// tab. The tab strip uses this to flash a "Draft saved" subtitle for a
    /// few seconds after a save fires.
    var lastDraftSavedAt: Date?

    init(id: UUID = UUID(),
         target: CodeEditorTarget,
         openedAt: Date = Date(),
         displayName: String,
         isDirty: Bool = false,
         lastDraftSavedAt: Date? = nil) {
        self.id = id
        self.target = target
        self.openedAt = openedAt
        self.displayName = displayName
        self.isDirty = isDirty
        self.lastDraftSavedAt = lastDraftSavedAt
    }

    static func displayName(for target: CodeEditorTarget) -> String {
        if target.isRemote, let path = target.remotePath {
            return (path as NSString).lastPathComponent
        }
        if let url = target.fileURL {
            return url.lastPathComponent
        }
        return "Untitled"
    }
}

@MainActor
final class CodeEditorSessionManager: ObservableObject {
    static let shared = CodeEditorSessionManager()

    @Published private(set) var sessions: [CodeEditorSession] = []
    @Published var activeSessionID: UUID? {
        willSet {
            // Tab is about to switch — flush a draft for the outgoing tab so
            // the user can come back to their unsaved edits later.
            if let outgoing = activeSessionID, outgoing != newValue {
                autoSaveDirty(sessionID: outgoing)
            }
        }
    }

    /// How long a "Draft saved" subtitle stays visible on a tab.
    private let draftSavedHintDuration: TimeInterval = 3

    private var willTerminateObserver: NSObjectProtocol?
    private var willResignActiveObserver: NSObjectProtocol?

    private init() {
        registerForBackgroundAndQuitNotifications()
    }

    deinit {
        if let willTerminateObserver {
            NotificationCenter.default.removeObserver(willTerminateObserver)
        }
        if let willResignActiveObserver {
            NotificationCenter.default.removeObserver(willResignActiveObserver)
        }
    }

    /// Opens a session for the given target. If a session already exists for
    /// the same target, focus it rather than spawning a duplicate tab.
    /// Reduces the "I keep accidentally opening the same file 5 times" problem
    /// without losing the multi-tab story for genuinely different files.
    @discardableResult
    func open(_ target: CodeEditorTarget) -> CodeEditorSession {
        if let existing = sessions.first(where: { $0.target == target }) {
            activeSessionID = existing.id
            return existing
        }
        let session = CodeEditorSession(
            target: target,
            displayName: CodeEditorSession.displayName(for: target)
        )
        sessions.append(session)
        activeSessionID = session.id
        // Bump the share-scope retain count for any local URL — keeps
        // the security scope alive while a tab for it is open. The
        // retainer is a no-op for non-share URLs, so this is safe to
        // call on every open. Matched by `release(_:)` in close(id:).
        if !target.isRemote, let url = target.fileURL {
            ShareScopeRetainer.shared.retain(url)
            // If the file came from a shared FOLDER (the user picked
            // "Open in Code Editor" on a directory and then chose this
            // file from the in-app browser), also bump the FOLDER's
            // count so its scope outlives the user closing the
            // browser. Releases happen 1-for-1 in close(id:).
            if let ancestor = ShareScopeRetainer.shared.ancestorRetained(for: url.path),
               ancestor.standardizedFileURL.path != url.standardizedFileURL.path {
                ShareScopeRetainer.shared.retain(ancestor)
            }
        }
        return session
    }

    func close(_ id: UUID) {
        // Persist a draft before tearing the session down so the user can pick
        // it up again from the version history if they reopen the file.
        autoSaveDirty(sessionID: id)
        EditorBufferStore.shared.remove(id)

        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let closing = sessions[idx]
        sessions.remove(at: idx)
        if activeSessionID == id {
            activeSessionID = sessions.last?.id
        }
        // Mirror of the retain in `open(_:)` — release the file and
        // any shared-folder ancestor's count so scope drops to zero
        // once the last consumer is gone.
        if !closing.target.isRemote, let url = closing.target.fileURL {
            ShareScopeRetainer.shared.release(url)
            if let ancestor = ShareScopeRetainer.shared.ancestorRetained(for: url.path),
               ancestor.standardizedFileURL.path != url.standardizedFileURL.path {
                ShareScopeRetainer.shared.release(ancestor)
            }
        }
    }

    func setDirty(_ id: UUID, _ dirty: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[idx].isDirty != dirty {
            sessions[idx].isDirty = dirty
        }
    }

    /// Reorder a tab from one slot to another. Used by drag-to-reorder
    /// in the tab strip. Drops the move silently if either index is
    /// out of range or they're equal.
    func move(fromIndex: Int, toIndex: Int) {
        guard fromIndex != toIndex,
              sessions.indices.contains(fromIndex),
              toIndex >= 0, toIndex <= sessions.count else { return }
        let session = sessions.remove(at: fromIndex)
        let clamped = min(toIndex, sessions.count)
        sessions.insert(session, at: clamped)
    }

    // MARK: - Auto draft save

    /// Persists a draft for the given session if the live editor buffer has
    /// unsaved changes. No-op for unknown sessions or clean buffers. Updates
    /// `lastDraftSavedAt` on success so the tab strip can show a hint.
    @discardableResult
    func autoSaveDirty(sessionID: UUID) -> Bool {
        guard let snapshot = EditorBufferStore.shared.snapshot(for: sessionID),
              snapshot.hasUnsavedChanges,
              let url = snapshot.target.draftURL
        else { return false }

        guard DraftManager.shared.saveDraft(content: snapshot.textContent, for: url) != nil else {
            sessionLogger.error("autoSaveDirty failed for session \(LogRedaction.text(sessionID), privacy: .public)")
            return false
        }

        markDraftSaved(sessionID: sessionID)
        sessionLogger.debug("auto-saved draft for \(LogRedaction.name(snapshot.target.draftURL?.lastPathComponent ?? "?"), privacy: .public)")
        return true
    }

    /// Persists drafts for ALL currently dirty sessions. Hook for app
    /// background / quit.
    func autoSaveAllDirty() {
        let dirty = EditorBufferStore.shared.dirtySnapshots()
        guard !dirty.isEmpty else { return }
        sessionLogger.debug("auto-saving \(LogRedaction.text(dirty.count), privacy: .public) dirty editor buffers")
        for snapshot in dirty {
            _ = autoSaveDirty(sessionID: snapshot.sessionID)
        }
    }

    private func markDraftSaved(sessionID: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        let now = Date()
        sessions[idx].lastDraftSavedAt = now

        // Clear the hint after the duration so the tab subtitle goes away on
        // its own. We compare against the timestamp we just wrote so a newer
        // save during the wait window wins.
        let stamped = now
        let durationNanos = UInt64(draftSavedHintDuration) * 1_000_000_000
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: durationNanos)
            await MainActor.run {
                guard let self else { return }
                guard let i = self.sessions.firstIndex(where: { $0.id == sessionID }) else { return }
                if self.sessions[i].lastDraftSavedAt == stamped {
                    self.sessions[i].lastDraftSavedAt = nil
                }
            }
        }
    }

    // MARK: - Notifications

    private func registerForBackgroundAndQuitNotifications() {
        #if canImport(UIKit)
        willResignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.autoSaveAllDirty()
            }
        }
        #endif
        #if canImport(AppKit)
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.autoSaveAllDirty()
            }
        }
        #endif
    }
}

// TODO(keystone-v2): expose a "Recent Files" surface (last N closed sessions)
// so the user can re-open something without re-navigating in the file browser.

// TODO(keystone-v2): persist open sessions across app launches so a crash
// doesn't lose the user's open-tab state.
