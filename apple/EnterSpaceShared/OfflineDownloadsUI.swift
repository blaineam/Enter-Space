//
//  OfflineDownloadsUI.swift
//  EnterSpaceShared
//
//  The Downloads section's shared vocabulary and controls: the summary one
//  row shows, the phrases it says, the progress bar, the long-press menu and
//  the bulk queue controls. Theater and the Photos Library both render these,
//  so a download behaves and reads identically wherever it is managed from.
//
//  WHY THE COPY LIVES IN ONE PLACE. The pause/stop distinction is not
//  cosmetic — it is a promise about what happens to the bytes already on
//  disk, and a menu that says "Pause" in one surface while the same action
//  restarts a transfer in another is a lie told twice. `OfflineDownloadCopy`
//  decides the vocabulary once, from `OfflineDownloadStatus.resumable`, and
//  every surface asks it rather than writing its own labels.
//
//  Compiles on iOS, macOS AND tvOS. tvOS gets the same `.contextMenu` the
//  other platforms do — press and hold SELECT on a focused card — and the
//  bulk controls exist precisely so the couch never NEEDS that long press.
//

#if !FILE_PROVIDER_EXTENSION

import SwiftUI

// MARK: - Summary

/// What one row of the Downloads section is doing, aggregated over however
/// many files it stands for. A photo is one file; a TV show queued by season
/// is many, and the user thinks of it as one title either way.
public nonisolated struct OfflineDownloadSummary: Sendable {
    /// Unfinished work belonging to this row, in queue order.
    public var statuses: [OfflineDownloadStatus]
    /// How many of the row's files are already stored.
    public var storedCount: Int
    /// How many files the row stands for in total.
    public var fileCount: Int

    public init(statuses: [OfflineDownloadStatus], storedCount: Int, fileCount: Int) {
        self.statuses = statuses
        self.storedCount = storedCount
        self.fileCount = fileCount
    }

    /// One item's summary — the Photos case.
    public init(status: OfflineDownloadStatus?, isStored: Bool) {
        self.statuses = status.map { [$0] } ?? []
        self.storedCount = isStored ? 1 : 0
        self.fileCount = 1
    }

    public var isPending: Bool { !statuses.isEmpty }
    public var isFullyStored: Bool {
        statuses.isEmpty && storedCount > 0 && storedCount == fileCount
    }

    /// What the row should SAY it is doing. Anything actually moving wins,
    /// then anything waiting, then a failure worth surfacing, then stopped.
    public var phase: OfflineDownloadPhase? {
        if statuses.contains(where: { $0.phase == .downloading }) { return .downloading }
        if statuses.contains(where: { $0.phase == .queued }) { return .queued }
        if statuses.contains(where: { $0.phase == .failed }) { return .failed }
        if statuses.contains(where: { $0.phase == .paused }) { return .paused }
        return nil
    }

    public var receivedBytes: Int64 { statuses.reduce(0) { $0 + $1.receivedBytes } }
    public var totalBytes: Int64 { statuses.reduce(0) { $0 + $1.totalBytes } }

    /// Bytes-weighted across the row's unfinished files; nil while no file
    /// has learned its length yet, so the bar reads as indeterminate rather
    /// than pinned at zero — which looks like "stuck", not "starting".
    public var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(max(Double(receivedBytes) / Double(totalBytes), 0), 1)
    }

    public var bytesPerSecond: Double? {
        let moving = statuses.compactMap(\.bytesPerSecond)
        return moving.isEmpty ? nil : moving.reduce(0, +)
    }

    public var failureReason: String? {
        statuses.first(where: { $0.phase == .failed })?.failureReason
    }

    /// True only when EVERY unfinished file can be continued from where it
    /// stopped. One that cannot drags the whole row to the Stop vocabulary,
    /// because a row offering "Pause" must not quietly restart some of its
    /// episodes from zero.
    public var resumable: Bool { !statuses.contains { !$0.resumable } }

    /// Sort key: earliest ask wins, so a row never jumps as its neighbours
    /// finish.
    public var sequence: Int { statuses.map(\.sequence).min() ?? Int.max }

    public var ids: [String] { statuses.map(\.id) }
}

// MARK: - Copy

/// Every user-facing phrase the Downloads section needs, in one place, so the
/// three platforms cannot drift apart — and so the pause/stop vocabulary is
/// decided once, by what the transfer can actually do.
public enum OfflineDownloadCopy {

