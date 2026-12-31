//
//  WatchSyncView.swift
//  Enter Space
//
//  "Apple Watch" settings section: which folders sync to the watch,
//  what's published (item count + encrypted footprint), sync-now and
//  remove actions. Follows the OfflineFilesSectionContent pattern —
//  section content embedded in the Advanced Settings disclosure groups,
//  plus a standalone wrapper for navigation contexts.
//

import SwiftUI

// macOS cannot sync content to an Apple Watch — every Sync-to-Watch
// surface is iOS-only (user policy; macOS/tvOS show no watch UI).
#if os(iOS)

// MARK: - Section content (embeds in Advanced Settings)

struct WatchSyncSectionContent: View {
    @ObservedObject private var manager = WatchSyncManager.shared
    @State private var selectionPendingRemoval: WatchSyncSelection?
    /// Which folders' filter editors are expanded — owned HERE and keyed by
    /// selection id, so expanding one folder never expands the others.
    @State private var expandedSelections: Set<UUID> = []
    /// Gate the destructive "Re-send everything" troubleshooting action behind a
    /// confirmation so an accidental tap can't kick off a full library resend.
    @State private var showResendConfirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Folders you mark \u{201C}Sync to Watch\u{201D} get watch-sized, encrypted copies delivered through your private iCloud, so they play on your watch even with your phone off. Each folder's filters choose what to include.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Label("On Your Watch", systemImage: "applewatch")
                Spacer()
                Text("\(manager.publishedItemCount) items · \(OfflineFilesSectionContent.byteString(manager.publishedEncryptedBytes))")
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            // Stable anchor proving the watch-sync area actually opened
            // (Bug A live-verification target).
            .accessibilityIdentifier("watchSync.publishedRow")

