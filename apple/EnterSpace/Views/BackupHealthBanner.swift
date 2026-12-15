//
//  BackupHealthBanner.swift
//  Enter Space
//
//  Dashboard banner that surfaces BackupHealth recommendations as a stack of
//  cards at the top of the Home tab. One card per recommendation.
//
//  Visual language:
//    - critical → red accent
//    - warning  → orange accent
//    - info     → blue accent
//
//  Each card has a leading icon, headline, two-line body, primary CTA, and a
//  dismiss button (snoozes for 14 days). Tapping the body row also fires the CTA
//  so the whole card is a single hit target on touch devices.
//
//  Layout deliberately matches `macOSStatusSection` / iOS list-section feel so
//  the banner blends with the existing dashboard rather than feeling bolted on.
//
//  ALERTS vs RECOMMENDATIONS
//  -------------------------
//  `BackupWatchdog.activeAlerts` render ABOVE the recommendations, in the same
//  card idiom, because they answer a different question. A recommendation says
//  "you could be safer"; an alert says "a backup you already set up is not
//  happening". Mixing them into one list would let the second kind be read as
//  the first — which is exactly the mistake this app already made once by
//  showing stale-sync detection as just another snoozeable nudge.
//
//  Two consequences in the code below:
//    - alert cards have NO ✕. Dismissing lives inside the expanded card as a
//      labelled action, so the user knows what it does before doing it — but it
//      DOES dismiss: the card goes away, and returns only if the condition
//      worsens or clears and recurs.
//    - recommendation cards hide their ✕ when `isSnoozeable == false` (the
//      watchdog-backed criticals). See BackupHealth.swift's header.
//

import SwiftUI

// MARK: - Public host view

/// Drop-in view that owns its own BackupHealth state.
///
/// Place at the TOP of the Home tab. It self-renders nothing when no
/// visible recommendations exist, so wrapping it in `if` is unnecessary.
struct BackupHealthBannerSection: View {
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    // RcloneManager is provided via .environmentObject from EnterSpaceApp — there is
    // no shared singleton. The host (ContentView) already has it in environment.
    @EnvironmentObject private var rcloneManager: RcloneManager
    /// Watchdog alerts re-render the banner as they appear and clear.
    @ObservedObject private var watchdog = BackupWatchdog.shared

    /// Recompute whenever scheduledSyncs or remotes change.
    /// We compute on every body re-render — the work is trivial (string lookups
    /// over a handful of entries) so caching isn't worth the invalidation logic.
    private var health: BackupHealth {
        BackupHealth.compute(
            syncs: syncManager.scheduledSyncs,
            remotes: rcloneManager.remotes,
            alerts: watchdog.activeAlerts
        )
    }

    /// Fired when the user taps a recommendation's CTA. The host (ContentView)
    /// routes to the appropriate existing flow — see ScheduledSyncView's
    /// HomeBackupTemplate path for the pattern.
    var onAction: (BackupHealthRecommendation) -> Void

    /// State tick that bumps when a snooze happens, so the body recomputes
    /// visibleRecommendations without us having to subscribe to UserDefaults.
    @State private var snoozeTick = 0

    /// The recommendations the user should currently see, gated on data
    /// readiness. Exposed so the iOS host can iterate them as individual List
    /// rows (see `BackupHealthBannerRows`) while macOS keeps the stacked-card
    /// layout below.
    private var visibleRecommendations: [BackupHealthRecommendation] {
        let dataReady = syncManager.hasAttemptedInitialLoad
            && rcloneManager.hasAttemptedRemotesLoad
        return dataReady ? health.visibleRecommendations : []
    }

    /// Snooze a recommendation and replay the recompute animation. Shared by
    /// the macOS stacked-card body and the iOS per-row host.
    fileprivate func snooze(_ rec: BackupHealthRecommendation) {
        BackupHealthBannerSection.dismiss(rec, health: health, watchdog: watchdog)
        withAnimation(.easeOut(duration: 0.2)) {
            snoozeTick &+= 1
        }
    }

