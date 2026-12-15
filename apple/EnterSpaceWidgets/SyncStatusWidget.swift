//
//  SyncStatusWidget.swift
//  EnterSpaceWidgets
//
//  Widget 4 — SCHEDULED SYNC task summary: each sync's last-run status + time,
//  next scheduled run, and items / bytes moved. NOT background offline / watch
//  sync. Sizes: systemSmall / systemMedium. Reads WidgetSyncSnapshot.
//
//  small + medium → the same short list (up to 3 syncs); each row deep-links
//           to its own sync.
//

import WidgetKit
import SwiftUI

// MARK: - Entry

struct SyncEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSyncSnapshot
}

// MARK: - Provider

struct SyncProvider: TimelineProvider {
    func placeholder(in context: Context) -> SyncEntry {
        SyncEntry(date: Date(), snapshot: WidgetSyncSnapshot(syncs: [
            WidgetScheduledSync(
                id: "demo", name: "Nightly Documents Backup", result: .success,
                lastRunDate: Date().addingTimeInterval(-1800),
                nextRunDate: Date().addingTimeInterval(1800),
                itemsMoved: 42, bytesMoved: 1_200_000_000, deepLink: nil),
        ]))
    }

    func getSnapshot(in context: Context, completion: @escaping (SyncEntry) -> Void) {
        let snap = WidgetSharing.read(WidgetSyncSnapshot.self, from: .sync) ?? .empty
        completion(SyncEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SyncEntry>) -> Void) {
        let snap = WidgetSharing.read(WidgetSyncSnapshot.self, from: .sync) ?? .empty
        // Reload around the soonest scheduled run if we know it, else in 30 min.
        let soonestNext = snap.syncs.compactMap { $0.nextRunDate }.min()
        let reload = soonestNext.map { max($0, Date().addingTimeInterval(300)) }
            ?? Date().addingTimeInterval(1800)
        completion(Timeline(entries: [SyncEntry(date: Date(), snapshot: snap)], policy: .after(reload)))
    }
}

// MARK: - View

struct SyncWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SyncEntry

    private var s: WidgetSyncSnapshot { entry.snapshot }

    var body: some View {
        Group {
            if s.syncs.isEmpty {
                emptyState
            } else {
                listContent
            }
        }
        .padding(12)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .starFieldContainerBackground(seed: 31, starCount: 60, scrim: 0.3, clearCenter: true)
    }

    // MARK: Header

    private func header(_ subtitle: String? = nil) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.white.opacity(0.85))
            Text("Scheduled Sync")
                .font(.caption.weight(.semibold))
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.9))
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            header()
            Spacer()
            Text("No scheduled syncs")
                .font(.callout.weight(.semibold))
            Text("Add one in Enter Space")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.6))
            Spacer()
        }
    }

    // MARK: List — same layout for small and medium; per-row deep link

    private var listContent: some View {
        VStack(alignment: .leading, spacing: family == .systemSmall ? 5 : 6) {
            header()
            ForEach(Array(s.syncs.prefix(3).enumerated()), id: \.offset) { _, sync in
                if let link = sync.deepLink.flatMap(URL.init(string:)) {
                    Link(destination: link) { row(sync) }
                } else {
                    row(sync)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func row(_ sync: WidgetScheduledSync) -> some View {
        HStack(spacing: 8) {
            Image(systemName: statusIcon(sync.result))
                .foregroundStyle(statusColor(sync.result))
                .font(.system(size: 13))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(sync.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(detail(sync))
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 0)
        }
    }

    /// Secondary line per row: running → "Syncing…"; else last-run relative
    /// time + next run when scheduled, with items moved appended if known.
    private func detail(_ sync: WidgetScheduledSync) -> String {
        if sync.result == .running { return "Syncing…" }
        var parts: [String] = []
        parts.append("\(statusVerb(sync.result)) \(WidgetFormat.relative(sync.lastRunDate))")
        if let next = sync.nextRunDate {
            parts.append("next \(WidgetFormat.relative(next))")
        }
        if let items = sync.itemsMoved, items > 0 {
            parts.append("\(items) items")
        }
        return parts.joined(separator: " · ")
    }

    private func label(_ k: String, _ v: String) -> some View {
        HStack(spacing: 4) {
            Text(k).foregroundStyle(.white.opacity(0.6))
            Text(v).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
        }
    }

    private func statusIcon(_ r: WidgetSyncResult) -> String {
        switch r {
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        case .running: return "arrow.triangle.2.circlepath"
        case .idle:    return "clock"
        }
    }
    private func statusColor(_ r: WidgetSyncResult) -> Color {
        switch r {
        case .success: return .green
        case .failure: return .red
        case .running: return .blue
        case .idle:    return .gray
        }
    }
    /// Verb describing the last-run time for this result.
    private func statusVerb(_ r: WidgetSyncResult) -> String {
        switch r {
        case .success: return "Ran"
        case .failure: return "Failed"
        case .running: return "Started"
        case .idle:    return "Last"
        }
    }
}

// MARK: - Widget

struct SyncStatusWidget: Widget {
    let kind = "EnterSpaceSyncStatus"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SyncProvider()) { entry in
            SyncWidgetView(entry: entry)
        }
        .configurationDisplayName("Sync Status")
        .description("Last sync result, next scheduled sync, and items moved.")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

#if DEBUG
#Preview("Sync · Medium", as: .systemMedium) {
    SyncStatusWidget()
} timeline: {
    SyncEntry(date: .now, snapshot: WidgetSyncSnapshot(syncs: [
        WidgetScheduledSync(
            id: "1", name: "Nightly Documents Backup", result: .success,
            lastRunDate: Date().addingTimeInterval(-900),
            nextRunDate: Date().addingTimeInterval(2700),
            itemsMoved: 128, bytesMoved: 3_400_000_000, deepLink: nil),
        WidgetScheduledSync(
            id: "2", name: "Photo Library Sync", result: .running,
            lastRunDate: Date().addingTimeInterval(-120),
            nextRunDate: nil, itemsMoved: nil, bytesMoved: nil, deepLink: nil),
        WidgetScheduledSync(
            id: "3", name: "Media Mirror", result: .failure,
            lastRunDate: Date().addingTimeInterval(-86400),
            nextRunDate: Date().addingTimeInterval(259200),
            itemsMoved: 0, bytesMoved: 0, deepLink: nil),
    ]))
}
#endif