    public static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(value, 0), countStyle: .file)
    }

    public static func rate(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(value, 0)), countStyle: .file)
    }

    /// "Pause" or "Stop". An item that cannot be continued from an offset is
    /// never called "pause", because a restart from zero is not a pause.
    public static func stopVerb(resumable: Bool) -> LocalizedStringKey {
        resumable ? "Pause" : "Stop"
    }

    public static func startVerb(resumable: Bool) -> LocalizedStringKey {
        resumable ? "Resume" : "Restart"
    }

    /// Whole phrases for the bulk buttons, assembled per case rather than a
    /// verb plus a separate "All" — no translator can put those back in the
    /// right order.
    public static func stopAll(resumable: Bool) -> LocalizedStringKey {
        resumable ? "Pause All" : "Stop All"
    }

    public static func startAll(resumable: Bool) -> LocalizedStringKey {
        resumable ? "Resume All" : "Restart All"
    }

    public static func pausedHelp(_ status: OfflineDownloadStatus) -> Text {
        status.resumable
            ? Text("Paused — resumes where it stopped.")
            : Text("Stopped — this remote can't continue partway, so it starts over.")
    }

    /// The single status line under a row's progress bar.
    public static func statusLine(_ summary: OfflineDownloadSummary) -> Text {
        switch summary.phase {
        case .downloading:
            let done = bytes(summary.receivedBytes)
            let total = bytes(summary.totalBytes)
            if let speed = summary.bytesPerSecond, speed > 0 {
                return Text("\(done) of \(total) · \(rate(speed))/s")
            }
            return Text("\(done) of \(total)")
        case .queued:
            return Text("Waiting to download")
        case .paused:
            // The promise the row makes about its bytes, stated where the
            // user is looking when they decide whether to stop it.
            if summary.resumable {
                let done = bytes(summary.receivedBytes)
                let total = bytes(summary.totalBytes)
                return Text("Paused · \(done) of \(total) kept")
            }
            return Text("Stopped · starts over when restarted")
        case .failed:
            return Text(summary.failureReason ?? String(localized: "Download failed"))
        case nil:
            return Text("Downloaded")
        }
    }

    public static func stateBadge(_ summary: OfflineDownloadSummary) -> (LocalizedStringKey, String) {
        switch summary.phase {
        case .downloading: return ("Downloading", "arrow.down.circle")
        case .queued:      return ("Queued", "clock")
        case .paused:      return (summary.resumable ? "Paused" : "Stopped", "pause.circle")
        case .failed:      return ("Failed", "exclamationmark.triangle")
        case nil:          return ("Downloaded", "arrow.down.circle.fill")
        }
    }
}

// MARK: - Progress bar + status line

/// The bar and the line under it. Determinate once any file has learned its
/// length, indeterminate before that.
public struct OfflineDownloadProgress: View {
    public let summary: OfflineDownloadSummary
    public var width: CGFloat?

    public init(summary: OfflineDownloadSummary, width: CGFloat? = nil) {
        self.summary = summary
        self.width = width
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: summary.fraction ?? 0)
                .progressViewStyle(.linear)
                .tint(summary.phase == .failed ? Color.orange : Color.accentColor)
                .opacity(summary.phase == .paused ? 0.55 : 1)

