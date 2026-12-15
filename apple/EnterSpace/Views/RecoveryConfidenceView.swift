//
//  RecoveryConfidenceView.swift
//  Enter Space
//
//  The "can I actually get my data back?" surface.
//
//  Every other backup screen in the app answers a question about the BACKUP
//  (did the run succeed, how much was transferred, when is the next one). This
//  one answers the only question that matters to the user, in the user's own
//  terms, with evidence rather than assurance:
//
//      ✓ Recovery verified 3 Aug 2026
//        25 of 25 sample files restored and matched
//        You can go back as far as 14 Feb 2026
//        Next check in 27 days                      [Verify now]
//
//  and when it is NOT fine, it says so first and loudly:
//
//      ⚠ Recovery unverified
//        The last check couldn't restore 3 of 25 files.
//        Time Portal shows versions for these dates, but the files behind
//        them are missing at the destination.        [See details]
//
//  Reads `BackupVerificationRunner.reports` and `BackupWatchdog.activeAlerts`.
//  Owns no logic of its own beyond presentation.
//
//  TONE RULES (the reason this file exists at all)
//  -----------------------------------------------
//  Every line here is either a DATE, a COUNT, or a named FILE. Nothing on this
//  screen is allowed to say "your backups are healthy" — that sentence is what
//  the app said for years while three syncs had never run once. A backup that
//  has not been tested says so plainly and says how long it has been that way;
//  it does not get to borrow confidence from the fact that its transfers
//  exited zero.
//
//  Quiet when verified, prominent when not. A green tick that shouts is a green
//  tick people stop reading.
//

import SwiftUI

// MARK: - Presentation model

/// One sync's verification state, reduced to exactly what the UI says.
///
/// A struct rather than reaching into `VerificationReport` from three places in
/// the view body: the copy has to stay identical between the badge and the
/// detail screen, and the only way to guarantee that is to compute it once.
struct RecoveryConfidenceItem: Identifiable {
    var id: UUID { syncID }
    var syncID: UUID
    var syncName: String
    var report: VerificationReport?

    enum State {
        /// A drill ran and everything it fetched came back intact.
        case verified
        /// A drill ran and some samples came back wrong.
        case partial
        /// A drill ran and nothing came back intact.
        case failed
        /// A drill has never produced a verdict — never run, or only ever
        /// skipped. This is NOT a failure and must never be coloured like one.
        case untested
    }

    var state: State {
        switch report?.outcome {
        case .passed:  return .verified
        case .partial: return .partial
        case .failed:  return .failed
        case .skipped, .none: return .untested
        }
    }

    /// The last drill that actually reached a verdict. A skipped drill proves
    /// nothing, so it must not be presented as a date on which anything was
    /// verified.
    var verifiedAt: Date? {
        guard let report, report.outcome != .skipped else { return nil }
        return report.finishedAt
    }

    var isQuiet: Bool { state == .verified }

    var accentColor: Color {
        switch state {
        case .verified: return .green
        case .partial:  return .orange
        case .failed:   return .red
        case .untested: return .secondary
        }
    }

    var iconName: String {
        switch state {
        case .verified: return "checkmark.shield.fill"
        case .partial:  return "exclamationmark.shield.fill"
        case .failed:   return "xmark.shield.fill"
        case .untested: return "shield"
        }
    }

    var headline: String {
        switch state {
        case .verified:
            // The headline stays short; the evidence line below carries the
            // qualification. But "verified" on size-only evidence is a stronger
            // word than the check earns, so it is softened here too.
            if report?.isSizeOnlyEvidence == true {
                return String(localized: "Recovery checked \(Self.date(verifiedAt))")
            }
            return String(localized: "Recovery verified \(Self.date(verifiedAt))")
        case .partial, .failed:
            return String(localized: "Recovery unverified")
        case .untested:
            return String(localized: "Recovery not yet tested")
        }
    }

