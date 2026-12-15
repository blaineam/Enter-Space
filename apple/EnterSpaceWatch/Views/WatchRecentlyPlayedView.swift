//
//  WatchRecentlyPlayedView.swift
//  EnterSpaceWatch
//
//  "Continue" — the user's recently-played media with resume positions,
//  synced across their devices via iCloud (WatchPlaybackProgressStore).
//  Tapping a row opens the player at that item; the player's seek-on-prepare
//  (WatchPlayerModel) drops the playhead back where the user left off.
//
//  PRIVACY: hidden (passcode-gated) items are never recorded or surfaced, and
//  this list is additionally resolved against the CURRENTLY-VISIBLE entries —
//  so a hidden item can never appear here even from a stale cross-device
//  cloud entry.
//

import SwiftUI
import UIKit

struct WatchRecentlyPlayedView: View {
    /// The currently-visible (reveal-gated, non-hidden) manifest entries the
    /// recents are resolved against.
    let entries: [WatchManifestEntry]

    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator
    @ObservedObject private var progress = WatchPlaybackProgressStore.shared

    private var rows: [WatchRecentlyPlayed] {
        progress.recentlyPlayed(in: entries)
    }

    var body: some View {
        List {
            ForEach(rows) { row in
                NavigationLink {
                    // Open the player on a SINGLE-item playlist for this entry;
                    // startIndex 0 makes it the "opened" item, so the model's
                    // resume seek applies. Auto-advance is moot for one item.
                    WatchMediaPlayerView(entries: [row.entry], startIndex: 0, title: row.entry.name)
                } label: {
                    WatchContinueRow(row: row)
                }
                .swipeActions {
                    Button(role: .destructive) {
                        progress.remove(entry: row.entry)
                    } label: {
                        Label("Remove", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("Continue")
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(
                    "Nothing to Continue",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Media you start playing shows up here so you can pick up where you left off."))
            }
        }
        .accessibilityIdentifier("recently-played-list")
    }
}

/// One "Continue" row: poster thumbnail, name, a resume-position readout, and
/// a thin progress bar showing how far in the user is.
private struct WatchContinueRow: View {
    let row: WatchRecentlyPlayed
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    private var entry: WatchManifestEntry { row.entry }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 4) {
                        if let t = resumeText {
                            Image(systemName: "play.fill").font(.system(size: 8))
                            Text(t).font(.caption2.monospacedDigit())
                        } else {
                            Text("Played").font(.caption2)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            } icon: {
                WatchThumbnailIcon(entry: entry)
            }

            if let frac = row.progress.fraction, frac > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary)
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: max(2, geo.size.width * frac))
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.name), \(resumeText.map { "resume at \($0)" } ?? "played")")
    }

    /// "1:23" elapsed readout, or nil when the item is at the start / finished.
    private var resumeText: String? {
        let pos = row.progress.position
        guard pos > WatchPlaybackProgressStore.minResumeSeconds else { return nil }
        let s = Int(pos.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
