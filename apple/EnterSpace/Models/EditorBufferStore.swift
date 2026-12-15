//
//  EditorBufferStore.swift
//  EnterSpace
//
//  Live buffer mirror for open editor sessions. Each CodeEditorView pushes its
//  current text/state here on every change so the session manager can persist a
//  draft on tab switch / close / app background without needing a back-channel
//  into the SwiftUI view's @State.
//
//  This is the "small ObservableObject" pattern recommended in the
//  feature/v5-editor-drafts task: one instance per session id, no SwiftUI
//  re-renders triggered for the editor itself (the buffer is mutated in place
//  and not @Published — only the manager publishes the per-session "draft
//  saved" hint).
//

import Foundation
import Keystone
import os.log

private let bufferLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace",
    category: "EditorBuffer"
)

/// Snapshot of an editor's current state, captured fresh from the view.
///
/// The text is read on demand: an editor-backed snapshot reads straight from its
/// `KeystoneDocument`, so a keystroke updates this with no copy, and the buffer is
/// only materialised when a draft is written.
struct EditorBufferSnapshot {
    let sessionID: UUID
    let target: CodeEditorTarget
    /// Current text in the editor (live). O(n) for a document-backed snapshot.
    @MainActor var textContent: String { textProvider() }
    /// UTF-16 length of the current text, for memory accounting without copying.
    private(set) var textLength: Int
    /// Disk/baseline content the editor was loaded from.
    var originalContent: String
    /// True iff the editor has edits since load or save.
    var hasUnsavedChanges: Bool
    /// When the file was loaded into the editor (used to compare against on-disk
    /// mod time when deciding whether silent draft restore is safe).
    let loadedAt: Date

    private var textProvider: @MainActor () -> String

    init(sessionID: UUID, target: CodeEditorTarget, textContent: String, originalContent: String, hasUnsavedChanges: Bool, loadedAt: Date) {
        self.sessionID = sessionID
        self.target = target
        self.textProvider = { textContent }
        self.textLength = textContent.utf16.count
        self.originalContent = originalContent
        self.hasUnsavedChanges = hasUnsavedChanges
        self.loadedAt = loadedAt
    }

    /// A snapshot that reads the live editor document instead of holding a copy.
    @MainActor
    init(sessionID: UUID, target: CodeEditorTarget, document: KeystoneDocument, originalContent: String, loadedAt: Date) {
        self.sessionID = sessionID
        self.target = target
        self.textProvider = { document.text }
        self.textLength = document.utf16Length
        self.originalContent = originalContent
        self.hasUnsavedChanges = document.isModified
        self.loadedAt = loadedAt
    }

    mutating func setText(_ text: String) {
        textProvider = { text }
        textLength = text.utf16.count
    }

    /// Per-keystroke refresh for a document-backed snapshot: O(1), no text copy.
    @MainActor
    mutating func refresh(from document: KeystoneDocument) {
        textLength = document.utf16Length
        hasUnsavedChanges = document.isModified
    }
}

/// Tracks live buffers for active editor sessions. Read by
/// `CodeEditorSessionManager` when it needs to persist a draft for a tab the
/// user is leaving.
///
/// Memory model: snapshots accumulate in `snapshots` until total
/// (textContent + originalContent) byte usage exceeds `memoryBudgetBytes`.
/// At that point the LRU clean (no unsaved changes) snapshot is evicted
/// from memory; its content can be re-read from the source file when the
/// user actually opens that tab again. Dirty snapshots are preserved
/// because losing them would lose user edits — the SessionManager
/// auto-save (every 30s) is the disk-backed safety net for those.
///
/// This bounds the editor's resident memory regardless of how many tabs
/// the user has open. Previously, 50 tabs × 10 MB files = 500 MB pinned
/// even when only one tab was visible.
@MainActor
final class EditorBufferStore {
    static let shared = EditorBufferStore()

    private var snapshots: [UUID: EditorBufferSnapshot] = [:]
    /// Per-session last-access timestamp. Used to pick the eviction
    /// victim when memory budget is exceeded.
    private var lastAccessed: [UUID: Date] = [:]

    /// 50 MB ceiling on the in-memory total of textContent + originalContent
    /// across all open editor sessions. The number is conservative — we'd
    /// rather pay a tab-reload on the rare 50-tabs-of-10-MB user than risk
    /// OOM on iOS.
    private let memoryBudgetBytes: Int = 50 * 1024 * 1024

    private init() {}

    /// Called by CodeEditorView whenever its state changes.
    func update(_ snapshot: EditorBufferSnapshot) {
        snapshots[snapshot.sessionID] = snapshot
        lastAccessed[snapshot.sessionID] = Date()
        evictIfOverBudget()
    }