    /// Make the ✕ mean the same thing on every card.
    ///
    /// A recommendation promoted from a watchdog alert is deliberately NOT
    /// snoozeable — `visibleRecommendations` ignores snooze records for those,
    /// so writing one and calling it dismissed produced a card that came
    /// straight back on the next recompute. The card therefore hid its ✕
    /// entirely, which is how the dashboard ended up with banners that could
    /// not be closed at all.
    ///
    /// Now the ✕ acknowledges the alerts behind the card — the same thing the
    /// expanded "Stop notifying me" button does — and only falls back to a
    /// snooze for the advisory cards that have no alert behind them.
    static func dismiss(_ rec: BackupHealthRecommendation,
                        health: BackupHealth,
                        watchdog: BackupWatchdog) {
        let backing = health.alertIDs(for: rec)
        for id in backing { watchdog.acknowledge(alertID: id) }
        if backing.isEmpty { BackupHealthSnooze.snooze(rec) }
    }

    var body: some View {
        // macOS / non-List host: draw the banner as a stack of self-backed
        // cards. (The iOS Home List uses `BackupHealthBannerRows` instead, so
        // each card can be a real List row whose rounded card is supplied via
        // `.listRowBackground` — that fills the exact same frame the system
        // gives every other section card, guaranteeing edge alignment.)
        //
        // Wait for BOTH the sync load AND the remotes load before computing.
        //   - syncs load empty pre-load → .noBackupAtAll would briefly fire
        //   - remotes load empty pre-load → encryption check would surface
        //     "destination not encrypted" briefly when destinations actually
        //     resolve to crypts
        // Gating here keeps the banner truly stable: it appears once the
        // underlying data has had a chance to settle, not every popover open.
        let visible = visibleRecommendations
        // ONE CARD PER CONCERN. Six of the eight watchdog alert kinds are
        // promoted into a recommendation by `BackupHealth.compute`, and this
        // used to draw the raw alert as well — so a sync that had never run
        // produced a `BackupAlertCard` AND a `BackupHealthCard` saying the same
        // thing, one of them without a ✕. Only the alerts nothing speaks for
        // still get their own card.
        let alerts = health.unpromotedAlerts(from: watchdog.activeAlerts)
        // The recovery badge shows whenever there is any enabled sync at all —
        // including when nothing is wrong, because "verified on <date>" is the
        // one line on this dashboard that is EVIDENCE rather than an absence of
        // complaints. It is deliberately quiet in that case (see the badge).
        let showsRecoveryBadge = RecoveryConfidenceBadge.isVisible(
            syncs: syncManager.scheduledSyncs,
            reports: BackupVerificationRunner.shared.reports
        )
        Group {
        if !visible.isEmpty || !alerts.isEmpty || showsRecoveryBadge {
            VStack(spacing: 8) {
                // Alerts first, and unconditionally — they don't wait on the
                // remotes load the way the recommendations do, because the
                // watchdog has already done its own gating and an alert is
                // never a transient artefact of half-loaded state.
                ForEach(alerts) { alert in
                    BackupAlertCard(alert: alert)
                }
                ForEach(visible) { rec in
                    BackupHealthCard(
                        recommendation: rec,
                        onAction: { onAction(rec) },
                        onDismiss: { snooze(rec) }
                    )
                }
                // Last, and last on purpose: alerts and recommendations are
                // things to DO, the recovery badge is a statement of fact about
                // what has been proven. Putting evidence above open problems
                // would let a green line read as an all-clear.
                if showsRecoveryBadge {
                    RecoveryConfidenceBadge()
                }
            }
            // Bug C: horizontal alignment with the home content cards is now
            // driven by the host row's `.listRowInsets` (20pt leading/trailing,
            // matching the inset-grouped section cards). Adding `.padding(
            // .horizontal)` here on top of that pushed the banner's rounded
            // card 16pt narrower than the cards, so its edges never lined up.
            // Keep only the vertical breathing room.
            .padding(.bottom, 4)
            .id(snoozeTick) // ensures animations replay cleanly on snooze
        }
        }
        // Observe "all banners reset" pings (posted by Advanced Settings →
        // Reset Dismissed Banners) so a previously-snoozed banner reappears
        // without the user having to leave-and-return to the Home tab.
        .onReceive(NotificationCenter.default.publisher(for: .backupHealthBannersReset)) { _ in
            withAnimation(.easeIn(duration: 0.25)) {
                snoozeTick &+= 1
            }
        }
    }
}

