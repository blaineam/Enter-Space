//
//  WatchSyncDiagnosticView.swift
//  EnterSpaceWatch
//
//  VISIBLE on-device diagnostics (PRIORITY 1). The watch sim cannot validate
//  device-to-device WCSession transfer or real playback, so these surfaces let
//  the user tell us EXACTLY what's failing for a given item:
//
//    - WatchSyncStatusLine — a one-line "Sync status" shown on the library and
//      player: WCSession readiness + pending / received transfer counts.
//    - WatchItemDiagnosticView — per-item detail for the selected/tapped item:
//      Downloaded (yes/no), Transport (WCSession / iCloud / none), bytes on
//      disk, Decrypt/Play error string.
//
//  Everything here is read-only display of state the coordinator/store already
//  publish; no logic lives here.
//

import SwiftUI

/// PLAIN-LANGUAGE one-line sync status for the EVERYDAY UI (PRIORITY 5):
/// "Synced" / "Sending to Watch…" / "Waiting for iPhone". NO WCSession
/// jargon — the raw technical summary lives in the diagnostic only. The line
/// hides itself entirely in steady state with nothing to report.
/// Persistent OVERALL sync progress bar — how many synced media items are on
/// this watch vs the total the iPhone queued. Updates live during a sync and,
/// because it reads the cached library, still shows where the last sync got to
/// whenever the user reopens the app. Shown in the watch home list.
struct WatchSyncProgressBar: View {
    let progress: WatchSyncProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: progress.isComplete ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                    .font(.system(size: 9))
                    .foregroundStyle(progress.isComplete ? .green : .secondary)
                Text(progress.isComplete ? "Synced" : "Syncing media…")
                    .font(.system(size: 10))
                Spacer(minLength: 2)
                Text("\(progress.done)/\(progress.total)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: progress.fraction)
                .tint(progress.isComplete ? .green : .accentColor)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("sync-progress-bar")
        .accessibilityLabel(progress.isComplete
            ? "Media sync complete, \(progress.total) items"
            : "Syncing media, \(progress.done) of \(progress.total) items")
    }
}

struct WatchSyncStatusLine: View {
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    var body: some View {
        Group {
            if let status = coordinator.friendlyStatus {
                HStack(spacing: 4) {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .font(.system(size: 9))
                    Text(status)
                        .font(.system(size: 10))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("sync-status-line")
            }
        }
        .onAppear { coordinator.refreshWCDiagnostics() }
    }
}

/// Per-item diagnostic. Pushed from the player's "Diagnostics" toolbar button so
/// the user can read, for the item they tapped, why it won't open/play.
struct WatchItemDiagnosticView: View {
    let entry: WatchManifestEntry

    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    private var downloaded: Bool { store.isDownloaded(id: entry.id) }
    private var bytesOnDisk: Int64 { store.downloadedBytes[entry.id] ?? 0 }
    private var transport: String { coordinator.lastTransport[entry.id] ?? "none" }
    private var itemError: String? { coordinator.lastError[entry.id] }

    var body: some View {
        List {
            Section("Item") {
                row("Name", entry.name)
                row("Kind", entry.kind.diagnosticLabel)
                row("Hidden", entry.hidden ? "yes" : "no")
            }

            Section("Delivery") {
                statusRow("Downloaded", downloaded ? "Yes" : "No", ok: downloaded)
                row("Transport", transport)
                row("Bytes on disk", WatchByteFormat.string(bytesOnDisk))
                if coordinator.downloading.contains(entry.id) {
                    row("State", "downloading…")
                }
            }

            Section("Decode / Play") {
                if let itemError {
                    statusRow("Error", itemError, ok: false)
                } else if downloaded {
                    statusRow("Status", "no error recorded", ok: true)
                } else {
                    row("Status", "not delivered yet")
                }
            }

            Section("WCSession") {
                Text(coordinator.wcStateSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                row("Received files", "\(coordinator.receivedFileCount)")
                if let last = coordinator.lastReceivedItemID {
                    row("Last received", String(last.prefix(8)) + "…")
                }
            }

            Section {
                Button {
                    coordinator.refreshWCDiagnostics()
                    Task { await coordinator.download(entry: entry) }
                } label: {
                    Label("Retry Delivery", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("diag-retry")
            }
        }
        .navigationTitle("Diagnostics")
        .accessibilityIdentifier("item-diagnostic")
        .onAppear { coordinator.refreshWCDiagnostics() }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.caption2)
    }

    private func statusRow(_ label: String, _ value: String, ok: Bool) -> some View {
        HStack(alignment: .top) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
                .font(.system(size: 11))
            VStack(alignment: .leading, spacing: 1) {
                Text(label).font(.caption2)
                Text(value)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private extension WatchMediaKind {
    var diagnosticLabel: String {
        switch self {
        case .photo: return "Photo"
        case .video: return "Video"
        case .audio: return "Audio"
        }
    }
}
