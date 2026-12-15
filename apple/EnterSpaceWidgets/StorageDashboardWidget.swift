//
//  StorageDashboardWidget.swift
//  EnterSpaceWidgets
//
//  Widget 2 — capacity bars for the top storage locations (used / free).
//  Sizes: systemMedium / systemLarge. Reads WidgetStorageSnapshot.
//

import WidgetKit
import SwiftUI

// MARK: - Entry

struct StorageEntry: TimelineEntry {
    let date: Date
    let locations: [WidgetStorageLocation]
}

// MARK: - Provider

struct StorageProvider: TimelineProvider {
    func placeholder(in context: Context) -> StorageEntry {
        StorageEntry(date: Date(), locations: [
            .init(remote: "Backblaze", used: 180_000_000_000, free: 1_820_000_000_000,
                  total: 2_000_000_000_000, deepLink: nil),
        ])
    }

    func getSnapshot(in context: Context, completion: @escaping (StorageEntry) -> Void) {
        let snap = WidgetSharing.read(WidgetStorageSnapshot.self, from: .storage) ?? .empty
        completion(StorageEntry(date: Date(), locations: snap.locations))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StorageEntry>) -> Void) {
        let snap = WidgetSharing.read(WidgetStorageSnapshot.self, from: .storage) ?? .empty
        let entry = StorageEntry(date: Date(), locations: snap.locations)
        // Storage changes slowly; refresh hourly.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(3600))))
    }
}

// MARK: - View

struct StorageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: StorageEntry

    private var maxRows: Int { family == .systemLarge ? 6 : 3 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.caption)
                Text("Storage")
                    .font(.caption.weight(.semibold))
                Spacer()
            }
            .foregroundStyle(.white.opacity(0.85))

            if entry.locations.isEmpty {
                Spacer()
                Text("No storage locations yet")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.7))
                Text("Open Enter Space to populate")
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.5))
                Spacer()
            } else {
                ForEach(Array(entry.locations.prefix(maxRows).enumerated()), id: \.offset) { _, loc in
                    // Per-element deep link: tapping a specific location opens
                    // THAT remote's files. Falls back to a plain row when the
                    // location carries no deep link.
                    if let link = loc.deepLink.flatMap(URL.init(string:)) {
                        Link(destination: link) { bar(for: loc) }
                    } else {
                        bar(for: loc)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .starFieldContainerBackground(seed: 11, starCount: 70)
    }

    @ViewBuilder
    private func bar(for loc: WidgetStorageLocation) -> some View {
        let frac = loc.usedFraction
        HStack(spacing: 8) {
            providerIcon(for: loc)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(loc.remote)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Text(readout(loc))
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.7))
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.15))
                        Capsule()
                            .fill(barColor(frac))
                            .frame(width: max(3, geo.size.width * CGFloat(frac ?? 0)))
                    }
                }
                .frame(height: 6)
            }
        }
    }

    /// The provider's icon at the leading edge: the app pre-renders a PNG into
    /// the App-Group container (the branded asset catalog lives in the app and
    /// the widget can't read it). Falls back to an `internaldrive` SF Symbol
    /// when no icon file was shipped.
    @ViewBuilder
    private func providerIcon(for loc: WidgetStorageLocation) -> some View {
        if let file = loc.iconFile,
           let dir = WidgetSharing.storageIconsDirectory(),
           let image = PlatformImage.image(contentsOf: dir.appendingPathComponent(file)) {
            image
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(.white)
        } else {
            Image(systemName: "internaldrive")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundStyle(.white.opacity(0.85))
        }
    }

    private func readout(_ loc: WidgetStorageLocation) -> String {
        if let used = loc.used, let total = loc.total {
            return "\(WidgetFormat.size(used)) / \(WidgetFormat.size(total))"
        }
        if let free = loc.free { return "\(WidgetFormat.size(free)) free" }
        if let used = loc.used { return "\(WidgetFormat.size(used)) used" }
        return "—"
    }

    /// Matches the in-app `RemoteSpaceBar.barColor` guava coding: red ≥90%,
    /// orange ≥75%, accentColor otherwise.
    private func barColor(_ frac: Double?) -> Color {
        guard let frac else { return .gray }
        if frac >= 0.9 { return .red }
        if frac >= 0.75 { return .orange }
        return .accentColor
    }
}

// MARK: - Widget

struct StorageDashboardWidget: Widget {
    let kind = "EnterSpaceStorageDashboard"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StorageProvider()) { entry in
            StorageWidgetView(entry: entry)
        }
        .configurationDisplayName("Storage Dashboard")
        .description("Used / free capacity for your top storage locations.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

#if DEBUG
#Preview("Storage · Medium", as: .systemMedium) {
    StorageDashboardWidget()
} timeline: {
    StorageEntry(date: .now, locations: [
        .init(remote: "Backblaze", used: 1_400_000_000_000, free: 600_000_000_000, total: 2_000_000_000_000, deepLink: nil),
        .init(remote: "Drive", used: 30_000_000_000, free: 70_000_000_000, total: 100_000_000_000, deepLink: nil),
        .init(remote: "S3", used: 950_000_000_000, free: 50_000_000_000, total: 1_000_000_000_000, deepLink: nil),
    ])
}
#endif