            HStack(spacing: 4) {
                Image(systemName: OfflineDownloadCopy.stateBadge(summary).1)
                    .imageScale(.small)
                OfflineDownloadCopy.statusLine(summary)
                    .lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(summary.phase == .failed ? AnyShapeStyle(Color.orange)
                                                      : AnyShapeStyle(.secondary))
        }
        .frame(width: width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Context menu contents

/// The long-press / right-click / press-and-hold menu shared by every
/// downloads affordance.
///
/// Cancel and Remove are the only entries that take a row out of the list,
/// they sit last behind a divider, and they are the only destructive ones —
/// stopping, resuming and retrying all leave the row exactly where it was.
public struct OfflineDownloadMenuItems: View {
    @ObservedObject public var manager: OfflineDownloadManager
    public let ids: [String]
    public var isStored: Bool
    public var onDownload: (() -> Void)?
    public var onRemove: (() -> Void)?

    public init(manager: OfflineDownloadManager, ids: [String], isStored: Bool = false,
                onDownload: (() -> Void)? = nil, onRemove: (() -> Void)? = nil) {
        self.manager = manager
        self.ids = ids
        self.isStored = isStored
        self.onDownload = onDownload
        self.onRemove = onRemove
    }

    private var statuses: [OfflineDownloadStatus] { ids.compactMap { manager.status($0) } }
    private var resumable: Bool { !statuses.contains { !$0.resumable } }
    private var canPause: Bool {
        statuses.contains { $0.phase == .queued || $0.phase == .downloading }
    }
    private var canResume: Bool {
        statuses.contains { $0.phase == .paused || $0.phase == .failed }
    }
    private var hasFailure: Bool { statuses.contains { $0.phase == .failed } }

    public var body: some View {
        if canPause {
            Button {
                for id in ids { manager.pause(id: id) }
            } label: {
                Label(OfflineDownloadCopy.stopVerb(resumable: resumable),
                      systemImage: resumable ? "pause.circle" : "stop.circle")
            }
        }
        if canResume {
            Button {
                for id in ids { manager.resume(id: id) }
            } label: {
                if hasFailure {
                    Label("Retry", systemImage: "arrow.clockwise")
                } else {
                    Label(OfflineDownloadCopy.startVerb(resumable: resumable),
                          systemImage: "play.circle")
                }
            }
        }
        if statuses.isEmpty, !isStored, let onDownload {
            Button(action: onDownload) {
                Label("Download", systemImage: "arrow.down.circle")
            }
        }
        if !statuses.isEmpty || isStored { Divider() }
        if !statuses.isEmpty {
            Button(role: .destructive) {
                for id in ids { manager.cancel(id: id) }
            } label: {
                Label("Cancel Download", systemImage: "xmark.circle")
            }
        }
        if isStored, let onRemove {
            Button(role: .destructive, action: onRemove) {
                Label("Remove Download", systemImage: "trash")
            }
        }
    }
}

// MARK: - Bulk queue controls

/// Governs the whole queue without a long press: one primary button that
/// makes the queue quiet when anything is moving and starts it again when
/// nothing is, plus a menu for retrying failures and cancelling everything.
/// Renders nothing at all when there is no pending work.
public struct OfflineDownloadsBulkControls: View {
    @ObservedObject public var manager: OfflineDownloadManager
    public var compact: Bool

    public init(manager: OfflineDownloadManager, compact: Bool = false) {
        self.manager = manager
        self.compact = compact
    }

    public var body: some View {
        if manager.hasPendingWork {
            HStack(spacing: 10) {
                primaryButton
                Menu {
                    if manager.failedCount > 0 {
                        Button {
                            manager.retryFailed()
                        } label: {
                            Label("Retry Failed (\(manager.failedCount))",
                                  systemImage: "arrow.clockwise")
                        }
                    }
                    if manager.pausedCount > 0 || manager.failedCount > 0 {
                        Button {
                            manager.resumeAll()
                        } label: {
                            Label(OfflineDownloadCopy.startAll(resumable: manager.allPendingResumable),
                                  systemImage: "play.circle")
                        }
                    }
                    if manager.isActive {
                        Button {
                            manager.pauseAll()
                        } label: {
                            Label(OfflineDownloadCopy.stopAll(resumable: manager.allPendingResumable),
                                  systemImage: "pause.circle")
                        }
                    }
                    Divider()
                    Button(role: .destructive) {
                        manager.cancelAll()
                    } label: {
                        Label("Cancel All Downloads", systemImage: "xmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuIndicator(.hidden)
                .accessibilityLabel(Text("More download actions"))
            }
            .font(.callout)
        }
    }

    /// Whatever quietens the queue takes precedence: if ANYTHING is running
    /// or waiting, the primary action stops it all. Only a fully idle queue
    /// offers to start one.
    @ViewBuilder
    private var primaryButton: some View {
        if manager.isActive {
            Button {
                manager.pauseAll()
            } label: {
                label(OfflineDownloadCopy.stopAll(resumable: manager.allPendingResumable),
                      systemImage: "pause.circle")
            }
            #if !os(tvOS)
            .help(manager.allPendingResumable
                  ? Text("Pause every download — partial files are kept.")
                  : Text("Stop every download."))
            #endif
        } else {
            Button {
                manager.resumeAll()
            } label: {
                label(OfflineDownloadCopy.startAll(resumable: manager.allPendingResumable),
                      systemImage: "play.circle")
            }
            #if !os(tvOS)
            .help(Text("Start every stopped download again."))
            #endif
        }
    }

    @ViewBuilder
    private func label(_ title: LocalizedStringKey, systemImage: String) -> some View {
        if compact {
            Image(systemName: systemImage)
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

#endif // !FILE_PROVIDER_EXTENSION
