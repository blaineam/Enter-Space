//
//  BandwidthWidget.swift
//  EnterSpaceWidgets
//
//  Widget 3 — today + this-month data usage with cap progress.
//  Sizes: systemSmall / systemMedium. Reads WidgetBandwidthSnapshot.
//

import WidgetKit
import SwiftUI

// MARK: - Entry

struct BandwidthEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetBandwidthSnapshot
}

// MARK: - Provider

struct BandwidthProvider: TimelineProvider {
    func placeholder(in context: Context) -> BandwidthEntry {
        BandwidthEntry(date: Date(), snapshot: WidgetBandwidthSnapshot(
            todayBytes: 2_400_000_000, monthBytes: 48_000_000_000,
            dailyCapBytes: 10_000_000_000, monthlyCapBytes: 500_000_000_000))
    }

    func getSnapshot(in context: Context, completion: @escaping (BandwidthEntry) -> Void) {
        let snap = WidgetSharing.read(WidgetBandwidthSnapshot.self, from: .bandwidth) ?? .empty
        completion(BandwidthEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BandwidthEntry>) -> Void) {
        let snap = WidgetSharing.read(WidgetBandwidthSnapshot.self, from: .bandwidth) ?? .empty
        let entry = BandwidthEntry(date: Date(), snapshot: snap)
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(1800))))
    }
}

// MARK: - View

struct BandwidthWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: BandwidthEntry

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemSmall ? 6 : 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down.circle")
                    .font(.caption)
                Text("Data Usage")
                    .font(.caption.weight(.semibold))
                Spacer()
            }
            .foregroundStyle(.white.opacity(0.85))

            metric(title: "Today",
                   used: entry.snapshot.todayBytes,
                   cap: entry.snapshot.dailyCapBytes,
                   fraction: entry.snapshot.dailyFraction)

            if family != .systemSmall {
                metric(title: "This Month",
                       used: entry.snapshot.monthBytes,
                       cap: entry.snapshot.monthlyCapBytes,
                       fraction: entry.snapshot.monthlyFraction)
            } else {
                Text("Month: \(WidgetFormat.size(entry.snapshot.monthBytes))")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.7))
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .starFieldContainerBackground(seed: 23, starCount: 60)
        // Whole-widget tap → in-app Settings, Data Usage section.
        .widgetURL(URL(string: "enterspace://bandwidth"))
    }

    @ViewBuilder
    private func metric(title: String, used: Int64, cap: Int64?, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.caption2.weight(.medium))
                Spacer()
                Text(WidgetFormat.size(used))
                    .font(.callout.weight(.semibold).monospacedDigit())
            }
            if let cap, cap > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.15))
                        Capsule()
                            .fill(barColor(fraction))
                            .frame(width: max(3, geo.size.width * CGFloat(fraction ?? 0)))
                    }
                }
                .frame(height: 6)
                Text("of \(WidgetFormat.size(cap)) cap")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.6))
            } else {
                Text("No cap set")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    private func barColor(_ frac: Double?) -> Color {
        guard let frac else { return .gray }
        switch frac {
        case ..<0.7: return .green
        case ..<0.9: return .yellow
        default:     return .red
        }
    }
}

// MARK: - Widget

struct BandwidthWidget: Widget {
    let kind = "EnterSpaceBandwidth"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BandwidthProvider()) { entry in
            BandwidthWidgetView(entry: entry)
        }
        .configurationDisplayName("Bandwidth")
        .description("Today and this-month data usage with cap progress.")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

#if DEBUG
#Preview("Bandwidth · Small", as: .systemSmall) {
    BandwidthWidget()
} timeline: {
    BandwidthEntry(date: .now, snapshot: WidgetBandwidthSnapshot(
        todayBytes: 7_200_000_000, monthBytes: 410_000_000_000,
        dailyCapBytes: 10_000_000_000, monthlyCapBytes: 500_000_000_000))
}
#endif