extension Notification.Name {
    /// Posted when the user resets all dismissed banner snoozes from
    /// Advanced Settings. BackupHealthBannerSection observes this and
    /// bumps its recompute tick so the banners reappear immediately.
    static let backupHealthBannersReset = Notification.Name("backupHealthBannersReset")
}

// MARK: - Individual card

struct BackupHealthCard: View {
    let recommendation: BackupHealthRecommendation
    var onAction: () -> Void
    var onDismiss: () -> Void

    /// When true (macOS / non-List hosts) the card draws its own rounded
    /// material + accent border. When false (iOS Home List) the host supplies
    /// that background via `.listRowBackground` so the card lines up exactly
    /// with the system inset-grouped section cards — see `BackupHealthBannerRows`.
    var drawsOwnBackground: Bool = true

    /// Collapsed by default — single-line row with icon + title + chevron + ✕.
    /// Tap the row to expand and reveal the full description PLUS the action
    /// button beneath it. Tap again to collapse; tap the dismiss ✕ to snooze.
    @State private var isExpanded: Bool

    /// `startsExpanded` is a testability seam (a tap is what expands a card in the app).
    init(recommendation: BackupHealthRecommendation,
         onAction: @escaping () -> Void,
         onDismiss: @escaping () -> Void,
         drawsOwnBackground: Bool = true,
         startsExpanded: Bool = false) {
        self.recommendation = recommendation
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.drawsOwnBackground = drawsOwnBackground
        _isExpanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // ─── Collapsed row (always visible) ───────────────────────
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: recommendation.iconName)
                    .font(.footnote)
                    .foregroundStyle(accentColor)
                    .frame(width: 16, height: 16)

                // title/detail/cta are produced via String(localized:) in
                // BackupHealthRecommendation so they arrive already localized.
                Text(recommendation.title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))

                // EVERY card closes. This used to hide the ✕ on the
                // watchdog-backed criticals, reasoning that a 14-day snooze on
                // "your backup is not running" is a 14-day hole in the user's
                // data. The reasoning was right; hiding the control was not —
                // it left banners on the dashboard with no way to close them,
                // and a surface you cannot clear is one you stop reading.
                //
                // The ✕ now acknowledges the alert behind the card instead of
                // snoozing it (see `BackupHealthBannerSection.dismiss`), so it
                // returns if the condition worsens, or clears and recurs.
                BannerDismissButton(
                    accessibilityLabel: recommendation.isSnoozeable
                        ? "Dismiss this recommendation for 14 days"
                        : "Stop notifying me about this",
                    action: onDismiss
                )
            }
            // Inner horizontal padding only when we draw our own card. As a
            // List row the system already insets row content to the card edge,
            // so we let the content sit flush with the other section cards.
            .padding(.horizontal, drawsOwnBackground ? BannerMetrics.hInset : 0)
            .padding(.vertical, BannerMetrics.vInset)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isExpanded.toggle()
                }
            }

            // ─── Expanded body ────────────────────────────────────────
            // Full detail text + CTA button BENEATH the text (per user pref).
            // The button doesn't fight for horizontal space with the explainer,
            // so neither truncates.
            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(recommendation.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button(action: onAction) {
                        Text(recommendation.ctaLabel)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(accentColor.opacity(0.22)))
                            .foregroundStyle(accentColor)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, drawsOwnBackground ? BannerMetrics.hInset : 0)
                .padding(.bottom, BannerMetrics.bottomInset)
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        // Self-drawn card (macOS / non-List hosts only). On the iOS Home List
        // the host paints this same rounded material + accent border as the
        // row's `.listRowBackground`, so the card frame matches the system
        // section cards exactly instead of a hand-tuned inset.
        .background {
            if drawsOwnBackground {
                BackupHealthCardBackground(accentColor: accentColor)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(recommendation.title))
        .accessibilityHint(Text(recommendation.detail))
        .accessibilityAddTraits(.isButton)
    }

    private var accentColor: Color {
        BackupHealthCard.accentColor(for: recommendation.severity)
    }

    /// Accent color for a recommendation's severity. Shared so the iOS host can
    /// paint a matching `.listRowBackground` border for each per-recommendation
    /// row without re-deriving the mapping.
    static func accentColor(for severity: BackupHealthRecommendation.Severity) -> Color {
        switch severity {
        case .critical: return .red
        case .warning:  return .orange
        case .info:     return .accentColor
        }
    }
}