    /// The evidence line. Counts and dates only.
    var evidence: String {
        guard let report else {
            return String(localized: "Enter Space has never restored a file from this backup to check that it comes back intact.")
        }
        switch state {
        case .verified:
            // SAY WHAT KIND OF PROOF THIS IS.
            //
            // "restored and matched" reads as "the bytes were checked". For a
            // size-only pass that is not true: the file came back and was the
            // right LENGTH. That catches a truncated or emptied file and would
            // miss a single flipped byte. Real reports were 25-of-25 size-only
            // on every clean sync, so the unqualified wording was overclaiming
            // essentially all of the time.
            let total = report.samples.count
            var line: String
            if report.isSizeOnlyEvidence {
                line = String(localized: "\(report.passedCount) of \(total) sample file\(total == 1 ? "" : "s") restored at the right size. This destination doesn't publish checksums, so the length is all that could be compared — that catches a truncated or empty file, not a changed byte.")
            } else if report.sizeOnlyCount > 0 {
                line = String(localized: "\(report.checksummedCount) of \(total) sample file\(total == 1 ? "" : "s") restored and matched by checksum; \(report.sizeOnlyCount) could only be compared by size.")
            } else {
                line = String(localized: "\(report.passedCount) of \(total) sample file\(total == 1 ? "" : "s") restored and matched by checksum.")
            }
            if let oldest = report.oldestVerifiedInstant {
                line += " " + String(localized: "You can go back as far as \(Self.date(oldest)).")
            }
            return line
        case .partial, .failed:
            // SAY WHICH KIND OF WRONG, AND WHAT FIXES IT.
            //
            // This used to report every failed sample as "missing or changed at
            // the destination". That is only true of a MISMATCH. A sample can
            // also fail because we could not read it back at all, which is
            // often transient — a dropped connection, a permissions refusal —
            // and accusing the backup of corruption for that is both wrong and
            // frightening. Worse, neither reading told the user what to do, and
            // "your data may not be recoverable" with no next step is just
            // anxiety. Both endings now name the remedy, which is the same one:
            // run the backup again so those files are re-read and re-uploaded.
            let mismatched = report.samples.filter { $0.integrity == .mismatched }.count
            let unreadable = report.samples.filter { $0.integrity == .failed }.count
            let total = report.samples.count
            var line = ""
            if mismatched > 0 {
                line += String(localized: "\(mismatched) of \(total) sample file\(total == 1 ? "" : "s") came back DIFFERENT from the original, so the copy at the destination is stale or damaged.")
            }
            if unreadable > 0 {
                if !line.isEmpty { line += " " }
                line += String(localized: "\(unreadable) couldn't be read back at all — that can be a dropped connection or a permission refusal rather than lost data.")
            }
            if line.isEmpty {
                line = String(localized: "The last check couldn't restore \(report.failedSamples.count) of \(total) file\(total == 1 ? "" : "s").")
            }
            line += " " + String(localized: "Running this backup again re-reads those files and re-uploads whatever no longer matches; then test it once more.")
            return line
        case .untested:
            if let reason = report.skipReason { return reason }
            return String(localized: "The last check couldn't run, so nothing about this backup has been proven.")
        }
    }

    /// "Next check in 27 days" / "Next check is overdue by 3 weeks".
    var schedule: String {
        guard let verifiedAt else { return String(localized: "Not scheduled — run a check to start the clock.") }
        let due = verifiedAt.addingTimeInterval(BackupVerification.drillInterval)
        let now = Date()
        if due > now {
            return String(localized: "Next check in \(BackupWatchdog.approximateAge(from: now, to: due)).")
        }
        return String(localized: "Next check is overdue by \(BackupWatchdog.approximateAge(from: due, to: now)).")
    }

    /// How much the last drill actually downloaded. Shown because a user who is
    /// deciding whether to leave this switched on deserves the real number, not
    /// a promise that it is "lightweight".
    var costLine: String? {
        guard let report, report.bytesTransferred > 0 else { return nil }
        let bytes = ByteCountFormatter.string(fromByteCount: report.bytesTransferred, countStyle: .file)
        return String(localized: "Last check downloaded \(bytes).")
    }

    static func date(_ value: Date?) -> String {
        guard let value else { return String(localized: "never") }
        return value.formatted(date: .abbreviated, time: .omitted)
    }
}

/// Builds the presentation model from live state. Shared by the badge and the
/// full screen so the two can never disagree about what "verified" means.
enum RecoveryConfidence {

