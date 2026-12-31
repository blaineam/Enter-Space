//
//  TimePortalEntryButton.swift
//  Enter Space
//
//  The way IN to the unified Time Portal.
//
//  WHY THIS EXISTS
//  ---------------
//  The unified Time Portal shipped reachable two ways: a `⇧⌘R` shortcut and a
//  "Recover a File…" item buried in the View menu. The owner's verdict:
//
//      "the cmd shift r is stupid and basically invisible can we add a Time
//       Portal button if their mac is or was backed up ever"
//
//  He is right, and the failure is worse than mere discoverability. Everything
//  else in this app teaches the dashboard as the place where backup state
//  lives: the health banner, the watchdog alerts, the recovery-confidence
//  badge, Scheduled Syncs. A recovery screen that is the one exception —
//  reachable only by a keyboard shortcut nobody was told about — is a recovery
//  screen that does not exist on the day it is needed, which is the only day
//  that counts.
//
//  So: a real affordance on the dashboard, beside the backup section, visible
//  whenever the catalog holds ANY runs at all. The menu item and the shortcut
//  both stay — this is an addition, not a replacement.
//
//  WHY THE VISIBILITY TEST IS `knownSyncIDs()` AND NOT `protectedSources()`
//  -----------------------------------------------------------------------
//  They answer the same question here — a sync ID exists in the catalog exactly
//  when a run has been recorded for it — but `protectedSources()` gets there by
//  decrypting every run row for every sync, and this view is rendered as part
//  of the Home tab's body. `knownSyncIDs()` is one `SELECT DISTINCT` over an
//  indexed column. The result is cached for the process lifetime because "has
//  this device ever been backed up" does not flip back and forth while the
//  dashboard is on screen.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Availability

/// "Has anything ever been backed up?", asked once per launch.
///
/// Shared rather than per-view so the macOS dashboard and the iOS Home list do
/// not each pay for a catalog open, and so a probe that has already answered is
/// not repeated every time the Home tab scrolls back into view.
@MainActor
final class TimePortalEntryState: ObservableObject {

    static let shared = TimePortalEntryState()

    /// nil while unknown — the button renders nothing rather than flashing in.
    @Published private(set) var hasBackupHistory: Bool?

    private var isProbing = false

    private init() {}

    /// Only a POSITIVE answer is cached. "Yes, something has been backed up"
    /// cannot become false while the app is running, but "no" absolutely can —
    /// the user's first scheduled sync finishes and the recovery screen should
    /// become reachable then, not after a relaunch. Re-probing on each
    /// appearance costs one `SELECT DISTINCT` over an indexed column.
    func probeIfNeeded() {
        guard hasBackupHistory != true, !isProbing else { return }
        // A catalog that will not open is NOT "no backups" — it is a locked
        // Keychain or a missing App Group. Leave the answer unknown so the next
        // appearance tries again, rather than recording a false negative.
        guard let catalog = BackupRunRecorder.catalog() else { return }
        isProbing = true
        Task {
            let any = await Task.detached(priority: .utility) {
                !catalog.knownSyncIDs().isEmpty
            }.value
            self.hasBackupHistory = any
            self.isProbing = false
        }
    }
}

// MARK: - Button

/// Dashboard affordance that opens the unified Time Portal.
///
/// Self-hiding: renders nothing at all until the catalog says a run exists, so
/// hosts can drop it in unconditionally the way they drop in
/// `BackupHealthBannerSection`.
struct TimePortalEntryButton: View {

    /// macOS dashboard rows carry their own 8pt gutter; iOS List rows are
    /// already inset by the system, and adding a second gutter is how a row
    /// ends up misaligned with every card above it.
    var showsOuterPadding: Bool = true

    @ObservedObject private var state = TimePortalEntryState.shared
    @ObservedObject private var syncManager = ScheduledSyncManager.shared

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var showsPortal = false
    #endif

    /// Cheap, always-available evidence that this device has been backed up: a
    /// sync that has ever recorded a run date. Read straight off
    /// `ScheduledSyncManager`, which the dashboard has already loaded.
    ///
    /// This is the PRIMARY gate, and the catalog probe is only a secondary
    /// confirmation, because the probe has a failure mode that hides the button
    /// permanently: `BackupRunRecorder.catalog()` returns nil while the
    /// Keychain is still locked at launch, `probeIfNeeded` returns without
    /// recording an answer, and `.task` never fires again because the dashboard
    /// stays mounted. The catalog opens fine moments later — which is why the
    /// window works from the menu while its own entry point is invisible.
    ///
    /// "Has this device ever been backed up" is exactly the question the affordance
    /// is gated on, and `lastRunDate` answers it without a database at all.
    private var hasEverBackedUp: Bool {
        state.hasBackupHistory == true
            || syncManager.scheduledSyncs.contains { $0.lastRunDate != nil }
    }

    var body: some View {
        Group {
            if hasEverBackedUp { button }
        }
        .task { state.probeIfNeeded() }
    }

    private var button: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.counterclockwise.circle")
                .foregroundColor(.accentColor)
                .font(.title2)

            Button(action: open) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: PlanText.paid(String(localized: "Time Portal")))
                            .foregroundColor(.primary)
                        Text("Browse this \(DeviceIdentifier.kindName) as it was and recover a file")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, showsOuterPadding ? 8 : 0)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Time Portal"))
        .accessibilityHint(Text("Browse your backed-up files as they were at any point in time"))
        .accessibilityAddTraits(.isButton)
        #if !os(macOS)
        .sheet(isPresented: $showsPortal) {
            NavigationStack {
                UnifiedTimePortalView()
                    .requiresPlan(.tools)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showsPortal = false }
                        }
                    }
            }
        }
        #endif
    }

    private func open() {
        #if os(macOS)
        // A real `Window` scene, never a sheet — see `UnifiedTimePortalView`'s
        // header. `Window` (not `WindowGroup`) means a repeat press focuses the
        // one that already exists.
        openWindow(id: UnifiedTimePortalWindow.id)
        NSApp.activate(ignoringOtherApps: true)
        #else
        showsPortal = true
        #endif
    }
}