// MARK: - Watchdog alert card

/// One `BackupAlert`, in the same card idiom as `BackupHealthCard` so the two
/// read as one banner rather than two bolted-together features.
///
/// Differences from a recommendation card, all deliberate:
///   - no ✕. The way out is a labelled action inside the expanded card, not an
///     unlabelled glyph — the user should know what dismissing does before
///     they do it.
///   - critical alerts start EXPANDED. A row that just says "‘Home’ has never
///     run" with the explanation folded away is how the old banner managed to
///     be technically-correct and practically-invisible at the same time.
///   - dismissing REMOVES the card. This originally kept the row on screen,
///     dimmed, reasoning that acknowledging isn't fixing. That was wrong in
///     practice: a banner you can't clear is just a different flavour of
///     nagging, and a surface you can't clear is a surface you stop reading.
///     The condition returns if it gets worse, or if it clears and recurs —
///     see `BackupWatchdog.adoptLedgerState`.
struct BackupAlertCard: View {
    let alert: BackupAlert
    var drawsOwnBackground: Bool = true

    @ObservedObject private var watchdog = BackupWatchdog.shared
    @State private var isExpanded: Bool
    /// Set the moment Run it now is pressed, so the button reads "Started"
    /// rather than inviting a second press while the sync spins up.
    @State private var justStarted = false
    @StateObject private var ackGate = DestructiveTaskGate()

    init(alert: BackupAlert, drawsOwnBackground: Bool = true) {
        self.alert = alert
        self.drawsOwnBackground = drawsOwnBackground
        _isExpanded = State(initialValue: alert.severity == .critical)
    }


    /// The sync this alert is about, when it still exists and is not already
    /// running. Nil hides the button — an action that cannot act is worse than
    /// no action at all.
    private var runnableSync: ScheduledSync? {
        guard let id = alert.syncID else { return nil }
        guard !ScheduledSyncManager.shared.activeExecutions.contains(where: { $0.syncId == id }) else {
            return nil
        }
        return ScheduledSyncManager.shared.scheduledSyncs.first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: alert.iconName)
                    .font(.footnote)
                    .foregroundStyle(accentColor)
                    .frame(width: 16, height: 16)

                Text(alert.title)
                    .font(.footnote.weight(alert.severity == .critical ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))

                // Same control, same place, same behaviour as every other
                // banner. It used to be reachable only by expanding the card
                // and finding "Stop notifying me", which is a dismiss the user
                // has to go looking for.
                BannerDismissButton(
                    accessibilityLabel: "Stop notifying me about this"
                ) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        watchdog.acknowledge(alertID: alert.id)
                    }
                }
            }
            .padding(.horizontal, drawsOwnBackground ? BannerMetrics.hInset : 0)
            .padding(.vertical, BannerMetrics.vInset)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    Text(alert.body)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                    // RUN IT NOW.
                    //
                    // Every one of these alerts is about a backup that has not
                    // run, or has not run recently enough, and the body says
                    // "open it and run it once while you watch". Making the
                    // user go and find the sync to do that is the app knowing
                    // exactly what needs doing and refusing to offer it.
                    //
                    // Only shown when the alert names a sync that still exists
                    // and is not already running — a button that cannot act is
                    // worse than no button.
                    if let sync = runnableSync {
                        Button {
                            ackGate.run(destructive: sync.syncType.isDestructive) {
                                ScheduledSyncManager.shared.executeSyncManually(sync)
                                withAnimation(.easeOut(duration: 0.2)) { justStarted = true }
                            }
                        } label: {
                            Text(justStarted ? "Started" : "Run it now")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(accentColor.opacity(justStarted ? 0.12 : 0.35)))
                                .foregroundStyle(accentColor)
                        }
                        .buttonStyle(.plain)
                        .disabled(justStarted)
                        .accessibilityHint("Starts this backup now so you can watch where it gets to.")
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            watchdog.acknowledge(alertID: alert.id)
                        }
                    } label: {
                        Text("Stop notifying me")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(accentColor.opacity(0.22)))
                            .foregroundStyle(accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Dismisses this and stops notifying you about it. It comes back only if the problem gets worse, or if it clears and happens again.")
                    }
                }
                .padding(.horizontal, drawsOwnBackground ? BannerMetrics.hInset : 0)
                .padding(.bottom, BannerMetrics.bottomInset)
                .padding(.top, 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background {
            if drawsOwnBackground {
                BackupHealthCardBackground(accentColor: accentColor)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(alert.title))
        .accessibilityHint(Text(alert.body))
        .destructiveTaskGate(ackGate)
    }

    private var accentColor: Color { BackupAlertCard.accentColor(for: alert.severity) }

    /// Same palette as the recommendation cards — one visual language for one
    /// banner. Shared so the iOS List host can paint a matching row background.
    static func accentColor(for severity: BackupAlert.Severity) -> Color {
        switch severity {
        case .critical: return .red
        case .warning:  return .orange
        case .info:     return .accentColor
        }
    }
}