            // Live progress while a sync runs (determinate bar when the plan is
            // known, a spinner while preparing).
            if manager.isSyncing {
                VStack(alignment: .leading, spacing: 4) {
                    if let progress = manager.syncProgress, progress.total > 0 {
                        ProgressView(value: progress.fraction)
                            .progressViewStyle(.linear)
                        Text("Syncing \(min(progress.completed + 1, progress.total)) of \(progress.total)…")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Preparing…").font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }

            if let error = manager.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // ONE button does the whole job: run a sync pass for anything that
            // changed AND deliver anything the watch is still missing over the
            // local link. (The old screen split this into Sync Now / Push to
            // Watch / Force Re-send — confusing; the rare full re-send now lives
            // under Troubleshooting below.)
            Button {
                Task {
                    await manager.syncNow(trigger: "manual")
                    manager.pushToWatchNow()
                }
            } label: {
                Label("Sync to Watch", systemImage: "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manager.isSyncing)
            .accessibilityIdentifier("watchSync.syncNowButton")

            Divider()

            if manager.selections.isEmpty {
                Text("No folders are synced yet. Use \u{201C}Sync to Watch\u{201D} in a folder's context menu in the file browser (next to Keep Offline). The folder is pinned for offline use automatically — the encrypted offline mirror is what feeds the watch.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(manager.selections, id: \.id) { selection in
                    WatchSyncSelectionRow(
                        selection: selection,
                        pendingRemoval: $selectionPendingRemoval,
                        isExpanded: Binding(
                            get: { expandedSelections.contains(selection.id) },
                            set: { isOn in
                                if isOn { expandedSelections.insert(selection.id) }
                                else { expandedSelections.remove(selection.id) }
                            }))
                        // Pin SwiftUI identity to the selection id. The ForEach
                        // body emits a row PLUS a conditional Divider, so without
                        // an explicit identity on the row SwiftUI can't keep each
                        // DisclosureGroup's expansion state cleanly separated and
                        // one tap appears to expand every folder.
                        .id(selection.id)
                    if selection.id != manager.selections.last?.id {
                        Divider()
                    }
                }
            }

            // Advanced bits live OUT of the way: a full re-send (only needed
            // after reinstalling the watch app) and the technical sync
            // diagnostic, both collapsed by default so the everyday screen stays
            // simple.
            DisclosureGroup("Troubleshooting") {
                VStack(alignment: .leading, spacing: 8) {
                    Button(role: .destructive) {
                        showResendConfirm = true
                    } label: {
                        Label("Re-send everything", systemImage: "arrow.clockwise.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .disabled(manager.publishedItemCount == 0)
                    .accessibilityIdentifier("watchSync.forceResendButton")
                    .confirmationDialog(
                        "Re-send your whole watch library?",
                        isPresented: $showResendConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Re-send Everything", role: .destructive) {
                            manager.forceResendAllToWatch()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This re-uploads every synced item to the watch and can take several minutes. Only needed after reinstalling the watch app.")
                    }

                    Text("Re-sends your whole watch library — use only after reinstalling the watch app. \(manager.outstandingTransferCount) transfer(s) queued.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let diag = manager.diagnostic {
                        WatchSyncDiagnosticView(diagnostic: diag, liveLinkStatus: manager.watchLinkStatus)
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption)
        }
        .confirmationDialog(
            "Remove from watch?",
            isPresented: Binding(
                get: { selectionPendingRemoval != nil },
                set: { if !$0 { selectionPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove \u{201C}\(selectionPendingRemoval?.displayName ?? "")\u{201D}", role: .destructive) {
                if let selection = selectionPendingRemoval {
                    manager.removeSelection(id: selection.id)
                }
                selectionPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { selectionPendingRemoval = nil }
        } message: {
            Text("The folder's media is removed from your watch and from its iCloud staging copies. The Keep Offline pin on this device is not affected.")
        }
    }
}

// MARK: - Per-selection row

private struct WatchSyncSelectionRow: View {
    let selection: WatchSyncSelection
    @Binding var pendingRemoval: WatchSyncSelection?
    @Binding var isExpanded: Bool
    @ObservedObject private var manager = WatchSyncManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "applewatch")
                    .foregroundColor(selection.lastErrorMessage == nil ? .green : .red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(selection.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(displayLocation)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(role: .destructive) {
                    pendingRemoval = selection
                } label: {
                    Label("Remove", systemImage: "applewatch.slash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
            }

            HStack(spacing: 12) {
                Label("\(liveItemCount) items", systemImage: "photo.on.rectangle")
                Label(OfflineFilesSectionContent.byteString(liveEncryptedBytes), systemImage: "internaldrive")
                Label(lastSyncedText, systemImage: "clock")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .monospacedDigit()

            if let error = selection.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }

            // Per-selection SYNC FILTERS: what goes to the watch.
            DisclosureGroup(isExpanded: $isExpanded) {
                WatchSyncFilterEditor(selection: selection)
                    .padding(.top, 4)
            } label: {
                Label(filterSummary, systemImage: "line.3.horizontal.decrease.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    /// "Photos · Videos · ≤50 MB · This folder only · High" style rollup.
    private var filterSummary: String {
        var parts: [String] = []
        var kinds: [String] = []
        if selection.syncPhotos { kinds.append("Photos") }
        if selection.syncVideos { kinds.append("Videos") }
        if selection.syncAudio { kinds.append("Audio") }
        parts.append(kinds.isEmpty ? "Nothing selected" : kinds.joined(separator: ", "))
        if let cap = selection.maxSourceBytes {
            parts.append("≤ " + OfflineFilesSectionContent.byteString(cap))
        }
        if !selection.includeSubfolders { parts.append("This folder only") }
        if selection.includeSubfolders && selection.browseMode == .structured {
            parts.append("Folders")
        }
        if selection.quality != .balanced { parts.append(selection.quality.displayName) }
        return parts.joined(separator: " · ")
    }

    private var displayLocation: String {
        let remoteName = DeviceIdentifier.shared.removePrefix(from: selection.remote) ?? selection.remote
        return selection.path.isEmpty ? "\(remoteName):" : "\(remoteName):\(selection.path)"
    }

    /// The live per-pass rollup for THIS selection, if a sync is in flight and
    /// has published at least one item for it. nil otherwise (rows then show
    /// the persisted end-of-pass values).
    private var liveRollup: WatchSyncManager.LiveSelectionRollup? {
        manager.liveSelectionRollups[selection.id]
    }

    /// Item count shown in the row — the live running count while a sync is
    /// publishing items for this folder, otherwise the persisted final count.
    private var liveItemCount: Int {
        liveRollup?.items ?? selection.itemCount
    }

    /// Encrypted footprint shown in the row — live during a sync, persisted
    /// final value otherwise.
    private var liveEncryptedBytes: Int64 {
        liveRollup?.bytes ?? selection.encryptedBytes
    }

    private var lastSyncedText: String {
        // While this folder is actively receiving items, show its live
        // last-updated time so the "sync time" column climbs during the pass
        // instead of staying pinned to the previous pass's timestamp.
        let date = liveRollup?.lastUpdated ?? selection.lastSyncedDate
        guard let date else { return "Never synced" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Filter editor

/// Edits one selection's sync filters; every change persists immediately
/// and re-runs the sync pass (excluded items leave the watch, newly
/// included items upload).
private struct WatchSyncFilterEditor: View {
    let selection: WatchSyncSelection
    @ObservedObject private var manager = WatchSyncManager.shared

    /// nil = no cap. Offered steps cover the practical range.
    private static let sizeCaps: [Int64?] = [
        nil, 10_000_000, 50_000_000, 100_000_000, 500_000_000, 1_000_000_000,
    ]

    /// A media type pending an OFF confirmation (turning it off removes that
    /// type from the watch on the next sync — costly, so we confirm first).
    @State private var pendingDisable: PendingMediaToggle?
    private struct PendingMediaToggle: Identifiable {
        let id = UUID()
        let keyPath: WritableKeyPath<WatchSyncSelection, Bool>
        let label: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            confirmingMediaToggle("Photos", \.syncPhotos)
            confirmingMediaToggle("Videos", \.syncVideos)
            confirmingMediaToggle("Audio", \.syncAudio)

            // .menu so ONLY the trailing value is the tap target — without an
            // explicit style this picker became a full-row control and tapping
            // blank space in the section triggered it.
            Picker("Skip files larger than", selection: sizeCapBinding) {
                ForEach(Array(Self.sizeCaps.enumerated()), id: \.offset) { _, cap in
                    Text(cap.map { OfflineFilesSectionContent.byteString($0) } ?? "No limit")
                        .tag(cap ?? Int64(-1))
                }
            }
            .pickerStyle(.menu)

            mediaToggle("Include subfolders", binding(\.includeSubfolders))

            // Flat vs structured folder browsing — only meaningful with
            // recursion on (a single-level selection has no tree to preserve).
            if current.includeSubfolders {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Watch browsing", selection: browseModeBinding) {
                        ForEach(WatchFolderBrowseMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("watchSync.browseModePicker")
                    Text(current.browseMode == .structured
                         ? "The watch shows a navigable folder hierarchy under this folder."
                         : "The watch shows every synced item in one flat list/grid.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Picker("Quality", selection: qualityBinding) {
                ForEach(WatchSyncQuality.allCases) { tier in
                    Text(tier.displayName).tag(tier)
                }
            }
            .pickerStyle(.segmented)

            Text("Changes apply on the next sync: excluded items are removed from the watch, newly included ones upload.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .alert(item: $pendingDisable) { pending in
            Alert(
                title: Text("Turn off \(pending.label)?"),
                message: Text("\(pending.label) already on the watch will be removed on the next sync, and turning it back on later re-uploads them. This can take a while."),
                primaryButton: .destructive(Text("Turn Off")) {
                    var updated = current
                    updated[keyPath: pending.keyPath] = false
                    manager.updateSelection(updated)
                },
                secondaryButton: .cancel()
            )
        }
    }

    /// A media-type toggle that CONFIRMS before turning off (removing that type
    /// from the watch forces a costly resync). Turning a type back on applies
    /// immediately. The visual switch only flips after the user confirms.
    @ViewBuilder
    private func confirmingMediaToggle(_ title: String, _ keyPath: WritableKeyPath<WatchSyncSelection, Bool>) -> some View {
        mediaToggle(title, Binding(
            get: { current[keyPath: keyPath] },
            set: { newValue in
                if newValue {
                    var updated = current
                    updated[keyPath: keyPath] = true
                    manager.updateSelection(updated)
                } else {
                    pendingDisable = PendingMediaToggle(keyPath: keyPath, label: title)
                }
            }))
    }

    /// One toggle row with explicit row metrics so the green switches can't
    /// collide vertically (see OfflineFilesView.mediaToggle).
    @ViewBuilder
    private func mediaToggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .frame(minHeight: 32)
    }

    /// Current model value (manager array is the live source of truth).
    private var current: WatchSyncSelection {
        manager.selections.first(where: { $0.id == selection.id }) ?? selection
    }

    private func binding(_ keyPath: WritableKeyPath<WatchSyncSelection, Bool>) -> Binding<Bool> {
        Binding(
            get: { current[keyPath: keyPath] },
            set: { newValue in
                var updated = current
                updated[keyPath: keyPath] = newValue
                manager.updateSelection(updated)
            }
        )
    }

    private var sizeCapBinding: Binding<Int64> {
        Binding(
            get: { current.maxSourceBytes ?? -1 },
            set: { newValue in
                var updated = current
                updated.maxSourceBytes = newValue < 0 ? nil : newValue
                manager.updateSelection(updated)
            }
        )
    }

    private var qualityBinding: Binding<WatchSyncQuality> {
        Binding(
            get: { current.quality },
            set: { newValue in
                var updated = current
                updated.quality = newValue
                manager.updateSelection(updated)
            }
        )
    }

    private var browseModeBinding: Binding<WatchFolderBrowseMode> {
        Binding(
            get: { current.browseMode },
            set: { newValue in
                var updated = current
                updated.browseMode = newValue
                manager.updateSelection(updated)
            }
        )
    }
}

// MARK: - Visible diagnostic

/// Shows WHY the last "Sync to Watch" pass did or didn't publish, on-screen
/// (no console needed). Tapping expands the technical breakdown: source file
/// count, transport mode, WCSession state, and the per-pass tallies.
private struct WatchSyncDiagnosticView: View {
    let diagnostic: WatchSyncManager.WatchSyncDiagnostic
    /// LIVE WCSession link status, preferred over the pass-time snapshot so the
    /// "Apple Watch link" line tracks the watch app being installed/reachable
    /// without waiting for the next pass (FIX 2b).
    let liveLinkStatus: String?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: diagnostic.isHealthy ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundColor(diagnostic.isHealthy ? .green : .orange)
                Text(diagnostic.headline)
                    .font(.caption2)
                    .foregroundColor(diagnostic.isHealthy ? .secondary : .orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 2) {
                    detail("Media source files", "\(diagnostic.sourceFileCount) of \(diagnostic.mirroredEntryCount) offline file(s)")
                    detail("Uploaded / unchanged / failed", "\(diagnostic.uploaded) / \(diagnostic.unchanged) / \(diagnostic.failed)")
                    detail("Transport", diagnostic.uplinkMode)
                    detail("Apple Watch link", liveLinkStatus ?? diagnostic.wcState)
                    if let err = diagnostic.firstError {
                        detail("First error", err)
                    }
                    detail("Last pass", "\(relative(diagnostic.date)) · \(diagnostic.trigger)")
                }
                .padding(.top, 2)
            } label: {
                Text("Sync details")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption2)
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func relative(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Standalone screen

struct WatchSyncSettingsView: View {
    var body: some View {
        planContent.requiresPlan(.watch)
    }

    @ViewBuilder
    private var planContent: some View {
        ScrollView {
            WatchSyncSectionContent()
                .padding()
        }
        .navigationTitle("Apple Watch")
    }
}
#endif // os(iOS)
