//
//  OfflineFilesView.swift
//  Enter Space
//
//  "Offline Files" management UI: every pinned folder with its
//  encrypted-mirror footprint, last-synced time, sync-now / unpin
//  actions, per-pin Wi-Fi-only toggle, a global pause switch, and the
//  total offline footprint.
//
//  Follows the SpotlightSettingsSectionContent pattern: the meat is a
//  section-content view embedded in the Advanced Settings disclosure
//  groups on both platforms, with a standalone wrapper for navigation
//  contexts.
//

import SwiftUI

// MARK: - Section content (embeds in Advanced Settings)

struct OfflineFilesSectionContent: View {
    @ObservedObject private var manager = OfflinePinManager.shared
    @State private var pinPendingRemoval: OfflinePin?
    /// Which pins' filter editors are expanded — owned HERE and keyed by
    /// pin id, so expanding one folder never expands the others. Mirrors
    /// WatchSyncSectionContent.expandedSelections: the ForEach body emits a
    /// row PLUS a conditional Divider, so a single per-row `@State` bool (the
    /// old design) couldn't keep each DisclosureGroup's expansion state
    /// separate and one tap appeared to expand every folder.
    @State private var expandedPins: Set<UUID> = []
    @ObservedObject private var lockdown = RemoteLockdownController.shared

    /// The pins whose names may be shown: not those on locked storage.
    private var openPins: [OfflinePin] {
        _ = lockdown.revision
        guard lockdown.hasLockdownRemotes else { return manager.pins }
        return manager.pins.filter { !lockdown.isLocked($0.remote) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { !manager.globalPauseEnabled },
                set: { manager.globalPauseEnabled = !$0 }
            )) {
                Text("Sync Offline Folders")
            }

            Text("Files and folders you Keep Offline are stored on this device, encrypted, and kept up to date automatically. Turn this off to pause updates without deleting what's already downloaded.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Label("Total Offline Storage", systemImage: "internaldrive")
                Spacer()
                Text(Self.byteString(manager.totalDiskBytes))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }

            Divider()

            // Changes made in Files / the Finder that are waiting to upload.
            OfflineChangesSection()

            if openPins.count < manager.pins.count {
                Label("Offline folders on locked storage are hidden. They keep syncing.", systemImage: "lock")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            if manager.pins.isEmpty {
                Text("Nothing kept offline yet. Use \u{201C}Keep Offline\u{201D} on a file or folder in the file browser to download an encrypted copy.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(openPins, id: \.id) { pin in
                    OfflinePinRow(
                        pin: pin,
                        pinPendingRemoval: $pinPendingRemoval,
                        isExpanded: Binding(
                            get: { expandedPins.contains(pin.id) },
                            set: { isOn in
                                if isOn { expandedPins.insert(pin.id) }
                                else { expandedPins.remove(pin.id) }
                            }))
                        // Pin SwiftUI identity to the pin id. The ForEach body
                        // emits a row PLUS a conditional Divider, so without an
                        // explicit identity on the row SwiftUI can't keep each
                        // DisclosureGroup's expansion state cleanly separated and
                        // one tap appears to expand every folder.
                        .id(pin.id)
                    if pin.id != openPins.last?.id {
                        Divider()
                    }
                }
            }
        }
        .confirmationDialog(
            "Remove offline copy?",
            isPresented: Binding(
                get: { pinPendingRemoval != nil },
                set: { if !$0 { pinPendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove \u{201C}\(pinPendingRemoval?.folderName ?? "")\u{201D}", role: .destructive) {
                if let pin = pinPendingRemoval {
                    manager.unpin(id: pin.id)
                }
                pinPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pinPendingRemoval = nil }
        } message: {
            Text("The encrypted local mirror is deleted and its storage reclaimed. Nothing changes on the remote.")
        }
    }

    static func byteString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Per-pin row

private struct OfflinePinRow: View {
    let pin: OfflinePin
    @Binding var pinPendingRemoval: OfflinePin?
    /// Expansion state for THIS pin's filter editor, owned by the parent and
    /// keyed by pin id (see OfflineFilesSectionContent.expandedPins) so one
    /// pin's disclosure never expands the others.
    @Binding var isExpanded: Bool
    @ObservedObject private var manager = OfflinePinManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundColor(statusColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pin.folderName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(displayLocation)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if manager.syncingPinIds.contains(pin.id) {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(pin.lastSyncStatus.localizedLabel)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 12) {
                Label(OfflineFilesSectionContent.byteString(manager.diskBytesByPin[pin.id] ?? 0),
                      systemImage: "internaldrive")
                Label("\(pin.fileCount) files", systemImage: "doc.on.doc")
                Label(lastSyncedText, systemImage: "clock")
            }
            .font(.caption)
            .foregroundColor(.secondary)

            if manager.syncingPinIds.contains(pin.id),
               let progress = manager.syncProgressByPin[pin.id], progress.total > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.linear)
                    Text("Downloading \(min(progress.completed + 1, progress.total)) of \(progress.total) files…")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
            }

            if pin.lastSyncStatus == .failed, let error = pin.lastErrorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .lineLimit(2)
            }

