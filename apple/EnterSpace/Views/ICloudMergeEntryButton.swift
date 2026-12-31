//
//  ICloudMergeEntryButton.swift
//  Enter Space
//
//  The way IN to "Merge Split iCloud Backups".
//
//  WHY THIS EXISTS
//  ---------------
//  The reshape window shipped reachable only from a `.commands` block — and
//  that block was attached to the "Recover a File" WINDOW scene, not to the
//  app's primary scene. On macOS, commands contributed by a secondary `Window`
//  are installed while that window is key, so the menu item was invisible from
//  the main window and the feature was, in practice, unreachable. The keyboard
//  shortcut on its sibling still fired, which is exactly the kind of partial
//  evidence that makes a missing affordance hard to spot.
//
//  This app already has a working idiom for opening auxiliary windows: a row in
//  the dashboard that calls `openWindow(id:)`, the way Help, Theater and Photos
//  Library do. Use that instead of fighting SwiftUI's command scoping.
//
//  SELF-HIDING, AND ON A REAL CONDITION
//  ------------------------------------
//  This is a one-time cleanup, not a permanent feature, so a permanent row
//  would be clutter for everyone who has nothing to merge. It appears only when
//  a split pair actually exists: an iCloud Drive sync rooted at
//  `com~apple~CloudDocs` whose companion "(App Data)" sync writes to
//  `<dest>/Apps`. That is the same shape `ICloudBackupMigration` looks for, and
//  when the last pair is merged the row disappears on its own.
//
//  The detection deliberately reads `ScheduledSyncManager` rather than probing
//  a destination: it must be cheap enough to evaluate in a dashboard body, and
//  "do two syncs exist in this configuration" is answerable from local state.
//  Whether the destination can actually be reshaped is the reshape window's
//  job — it probes, and it refuses in nineteen distinct ways.
//

import SwiftUI

struct ICloudMergeEntryButton: View {

    /// macOS dashboard rows carry their own gutter; an iOS List row is already
    /// inset and a second gutter misaligns it against the cards above.
    var showsOuterPadding: Bool = true

    @ObservedObject private var syncManager = ScheduledSyncManager.shared

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    /// Pairs that still carry the old two-sync split.
    ///
    /// Matches on the CONTAINER-ROOT shape only. A sync rooted at some folder
    /// inside iCloud Drive is not half of a split — it is a user backing up one
    /// folder, and offering to "merge" it would be nonsense.
    private var splitPairCount: Int {
        let syncs = syncManager.scheduledSyncs
        let appDataDestinations = Set(
            syncs.compactMap { sync -> String? in
                guard sync.sourceRemote == nil,
                      sync.sourcePath.hasSuffix("Library/Mobile Documents")
                else { return nil }
                return "\(sync.destinationRemote ?? ""):\(sync.destinationPath)"
            }
        )
        return syncs.filter { sync in
            guard sync.sourceRemote == nil,
                  sync.sourcePath.hasSuffix("com~apple~CloudDocs")
            else { return false }
            let trimmed = sync.destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let companion = trimmed.isEmpty ? "Apps" : "\(trimmed)/Apps"
            return appDataDestinations.contains("\(sync.destinationRemote ?? ""):\(companion)")
        }.count
    }

    var body: some View {
        Group {
            if splitPairCount > 0 { button }
        }
    }

    private var button: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.merge")
                .foregroundColor(.accentColor)
                .font(.title2)

            Button(action: open) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: PlanText.paid(String(localized: "Merge Split iCloud Backups")))
                            .foregroundColor(.primary)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, showsOuterPadding ? 8 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Merge split iCloud backups"))
        .accessibilityHint(Text(subtitle))
    }

    private var subtitle: String {
        let n = splitPairCount
        return n == 1
            ? "One destination still backs up iCloud Drive and your apps' documents as two separate syncs."
            : "\(n) destinations still back up iCloud Drive and your apps' documents as two separate syncs."
    }

    private func open() {
        #if os(macOS)
        openWindow(id: ICloudReshapeWindow.id)
        #endif
    }
}