    /// Update only the text content for an existing snapshot. Cheaper than
    /// rebuilding the whole snapshot on every keystroke.
    func updateText(_ sessionID: UUID, textContent: String, hasUnsavedChanges: Bool) {
        guard var existing = snapshots[sessionID] else { return }
        existing.setText(textContent)
        existing.hasUnsavedChanges = hasUnsavedChanges
        snapshots[sessionID] = existing
        lastAccessed[sessionID] = Date()
        evictIfOverBudget()
    }

    /// Per-keystroke update for a document-backed snapshot. Nothing is copied.
    func refresh(_ sessionID: UUID, from document: KeystoneDocument) {
        guard var existing = snapshots[sessionID] else { return }
        existing.refresh(from: document)
        snapshots[sessionID] = existing
        lastAccessed[sessionID] = Date()
        evictIfOverBudget()
    }

    func snapshot(for sessionID: UUID) -> EditorBufferSnapshot? {
        if snapshots[sessionID] != nil {
            lastAccessed[sessionID] = Date()
        }
        return snapshots[sessionID]
    }

    func remove(_ sessionID: UUID) {
        snapshots.removeValue(forKey: sessionID)
        lastAccessed.removeValue(forKey: sessionID)
    }

    /// All snapshots that currently report unsaved changes.
    func dirtySnapshots() -> [EditorBufferSnapshot] {
        snapshots.values.filter { $0.hasUnsavedChanges }
    }

    // MARK: - Memory pressure

    private func currentMemoryUsage() -> Int {
        var total = 0
        for s in snapshots.values {
            total += s.textLength + s.originalContent.utf8.count
        }
        return total
    }

    /// Drop LRU snapshots until we're back under the memory budget.
    ///
    /// Eviction order:
    ///   1. Clean (no unsaved changes) tabs first — least costly to evict
    ///      since the source file on disk has the same content.
    ///   2. If still over budget, dirty tabs — but we FORCE a draft write
    ///      to disk first via DraftManager so the user's edits are
    ///      persisted. Without this we'd lose up to 30 seconds of edits
    ///      between auto-save ticks. With it, memory is bounded even on
    ///      a "100 dirty tabs" workload — the in-memory text gets replaced
    ///      by an encrypted on-disk draft, recoverable on next open.
    private func evictIfOverBudget() {
        var total = currentMemoryUsage()
        guard total > memoryBudgetBytes else { return }

        // Helper to actually drop a snapshot.
        func drop(id: UUID) {
            if let evicted = snapshots.removeValue(forKey: id) {
                total -= evicted.textLength + evicted.originalContent.utf8.count
                lastAccessed.removeValue(forKey: id)
                bufferLogger.debug("Evicted editor buffer \(LogRedaction.text(id), privacy: .public) under memory pressure")
            }
        }

        // Pass 1: clean tabs in LRU order.
        let cleanCandidates = snapshots
            .filter { !$0.value.hasUnsavedChanges }
            .map { (id: $0.key, lastAccess: lastAccessed[$0.key] ?? .distantPast) }
            .sorted { $0.lastAccess < $1.lastAccess }

        for cand in cleanCandidates where total > memoryBudgetBytes {
            drop(id: cand.id)
        }
        guard total > memoryBudgetBytes else { return }

        // Pass 2: dirty tabs — but write a draft first so we don't lose
        // user edits. LRU order, oldest first.
        let dirtyCandidates = snapshots
            .filter { $0.value.hasUnsavedChanges }
            .map { (id: $0.key, lastAccess: lastAccessed[$0.key] ?? .distantPast) }
            .sorted { $0.lastAccess < $1.lastAccess }

        for cand in dirtyCandidates where total > memoryBudgetBytes {
            guard let snap = snapshots[cand.id], let url = snap.target.draftURL else {
                drop(id: cand.id)
                continue
            }
            // Best-effort encrypted draft save. If it fails (e.g. password
            // not yet available), keep the snapshot in memory rather than
            // dropping unsaved work — we'll try again next time.
            if DraftManager.shared.saveDraft(content: snap.textContent, for: url) != nil {
                drop(id: cand.id)
            } else {
                bufferLogger.error("Could not save draft for \(LogRedaction.text(cand.id), privacy: .public); keeping in memory to avoid edit loss")
            }
        }
    }
}

extension CodeEditorTarget {
    /// Stable URL key used by DraftManager. Mirrors the pseudo-URL convention
    /// that CodeEditorView uses for remote files so the same draft surface is
    /// queried from both the view and the session manager.
    var draftURL: URL? {
        if isRemote, let remoteName, let remotePath {
            return URL.remotePath("/remote/\(remoteName)/\(remotePath)")
        }
        return fileURL
    }
}