            // Media-kind SYNC FILTERS: what this pin mirrors. Toggling a
            // kind off prunes its already-downloaded files on the next
            // pass (which the change triggers immediately).
            DisclosureGroup(isExpanded: $isExpanded) {
                OfflinePinFilterEditor(pin: pin)
                    .padding(.top, 4)
            } label: {
                Label(filterSummary, systemImage: "line.3.horizontal.decrease.circle")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            // One line where it fits (iPad, Mac); on iPhone the switch gets a
            // line of its own. Squeezed onto one line, the three buttons broke
            // their titles into a column of single letters.
            ViewThatFits(in: .horizontal) {
                HStack {
                    wifiOnlyToggle
                    Spacer()
                    pinButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    wifiOnlyToggle
                    HStack {
                        pinButtons
                        Spacer(minLength: 0)
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
    }

    private var wifiOnlyToggle: some View {
        Toggle(isOn: Binding(
            get: { pin.wifiOnly },
            set: { manager.setWifiOnly($0, forPin: pin.id) }
        )) {
            Text("Wi-Fi Only")
                .font(.caption)
        }
        #if os(iOS)
        .toggleStyle(.switch)
        #endif
        .controlSize(.mini)
        .fixedSize()
    }

    /// Open, Sync Now, Unpin. Titles never wrap: each button keeps its width.
    @ViewBuilder
    private var pinButtons: some View {
        // Jump straight to the pinned content in the file browser — the way
        // in when there's no connection to walk down from the remote root. A
        // single-file pin opens its folder.
        Button {
            SpotlightIndexManager.navigate(
                toRemote: pin.remote,
                folder: manager.browsableFolder(for: pin))
        } label: {
            Label("Open", systemImage: "folder")
                .font(.caption)
                .lineLimit(1)
                .fixedSize()
        }

        Button {
            Task { await manager.syncNow(pinId: pin.id, manual: true) }
        } label: {
            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .lineLimit(1)
                .fixedSize()
        }
        .disabled(manager.syncingPinIds.contains(pin.id) || manager.globalPauseEnabled)

        Button(role: .destructive) {
            pinPendingRemoval = pin
        } label: {
            Label("Unpin", systemImage: "pin.slash")
                .font(.caption)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// "Photos, Videos, Audio, Documents" / "Photos, Videos" rollup.
    private var filterSummary: String {
        guard !pin.syncsAllMediaKinds else { return "All file types" }
        var kinds: [String] = []
        if pin.syncPhotos { kinds.append("Photos") }
        if pin.syncVideos { kinds.append("Videos") }
        if pin.syncAudio { kinds.append("Audio") }
        if pin.syncDocuments { kinds.append("Documents") }
        return kinds.isEmpty ? "Nothing selected" : kinds.joined(separator: ", ")
    }

    private var displayLocation: String {
        let remoteName = DeviceIdentifier.shared.removePrefix(from: pin.remote) ?? pin.remote
        return pin.path.isEmpty ? "\(remoteName):" : "\(remoteName):\(pin.path)"
    }

    private var statusColor: Color {
        switch pin.lastSyncStatus {
        case .upToDate: return .green
        case .failed: return .red
        case .syncing: return .blue
        case .skippedNetwork, .paused: return .orange
        case .never: return .secondary
        }
    }

    private var lastSyncedText: String {
        guard let date = pin.lastSyncedDate else { return "Never synced" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Filter editor

/// Edits one pin's media-kind sync filters; every change persists
/// immediately and re-runs the pin's sync (excluded kinds are pruned
/// from the mirror, newly included ones download).
private struct OfflinePinFilterEditor: View {
    let pin: OfflinePin
    @ObservedObject private var manager = OfflinePinManager.shared

    @State private var pendingDisable: PendingPinToggle?
    private struct PendingPinToggle: Identifiable {
        let id = UUID()
        let keyPath: WritableKeyPath<OfflinePin, Bool>
        let label: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            confirmingMediaToggle("Photos", \.syncPhotos)
            confirmingMediaToggle("Videos", \.syncVideos)
            confirmingMediaToggle("Audio", \.syncAudio)
            confirmingMediaToggle("Documents & Other Files", \.syncDocuments)

            Text("Changes apply immediately: excluded file types are removed from the offline copy, newly included ones download.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .alert(item: $pendingDisable) { pending in
            Alert(
                title: Text("Turn off \(pending.label)?"),
                message: Text("\(pending.label) already downloaded for offline use will be deleted from this device, and turning it back on later re-downloads them."),
                primaryButton: .destructive(Text("Turn Off")) {
                    var updated = current
                    updated[keyPath: pending.keyPath] = false
                    applyFilters(updated)
                },
                secondaryButton: .cancel()
            )
        }
    }

    /// Media toggle that confirms before turning a kind OFF (which deletes that
    /// kind from the local mirror — a costly, destructive resync). Turning a
    /// kind back on applies immediately.
    @ViewBuilder
    private func confirmingMediaToggle(_ title: String, _ keyPath: WritableKeyPath<OfflinePin, Bool>) -> some View {
        mediaToggle(title, Binding(
            get: { current[keyPath: keyPath] },
            set: { newValue in
                if newValue {
                    var updated = current
                    updated[keyPath: keyPath] = true
                    applyFilters(updated)
                } else {
                    pendingDisable = PendingPinToggle(keyPath: keyPath, label: title)
                }
            }))
    }

    private func applyFilters(_ updated: OfflinePin) {
        manager.setMediaFilters(
            photos: updated.syncPhotos, videos: updated.syncVideos,
            audio: updated.syncAudio, documents: updated.syncDocuments, forPin: pin.id)
    }

    /// One media-kind row. Laid out as an explicit label-left / switch-right
    /// HStack with a guaranteed minimum row height so the switches can't
    /// collide vertically — the bare `Toggle(_:isOn:).toggleStyle(.switch)`
    /// inside a plain VStack (no Form/List row) gave the control no row
    /// metrics, so adjacent green switches stacked on top of one another.
    @ViewBuilder
    private func mediaToggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Text(title)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .toggleStyle(.switch)
        #endif
        .frame(minHeight: 32)
    }

    /// Current model value (the manager array is the live source of truth).
    private var current: OfflinePin {
        manager.pins.first(where: { $0.id == pin.id }) ?? pin
    }

    private func binding(_ keyPath: WritableKeyPath<OfflinePin, Bool>) -> Binding<Bool> {
        Binding(
            get: { current[keyPath: keyPath] },
            set: { newValue in
                var updated = current
                updated[keyPath: keyPath] = newValue
                manager.setMediaFilters(
                    photos: updated.syncPhotos,
                    videos: updated.syncVideos,
                    audio: updated.syncAudio,
                    documents: updated.syncDocuments,
                    forPin: pin.id
                )
            }
        )
    }
}

// MARK: - Standalone screen

struct OfflineFilesView: View {
    var body: some View {
        ScrollView {
            OfflineFilesSectionContent()
                .padding()
        }
        .navigationTitle("Offline Files")
    }
}