    /// One item per enabled sync, worst state first, so the thing that needs
    /// attention is at the top of a list the user may not scroll.
    @MainActor
    static func items(
        syncs: [ScheduledSync],
        reports: [UUID: VerificationReport]
    ) -> [RecoveryConfidenceItem] {
        let order: [RecoveryConfidenceItem.State: Int] = [
            .failed: 0, .partial: 1, .untested: 2, .verified: 3
        ]
        return syncs
            .filter { $0.isEnabled }
            .map { RecoveryConfidenceItem(syncID: $0.id, syncName: $0.name, reports: reports) }
            .sorted { lhs, rhs in
                let l = order[lhs.state] ?? 9
                let r = order[rhs.state] ?? 9
                if l != r { return l < r }
                return lhs.syncName.localizedStandardCompare(rhs.syncName) == .orderedAscending
            }
    }
}

extension RecoveryConfidenceItem {
    init(syncID: UUID, syncName: String, reports: [UUID: VerificationReport]) {
        self.syncID = syncID
        self.syncName = syncName
        self.report = reports[syncID]
    }
}

// MARK: - Full screen

struct RecoveryConfidenceView: View {
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    @ObservedObject private var runner = BackupVerificationRunner.shared

    /// Limit the screen to one sync. Nil shows every enabled sync, which is how
    /// it is reached from the dashboard badge.
    var syncID: UUID?

    private var items: [RecoveryConfidenceItem] {
        let all = RecoveryConfidence.items(syncs: syncManager.scheduledSyncs, reports: runner.reports)
        guard let syncID else { return all }
        return all.filter { $0.syncID == syncID }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header

                if items.isEmpty {
                    Text("There are no backups switched on, so there is nothing to test.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(items) { item in
                        RecoveryConfidenceRow(item: item)
                    }
                }

                explainer
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Recovery Confidence")
    }

