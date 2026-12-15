//
//  EnterSpaceWidgetsBundle.swift
//  EnterSpaceWidgets
//
//  WidgetKit extension for the Enter Space iOS + macOS app. Exposes four
//  widgets, all styled over the shared STATIC starfield backdrop
//  (WidgetStarField) — the live flying-through-space animation only runs in
//  the app; widgets render frozen timeline snapshots.
//
//  Each widget reads ONLY a tiny App-Group snapshot the main app writes
//  (see WidgetSnapshots.swift + the app-side WidgetSnapshotBridge); the
//  widget never touches the app's live stores or the encrypted media.
//

import WidgetKit
import SwiftUI

@main
struct EnterSpaceWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PhotoSlideshowWidget()
        StorageDashboardWidget()
        BandwidthWidget()
        SyncStatusWidget()
    }
}

// MARK: - Shared formatting helpers

enum WidgetFormat {
    static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f
    }()

    static func size(_ v: Int64?) -> String {
        guard let v else { return "—" }
        return bytes.string(fromByteCount: v)
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "Never" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }
}