// MARK: - Shared card background

/// The rounded material + accent border that visually distinguishes a backup
/// health card. Drawn inline by `BackupHealthCard` on macOS, and supplied as a
/// row's `.listRowBackground` on the iOS Home List so it fills the same frame
/// as every other inset-grouped section card (guaranteeing edge alignment).
struct BackupHealthCardBackground: View {
    let accentColor: Color

    var body: some View {
        RoundedRectangle(cornerRadius: BannerMetrics.cornerRadius, style: .continuous)
            // A TINT, AND ONLY A TINT. Every card used to be material behind a
            // 1px accent stroke, which reads as a thin glowing outline rather
            // than a card and shows every seam where two cards stack. A leading
            // accent bar replaced it and was no better — it drew a second edge
            // on a card that already has one. Severity is carried by the wash
            // and the icon, which is enough.
            .fill(.regularMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: BannerMetrics.cornerRadius, style: .continuous)
                    .fill(accentColor.opacity(0.10))
            )
    }
}

// MARK: - Shared banner metrics

/// One source of truth for banner geometry.
///
/// Reported as: banners with "weird some corners are different radius from
/// others or some banners are different sizes than others". They were: the
/// collapsed header inset at 10pt against a 12pt expanded body, a corner radius
/// hardcoded separately in three files, and the recovery badge rolling its own.
/// Anything that draws a banner reads its numbers from here.
enum BannerMetrics {
    /// Matches the iOS inset-grouped section card, so a banner sitting above
    /// the Home list's other cards has the same silhouette.
    static let cornerRadius: CGFloat = 12
    static let hInset: CGFloat = 12
    static let vInset: CGFloat = 8
    static let bottomInset: CGFloat = 10
    /// Every banner row is at least this tall, so a one-line card and a
    /// two-line card do not read as two different components.
    static let minRowHeight: CGFloat = 34
}

// MARK: - Shared dismiss control

/// The ✕ every banner uses.
///
/// A single control so the hit target, inset and weight cannot drift between
/// card types — and so "every banner has a close button" is enforced by there
/// being one button to place rather than by each card remembering to.
struct BannerDismissButton: View {
    var accessibilityLabel: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                // A 3pt pad made this a ~14pt target, well under the 44pt
                // minimum — part of why dismiss felt unreliable on iOS rather
                // than merely absent.
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(accessibilityLabel))
    }
}

// MARK: - iOS List host (per-recommendation rows)

/// iOS Home-tab host that emits ONE List row per visible recommendation.
///
/// Why a dedicated host instead of `BackupHealthBannerSection`'s VStack: on the
/// inset-grouped Home `List`, every other section's card background is laid out
/// by the system to fill the section's row frame. By rendering each card as a
/// real List row and supplying its rounded card via `.listRowBackground`, the
/// banner's card gets that *same* system frame — so its left/right edges line
/// up with the Scheduled Syncs / Favorites / Data Usage cards instead of a
/// hand-tuned `.listRowInsets` that could never reliably match.
///
/// Place the rows directly inside a `Section { ... }` in the Home List.
struct BackupHealthBannerRows: View {
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    @EnvironmentObject private var rcloneManager: RcloneManager
    @ObservedObject private var watchdog = BackupWatchdog.shared

    var onAction: (BackupHealthRecommendation) -> Void