    /// The one-sentence answer, before any per-sync detail. Written so that the
    /// worst case is the sentence you read first.
    private var header: some View {
        let untested = items.filter { $0.state == .untested }.count
        let broken = items.filter { $0.state == .failed || $0.state == .partial }.count
        let verified = items.filter { $0.state == .verified }.count

        let summary: String
        if broken > 0 {
            summary = String(localized: "\(broken) backup\(broken == 1 ? "" : "s") failed \(broken == 1 ? "its" : "their") last restore test. Until that is fixed, a restore from \(broken == 1 ? "it" : "them") cannot be relied on.")
        } else if untested > 0 && verified == 0 {
            summary = String(localized: "None of your backups have been tested yet. Running without errors is not the same as being restorable — a test downloads a sample of real files and compares them against what was backed up.")
        } else if untested > 0 {
            summary = String(localized: "\(verified) backup\(verified == 1 ? "" : "s") verified, \(untested) still untested.")
        } else {
            summary = String(localized: "Every backup that is switched on has been restored from and checked.")
        }

        return VStack(alignment: .leading, spacing: 6) {
            Text("Can you get your data back?")
                .font(.title3.weight(.semibold))
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var explainer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("How a restore test works")
                .font(.footnote.weight(.semibold))
            Text("Enter Space picks a spread of files — some from the newest backup, some from the oldest one it still has a record of, and some that were deleted or replaced long ago — downloads them to a temporary folder, compares each one against what was recorded when it was backed up, and then deletes the temporary folder. Nothing you own is written to or moved.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - One sync's row

struct RecoveryConfidenceRow: View {
    let item: RecoveryConfidenceItem

    @ObservedObject private var runner = BackupVerificationRunner.shared
    @State private var showsDetails = false
    /// Set the moment "Back up now" is pressed, so the pill stops inviting a
    /// second press while the sync spins up. Same treatment as the alert cards.
    @State private var justStartedBackup = false
    @StateObject private var ackGate = DestructiveTaskGate()

    /// The sync behind this row, when it still exists and is not already
    /// running. Nil hides the button — an action that cannot act is worse than
    /// no action at all.
    private var runnableSync: ScheduledSync? {
        guard !ScheduledSyncManager.shared.activeExecutions.contains(where: { $0.syncId == item.syncID })
        else { return nil }
        return ScheduledSyncManager.shared.scheduledSyncs.first { $0.id == item.syncID }
    }

    private var isVerifying: Bool { runner.runningSyncID == item.syncID }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: item.iconName)
                    .font(.footnote)
                    .foregroundStyle(item.accentColor)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.syncName)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(item.headline)
                        .font(.caption.weight(item.isQuiet ? .regular : .semibold))
                        .foregroundStyle(item.isQuiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(item.accentColor))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text(item.evidence)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(item.schedule)
                .font(.caption2)
                .foregroundStyle(.tertiary)

            if let cost = item.costLine {
                Text(cost)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            HStack(spacing: 8) {
                pill(
                    isVerifying ? "Verifying…" : "Verify now",
                    accent: item.accentColor,
                    enabled: !runner.isRunning
                ) {
                    Task { await runner.runDrill(syncID: item.syncID) }
                }

                if let report = item.report, !report.failedSamples.isEmpty {
                    // THE ANSWER TO "so what do I do about it?".
                    //
                    // This screen could say a backup was unverified, name the
                    // files, and then stop — which tells someone their data may
                    // not be recoverable and hands them nothing to do with
                    // that. The remedy for a file that came back wrong or would
                    // not come back at all IS to run the backup again: the sync
                    // re-reads the source and re-uploads what no longer matches.
                    // It is the same action the alert cards already offer, and
                    // the reason this screen exists is to be acted on.
                    if let sync = runnableSync {
                        pill(justStartedBackup ? "Backing up…" : "Back up now",
                             accent: item.accentColor,
                             enabled: !justStartedBackup) {
                            ackGate.run(destructive: sync.syncType.isDestructive) {
                                ScheduledSyncManager.shared.executeSyncManually(sync)
                                withAnimation(.easeOut(duration: 0.2)) { justStartedBackup = true }
                            }
                        }
                    }
                    pill(showsDetails ? "Hide details" : "See details", accent: item.accentColor, enabled: true) {
                        withAnimation(.easeInOut(duration: 0.18)) { showsDetails.toggle() }
                    }
                }
            }
            .padding(.top, 2)

            if showsDetails, let report = item.report {
                // The files themselves, named. "Verification failed" with no
                // detail is not actionable, and the whole point of keeping the
                // per-sample error string is that it can be shown here.
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(report.failedSamples) { sample in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(sample.path)
                                .font(.caption2.monospaced())
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text("Version of \(RecoveryConfidenceItem.date(sample.capturedAt))"
                                 + (sample.error.map { " — \($0)" } ?? ""))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        // One background, one border. The row is the card; nothing inside it
        // draws another.
        // Same chrome as every other banner — this used to roll its own radius
        // and hairline, so the recovery row was visibly a different component
        // sitting in the same stack. See `BannerMetrics`.
        .background {
            BackupHealthCardBackground(accentColor: item.accentColor)
                .opacity(item.isQuiet ? 0.55 : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(item.syncName). \(item.headline)"))
        .accessibilityHint(Text(item.evidence))
        .destructiveTaskGate(ackGate)
    }

    /// The project's glass pill: a capsule tinted with the row's accent, no
    /// second background behind it and no border of its own.
    @ViewBuilder
    private func pill(_ title: String, accent: Color, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Capsule().fill(accent.opacity(0.22)))
                .foregroundStyle(accent)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}

// MARK: - Dashboard badge

/// Compact single-row form for embedding in the dashboard next to the existing
/// backup-health banner. Must be quiet when everything is verified and
/// prominent when it is not.
/// Identifier for the macOS Recovery Confidence window scene, shared between
/// the scene declaration in `EnterSpaceApp` and the badge that opens it so the
/// Persists "I have seen this and want it gone" for the Recovery Confidence
/// badge on the Home tab.
///
/// Separate from `BackupHealthSnooze` because the two answer different
/// questions. A snooze is time-based — 14 days, then the nudge returns whether
/// or not anything changed. This one is STATE-based: the badge reports the
/// current recovery situation, so the honest thing is to keep it hidden for
/// exactly as long as that situation holds, and speak again when it changes.
///
/// Cleared by Settings → Reset Dismissed Banners, alongside the snoozes, so
/// there is one discoverable way back for every banner on the dashboard.
enum RecoveryConfidenceBadgeDismissal {

    private static let storageKey = "RecoveryConfidenceBadgeDismissedSignature"

    static func dismiss(signature: String) {
        UserDefaults.standard.set(signature, forKey: storageKey)
    }

    static func isDismissed(signature: String) -> Bool {
        UserDefaults.standard.string(forKey: storageKey) == signature
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

/// two can't drift.
enum RecoveryConfidenceWindow {
    static let id = "recovery-confidence-window"
}

struct RecoveryConfidenceBadge: View {
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    @ObservedObject private var runner = BackupVerificationRunner.shared
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    /// Matches `BackupHealthCard` / `BackupAlertCard`: false when the host
    /// supplies the card background (an iOS List row), so the badge never draws
    /// a second one inside the first.
    var drawsOwnBackground: Bool = true

    @State private var isPresented = false

    /// Bumped to force a re-read of the dismissal store, which lives in
    /// UserDefaults and therefore publishes nothing on its own. Also bumped by
    /// the Reset Dismissed Banners notification so the badge returns instantly
    /// rather than on the next relaunch.
    @State private var dismissalRefresh = 0

    private var items: [RecoveryConfidenceItem] {
        RecoveryConfidence.items(syncs: syncManager.scheduledSyncs, reports: runner.reports)
    }

    /// The worst state across every enabled sync — the badge speaks for the
    /// weakest link, because that is the one that decides whether a restore
    /// works.
    private var worst: RecoveryConfidenceItem? { items.first }

    /// Nothing to say when there are no enabled syncs at all. `BackupHealth`
    /// already owns the "you have no backups" conversation and two components
    /// saying it at once reads as a bug.
    static func isVisible(syncs: [ScheduledSync], reports: [UUID: VerificationReport]) -> Bool {
        syncs.contains { $0.isEnabled }
    }

    /// What the ✕ is dismissing, so that dismissing one thing cannot silence a
    /// different one later.
    ///
    /// The badge speaks for the WEAKEST link, so a bare "hidden" flag would let
    /// "Recovery verified" be dismissed today and keep a real failure hidden
    /// tomorrow — the badge would go quiet exactly when it finally had
    /// something worth saying. Keying on the worst state PLUS the syncs
    /// currently in it means the dismissal survives recomputes and app launches
    /// but expires the moment the situation actually changes.
    private var dismissalSignature: String? {
        guard let worst else { return nil }
        let rank: String
        switch worst.state {
        case .failed:   rank = "failed"
        case .partial:  rank = "partial"
        case .untested: rank = "untested"
        case .verified: rank = "verified"
        }
        let atWorst = items
            .filter { $0.state == worst.state }
            .map(\.syncID.uuidString)
            .sorted()
            .joined(separator: ",")
        return "\(rank):\(atWorst)"
    }

    private var summary: String {
        guard let worst else { return "" }
        let verified = items.filter { $0.state == .verified }.count
        switch worst.state {
        case .failed, .partial:
            return "\(worst.syncName) failed its restore test"
        case .untested:
            let untested = items.filter { $0.state == .untested }.count
            return untested == items.count
                ? "No backup has been restore-tested yet"
                : "\(untested) backup\(untested == 1 ? "" : "s") not restore-tested"
        case .verified:
            return "Recovery verified — \(verified) backup\(verified == 1 ? "" : "s") "
                + "restored and checked"
        }
    }

    var body: some View {
        Group {
            // `dismissalRefresh` is read here, inside body, so SwiftUI tracks it
            // and re-evaluates when the ✕ or a reset bumps it.
            let dismissed = dismissalRefresh >= 0
                && dismissalSignature.map(RecoveryConfidenceBadgeDismissal.isDismissed) == true
            if let worst, !dismissed {
                HStack(spacing: 0) {
                Button {
                    isPresented = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: worst.iconName)
                            .font(.footnote)
                            .foregroundStyle(worst.accentColor)
                            .frame(width: 16, height: 16)

                        Text(summary)
                            .font(.footnote.weight(worst.isQuiet ? .regular : .medium))
                            .foregroundStyle(worst.isQuiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let date = worst.verifiedAt, worst.isQuiet {
                            Text(RecoveryConfidenceItem.date(date))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, drawsOwnBackground ? 10 : 0)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Background lives on the enclosing HStack now (see below) so
                // it spans the ✕ as well. Quiet-when-verified still means
                // literally no card: a verified backup earns one grey line.
                .accessibilityLabel(Text(summary))
                .accessibilityHint(Text("Opens Recovery Confidence, which shows what has been restored and when."))
                #if os(macOS)
                // Opened as a real window (see the scene in EnterSpaceApp). A
                // sheet was wrong for this content: it clipped to the parent
                // window with no title bar and no resize, so anything past the
                // first couple of syncs was unreachable.
                .onChange(of: isPresented) { _, nowPresented in
                    guard nowPresented else { return }
                    isPresented = false
                    openWindow(id: RecoveryConfidenceWindow.id)
                }
                #else
                .sheet(isPresented: $isPresented) {
                    NavigationStack { RecoveryConfidenceView() }
                }
                #endif

                // OUTSIDE the Button on purpose. Nesting a control inside a
                // Button's label makes the whole row swallow the tap on iOS,
                // which is how a ✕ ends up looking present but dead.
                //
                // The badge had no dismiss at all: it rendered whenever any
                // sync was enabled, so the one card on the dashboard that is
                // often just good news ("Recovery verified") could never be
                // cleared. A surface you cannot clear is one you stop reading,
                // which is the failure mode this dashboard keeps guarding
                // against.
                BannerDismissButton(
                    accessibilityLabel: worst.isQuiet
                        ? "Hide the recovery status"
                        : "Hide this until the recovery status changes",
                    action: {
                        if let signature = dismissalSignature {
                            RecoveryConfidenceBadgeDismissal.dismiss(signature: signature)
                            dismissalRefresh += 1
                        }
                    }
                )
                .padding(.trailing, drawsOwnBackground ? 10 : 0)
                }
                .background {
                    // Card background moved out to the HStack so it spans the
                    // ✕ too; on the Button alone it stopped at the chevron and
                    // left the ✕ sitting outside the card.
                    if drawsOwnBackground && !worst.isQuiet {
                        BackupHealthCardBackground(accentColor: worst.accentColor)
                    }
                }
                // Reset Dismissed Banners must bring this back like every other
                // banner, and immediately rather than at next launch.
                .onReceive(NotificationCenter.default.publisher(for: .backupHealthBannersReset)) { _ in
                    dismissalRefresh += 1
                }
            }
        }
    }
}

#if DEBUG
struct RecoveryConfidence_Previews: PreviewProvider {
    private static func report(_ outcome: VerificationReport.Outcome) -> VerificationReport {
        let now = Date()
        let samples = (0..<25).map { index in
            VerificationSample(
                path: "Documents/Report-\(index).pdf",
                capturedAt: now.addingTimeInterval(-Double(index) * 86_400),
                sourceFs: "b2:Backup/Home/Documents/Report-\(index).pdf",
                expectedSize: 1024,
                actualSize: outcome == .passed || index > 2 ? 1024 : 0,
                integrity: outcome == .passed || index > 2 ? .matched : .failed,
                error: outcome == .passed || index > 2 ? nil
                    : "The file is listed in the backup but the destination returned “object not found”."
            )
        }
        return VerificationReport(
            syncID: UUID(), syncName: "Home → B2", startedAt: now.addingTimeInterval(-90),
            finishedAt: now, samples: samples,
            oldestVerifiedInstant: now.addingTimeInterval(-170 * 86_400),
            bytesTransferred: 41_233_920, outcome: outcome)
    }

    static var previews: some View {
        VStack(alignment: .leading, spacing: 10) {
            RecoveryConfidenceRow(item: RecoveryConfidenceItem(
                syncID: UUID(), syncName: "Home → B2", report: report(.passed)))
            RecoveryConfidenceRow(item: RecoveryConfidenceItem(
                syncID: UUID(), syncName: "iCloud — Ark (App Data)", report: report(.partial)))
            RecoveryConfidenceRow(item: RecoveryConfidenceItem(
                syncID: UUID(), syncName: "Photos — Offsite", report: nil))
        }
        .padding()
        .previewLayout(.sizeThatFits)
    }
}
#endif