    @State private var snoozeTick = 0

    /// Computed once and shared by `visible` and `alerts` — the two used to
    /// call `compute` independently, which is both wasted work and a chance for
    /// them to disagree about what had been promoted.
    private var health: BackupHealth {
        BackupHealth.compute(
            syncs: syncManager.scheduledSyncs,
            remotes: rcloneManager.remotes,
            alerts: watchdog.activeAlerts
        )
    }

    private var dataReady: Bool {
        syncManager.hasAttemptedInitialLoad && rcloneManager.hasAttemptedRemotesLoad
    }

    private var visible: [BackupHealthRecommendation] {
        dataReady ? health.visibleRecommendations : []
    }

    /// Only the alerts no recommendation already speaks for — same one-card-per
    /// -concern rule as the macOS host. See `BackupHealth.promotedAlertIDs`.
    private var alerts: [BackupAlert] {
        health.unpromotedAlerts(from: watchdog.activeAlerts)
    }

    var body: some View {
        // Alerts above recommendations, same rationale as the macOS host.
        ForEach(alerts) { alert in
            BackupAlertCard(alert: alert, drawsOwnBackground: false)
                .listRowBackground(
                    BackupHealthCardBackground(
                        accentColor: BackupAlertCard.accentColor(for: alert.severity)
                    )
                )
                .listRowSeparator(.hidden)
        }
        ForEach(visible) { rec in
            BackupHealthCard(
                recommendation: rec,
                onAction: { onAction(rec) },
                onDismiss: {
                    BackupHealthBannerSection.dismiss(rec, health: health, watchdog: watchdog)
                    withAnimation(.easeOut(duration: 0.2)) { snoozeTick &+= 1 }
                },
                drawsOwnBackground: false
            )
            // Supply the card as the row background so it fills the exact same
            // frame the system gives every other section card → edges align.
            .listRowBackground(
                BackupHealthCardBackground(
                    accentColor: BackupHealthCard.accentColor(for: rec.severity)
                )
            )
            .listRowSeparator(.hidden)
        }
        .onReceive(NotificationCenter.default.publisher(for: .backupHealthBannersReset)) { _ in
            withAnimation(.easeIn(duration: 0.25)) { snoozeTick &+= 1 }
        }
        // The recovery badge draws its own (conditional) card, so the row
        // background is cleared rather than painted — otherwise a verified
        // backup, which is meant to be one quiet grey line, would sit inside a
        // full section card and read as loudly as an unrun backup.
        if RecoveryConfidenceBadge.isVisible(
            syncs: syncManager.scheduledSyncs,
            reports: BackupVerificationRunner.shared.reports
        ) {
            RecoveryConfidenceBadge()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
    }
}

#if DEBUG
struct BackupHealthCard_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 8) {
            BackupHealthCard(
                recommendation: .noBackupAtAll(wizardPreviouslyCompleted: false),
                onAction: {},
                onDismiss: {}
            )
            BackupHealthCard(
                recommendation: .destinationNotEncrypted,
                onAction: {},
                onDismiss: {}
            )
            BackupHealthCard(
                recommendation: .iCloudDriveNotCovered,
                onAction: {},
                onDismiss: {}
            )
            BackupHealthCard(
                recommendation: .noOffsiteCopy,
                onAction: {},
                onDismiss: {}
            )
            BackupHealthCard(
                recommendation: .staleOrFailingSyncs(syncNames: ["Home — Uni", "iCloud — Offsite"]),
                onAction: {},
                onDismiss: {}
            )
            BackupAlertCard(
                alert: BackupAlert(
                    id: BackupAlert.makeID(kind: .neverRan, syncID: UUID()),
                    kind: .neverRan,
                    syncID: UUID(),
                    syncName: "iCloud — Ark (App Data)",
                    severity: .critical,
                    firstDetected: Date(),
                    lastDetected: Date(),
                    title: "‘iCloud — Ark (App Data)’ has never run",
                    body: "This backup was set up 3 months ago and has never started once, so nothing has been copied to its destination. Open it and tap Run Now — if it can't start, the error will name the folder permission or destination that needs fixing."
                )
            )
        }
        .padding()
        .previewLayout(.sizeThatFits)
    }
}
#endif
