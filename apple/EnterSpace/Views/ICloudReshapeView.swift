//
//  ICloudReshapeView.swift
//  Enter Space
//
//  The repair window in front of `ICloudDestinationReshape`.
//
//  WHAT THIS WINDOW USED TO BE, AND WHY IT ISN'T ANY MORE
//  -----------------------------------------------------
//  It showed the plan verbatim and nothing else: every individual move, "22
//  moves. 21 of them have NOT been measured", "Backend: s3", a "size not
//  measured" clause per line, and a checkbox per destination that a size
//  measurement invalidated so it had to be ticked again. That is an engineering
//  trace with a run button attached, and the owner's verdict on it was exact:
//
//      "this seems overly complex for something that to the user should be a
//       single repair button and a progress bar showing overall repair progress
//       to prevent the feeling of it being infinitely stuck and bring attention
//       to a failure if it occurs with instructions for the user to follow to
//       conduct a manual repair or at the very least cleanup fragments or
//       orphans"
//
//  So the default view is now: what will be repaired, one line each, and a
//  button. Everything else is one disclosure away.
//
//  ONE DECISION, NOT N
//  -------------------
//  There is one primary action. It repairs every destination that can be
//  repaired, in the order they were read, and it is the only thing the user has
//  to decide. The per-destination checkboxes are gone.
//
//  What did NOT change is the guarantee they were implementing. The executor
//  still refuses any plan whose fingerprint was not approved; what moved is the
//  moment of approval, from "tick each card, and tick it again after every
//  measurement" to "the plans on screen, at the instant the button is pressed".
//  A plan that changes after the press is still caught, by `execute`'s own
//  last-moment preflight, which is where that check always belonged.
//
//  Nothing auto-runs. Nothing runs at launch. Nothing runs from a migration.
//  Reading the destinations is still a separate, explicit, read-only step,
//  because the user should see what will be repaired before repairing it.
//
//  THE BAR IS DETERMINATE, AND THAT IS THE POINT
//  ---------------------------------------------
//  "prevent the feeling of it being infinitely stuck" is a requirement, not a
//  nicety, and it is satisfiable here because both numbers are known before the
//  first move: how many destinations, and how many steps each. So the bar has a
//  real fraction, the line under it says what is happening right now in the
//  user's words ("Moving Documents on Stronghold — 4 of 22"), and a second line
//  says where that sits in the whole job. See
//  `ICloudDestinationReshape.RepairSchedule`, which is pure and tested for
//  monotonicity — a bar that goes backwards is worse than no bar.
//
//  DETAIL ON DEMAND, NOT BY DEFAULT
//  --------------------------------
//  This moves the user's only offsite copy, so the full plan text — every move,
//  every path, the cost statement, the version-history paragraphs — must stay
//  reachable and must stay verbatim, because a curious user has to be able to
//  audit exactly what will happen. It lives behind "Show what will happen" per
//  destination. What is NOT behind a disclosure is the consequence the user
//  cannot see by looking at their files afterwards: the version-history summary
//  is stated once, in full sentences, above the button. (The old window
//  repeated all five history paragraphs per card, which is how it became a
//  document nobody read.)
//
//  FAILURE IS THE LOUDEST THING ON THE SCREEN
//  ------------------------------------------
//  A half-reshaped destination is the dangerous state, so the failure card names
//  the destination, the step, the step number, what the destination's state now
//  is, and what to do — with re-running the repair as remedy number one, because
//  resume is re-observation and it plans only the work that remains. Manual
//  instructions, naming both paths, follow it for the case where a second press
//  refuses.
//
//  DESTINATIONS THAT CAN'T BE REPAIRED GET ONE LINE
//  ------------------------------------------------
//  One line each, still visible, never dropped from the list — the user must
//  know that Ark and Arc were skipped and why. Their full trace is behind the
//  same disclosure as everybody else's.
//
//  WHY A DESTINATION IS CALLED WHAT THE USER CALLED IT
//  --------------------------------------------------
//  Every line is headlined by the SYNC NAME — "iCloud - Ark", "iCloud Drive —
//  Stronghold" — because that is what the person who made the backup calls it.
//  The rclone fs string is machine plumbing and stays as a tooltip and as a
//  line inside the details.
//

#if os(macOS)

import SwiftUI

/// Identifier for the macOS reshape window scene, shared between the scene
/// declaration in `EnterSpaceApp` and everything that opens it so the two
/// can't drift. Same convention as `RecoveryConfidenceWindow`.
enum ICloudReshapeWindow {
    static let id = "icloud-reshape-window"
}

struct ICloudReshapeView: View {

    @ObservedObject private var runner: ICloudReshapeRunner
    /// Supplied by the scene (EnterSpaceApp injects it). The runner needs the
    /// PARSED remotes to identify each destination's backend — the config text
    /// is encrypted on disk for anyone using a config password, and reading a
    /// type out of it then silently fails.
    @EnvironmentObject private var rcloneManager: RcloneManager

    /// Destinations whose full plan text the user has opened. Not persisted:
    /// a fresh read of the destinations is a fresh set of plans.
    @State private var expanded: Set<String> = []

    private var accent: Color { .orange }

    /// A readable measure. The window is resizable; beyond this the sentences
    /// turn into lines nobody tracks across.
    private let contentWidth: CGFloat = 720

    /// The shared runner in the app; a test hands in its own so the window can
    /// be shown in any state without touching a real destination.
    init(runner: ICloudReshapeRunner) {
        _runner = ObservedObject(wrappedValue: runner)
    }

    @MainActor init() {
        self.init(runner: .shared)
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    headerCard

                    if let failure = failure { failureCard(failure) }
                    // Shown for the whole repair, including the last-moment
                    // safety check before the first move and the verify-and-
                    // merge tail after the last one. Both are seconds of work
                    // with no operation attached, and a bar that vanishes for
                    // them is a bar that looks stuck.
                    if failure == nil, runner.phase != .finished,
                       let progress = runner.repairProgress {
                        repairProgressCard(progress)
                    }
                    if runner.isProbing { probeCard }
                    if let sizing = runner.sizing { sizingCard(sizing) }

                    if runner.phase == .finished { finishedCard }

                    if runner.phase != .idle && !runner.isProbing {
                        if runner.candidates.isEmpty {
                            emptyResultCard
                        } else {
                            // The plans on screen describe the destination as
                            // it was BEFORE the repair. Once it has run they
                            // are history, not an offer — showing them with a
                            // live Repair button would invite a second run
                            // against a layout that no longer exists.
                            if !repairable.isEmpty && runner.phase != .finished { repairCard }
                            if !skipped.isEmpty { skippedCard }
                        }
                    }

                    if !runner.log.isEmpty { logDisclosure }

                    // Pushes the footer to the bottom of a short window instead
                    // of leaving two-thirds of it visibly empty, and gets out
                    // of the way the moment the content is taller.
                    Spacer(minLength: 12)
                    footer
                }
                .padding(20)
                .frame(maxWidth: contentWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(minHeight: proxy.size.height, alignment: .top)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(minWidth: 520, minHeight: 380)
        // Deliberately the SAME words as the window scene in `EnterSpaceApp`
        // and the dashboard row that opens it. The action inside is now called
        // Repair; renaming the window to match would have to happen in all
        // three places at once or the user follows "Merge…" and arrives
        // somewhere called something else.
        .navigationTitle("Merge Split iCloud Backups")
    }

    // MARK: State the whole window reads from

    private var repairable: [ICloudReshapeRunner.Candidate] { runner.repairableCandidates }
    private var skipped: [ICloudReshapeRunner.Candidate] { runner.skippedCandidates }

    private var failure: ICloudDestinationReshape.RepairFailure? { runner.currentFailure }

    /// Nothing that reads a remote may start while something else is reading
    /// one: `DirectRcloneInterface` serialises every Go call onto one queue, so
    /// a second read would only queue behind the first while making the
    /// progress on screen ambiguous.
    private var busy: Bool { runner.isWorking }

    private var totalMoves: Int { repairable.reduce(0) { $0 + $1.plan.moveCount } }

    // MARK: Header

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.title3)
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Repair your split iCloud backups")
                        .font(.title3.weight(.semibold))
                    Text("Some destinations are backed up by two jobs — one for iCloud Drive and one for app "
                         + "data — because of how macOS hands out folder permissions, not because you asked for "
                         + "it. Repairing rearranges the folders already at the destination so one job can do "
                         + "both. Your files are moved within your storage; nothing is downloaded or deleted.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            controls

            if let next = nextStepLine {
                Text(next)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: accent) }
    }

    /// One primary action, and never a disabled one pretending to be a button.
    private var controls: some View {
        HStack(spacing: 10) {
            if busy {
                ProgressView().controlSize(.small)
                Text(runner.workingLabel)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                // Only a READ is cancellable. A repair in flight is resumable,
                // not cancellable, and the difference is deliberate.
                if runner.isProbing || runner.isSizing {
                    pill("Cancel", tint: .primary) { runner.cancel() }
                }
            } else if runner.phase == .idle || runner.phase == .finished {
                pill(runner.phase == .idle ? "Check my backups" : "Check again", tint: accent) { startCheck() }
            } else if failure != nil {
                // STILL no bare Repair button after a failure. The plans on
                // screen describe the destination as it was before the attempt,
                // and part of it has since moved — running them would re-issue
                // steps that already succeeded.
                //
                // Retry is not that button. It re-reads the destinations first
                // and only then continues, so what it runs is always a plan
                // built from the destination as it is now — and if the re-read
                // refuses, it stops there and shows the refusal. See
                // `ICloudReshapeRunner.retryAfterFailure`.
                pill("Retry", tint: .red) { Task { await runner.retryAfterFailure() } }
                pill("Check again", tint: .secondary) { startCheck() }
            } else if !repairable.isEmpty {
                // THE button.
                pill("Repair \(repairable.count) destination\(repairable.count == 1 ? "" : "s")", tint: .red) {
                    Task { await runner.repairAll() }
                }
                pill("Check again", tint: .secondary) { startCheck() }
                if repairable.contains(where: \.hasUnmeasuredMoves) {
                    pill("Measure sizes", tint: .blue) { Task { await runner.measureAllSizes() } }
                }
            } else {
                pill("Check again", tint: accent) { startCheck() }
            }

            Spacer(minLength: 0)

            if let probedAt = runner.lastProbedAt, !runner.isProbing {
                Text("Checked \(probedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func startCheck() {
        Task {
            await ensureRemotesLoaded()
            runner.knownRemotes = rcloneManager.remotes
            await runner.probe()
        }
    }

    /// Make sure the parsed remote list exists before the check runs.
    ///
    /// This is a `Window` of its own, and nothing about opening it guarantees
    /// that the main window ever ran — `loadRemotes()` is called from
    /// ContentView and its siblings, not from here. When the list is empty
    /// every backend type resolves to nothing, and the check refuses all five
    /// destinations with "doesn't know whether the ‘’ backend can move files",
    /// which is a statement about this window's own missing state dressed up
    /// as a fact about the user's storage.
    ///
    /// A password-protected `rclone.conf` closes the other door: the raw text
    /// is an encrypted blob, so the text parser cannot answer either. The
    /// parsed list is the only source that works, which makes loading it a
    /// precondition rather than an optimisation.
    private func ensureRemotesLoaded() async {
        guard rcloneManager.remotes.isEmpty else { return }
        rcloneManager.loadRemotes()
        for _ in 0..<40 {
            if !rcloneManager.remotes.isEmpty { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// One sentence about what happens next, in place of a disabled button
    /// pretending to be one.
    private var nextStepLine: String? { runner.nextStepLine }

    // MARK: The repair, in one card

    private var repairCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("What will be repaired")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text("\(totalMoves) folder\(totalMoves == 1 ? "" : "s") to move")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(repairable) { candidate in
                    destinationRow(candidate, tint: accent, icon: "arrow.triangle.merge")
                }
            }

            if repairable.contains(where: \.costIsUnmeasured) {
                // INFORMATION, not a gate. On these backends a move is a
                // server-side copy followed by a delete, so every byte is
                // genuinely re-written at the provider and genuinely billed —
                // the user should know that before pressing, and should not be
                // stopped from pressing until a size walk has run.
                calloutLine(
                    icon: "dollarsign.circle",
                    tint: .blue,
                    text: "One or more of these destinations charge for the data they move: their storage has no "
                        + "rename, so each folder is copied within the provider and the old copy deleted. Nothing "
                        + "is downloaded to this Mac, but every byte moved is re-written and billed there. Nobody "
                        + "has measured how many bytes that is — ‘Measure sizes’ will count them, and it changes "
                        + "none of the moves."
                )
            }

            calloutLine(
                icon: "clock.arrow.circlepath",
                tint: .secondary,
                text: "Your previous versions are not moved, merged or deleted — every old version stays exactly "
                    + "where it is and stays downloadable. What changes: after the first backup that follows, "
                    + "Time Portal stops finding pre-repair versions of iCloud Drive files, because the paths it "
                    + "indexes gain a folder level the old records don't have. App-data history is unaffected, "
                    + "and new history is recorded correctly from the first run onward."
            )
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: accent) }
    }

    // MARK: Destinations that can't be repaired

    private var skippedCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Not being repaired (\(skipped.count))")
                .font(.subheadline.weight(.semibold))
            VStack(alignment: .leading, spacing: 10) {
                ForEach(skipped) { candidate in
                    destinationRow(
                        candidate,
                        tint: candidate.plan.alreadyReshaped ? .green : .secondary,
                        icon: candidate.plan.alreadyReshaped ? "checkmark.circle.fill" : "hand.raised.fill"
                    )
                }
            }
            Text("Nothing was changed at any of these. They stay exactly as they were found.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: .secondary) }
    }

    /// One destination: a line, and the whole plan one click away. No card of
    /// its own — it lives inside one, so there is never a card inside a card.
    @ViewBuilder
    private func destinationRow(
        _ candidate: ICloudReshapeRunner.Candidate,
        tint: Color,
        icon: String
    ) -> some View {
        let key = candidate.plan.destinationKey
        let isOpen = expanded.contains(key)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.callout)
                    .foregroundStyle(tint)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.displayLine)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(secondaryLine(remote: remoteLabel(candidate),
                                       path: candidate.plan.destinationPath,
                                       onAnotherDevice: isOnAnotherDevice(candidate)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Button {
                    if isOpen { expanded.remove(key) } else { expanded.insert(key) }
                } label: {
                    Label(isOpen ? "Hide" : "Details", systemImage: isOpen ? "chevron.up" : "chevron.down")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(isOpen
                    ? "Hide the full plan for \(candidate.primaryName)"
                    : "Show the full plan for \(candidate.primaryName)"))
            }
            .help(key)

            if isOpen { planDetail(candidate, tint: tint) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(candidate.primaryName))
    }

    /// The plan itself, verbatim. This text and the operations that run come
    /// from the same value, so what is read is what happens. Set off by a rule
    /// rather than by a second card.
    private func planDetail(_ candidate: ICloudReshapeRunner.Candidate, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(tint.opacity(0.35))
                .frame(width: 2)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(ICloudDestinationReshape.render(candidate.plan).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if !candidate.preflightRefusals.isEmpty {
                    ForEach(Array(candidate.preflightRefusals.enumerated()), id: \.offset) { _, refusal in
                        Text(refusal.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if candidate.hasUnmeasuredMoves {
                    pill("Measure this one", tint: .blue, enabled: !busy) {
                        Task { await runner.measureSizes(for: candidate.plan.destinationKey) }
                    }
                }

                if candidate.willRun {
                    Text("What happens to your previous versions")
                        .font(.caption.weight(.semibold))
                    ForEach(Array(candidate.historyLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Progress

    /// The bar the whole redesign is for: determinate, across every destination
    /// and every step, with what is happening right now underneath it.
    private func repairProgressCard(_ progress: ICloudDestinationReshape.RepairProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Repairing \(progress.destinationName)")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text("destination \(progress.destinationNumber) of \(progress.destinationCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .tint(accent)

            Text(progress.headline)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text(progress.overallLine)
                .font(.caption)
                .foregroundStyle(.secondary)

            // PROGRESS INSIDE A STEP THAT HAS AN INSIDE
            //
            // A folder whose destination already exists cannot be relocated by
            // one provider-side rename, so it is merged a child at a time. That
            // is the resume case — the state a second press of Repair is always
            // in — and before this line it was eight hours of "Step 1 of 74"
            // with a stationary bar and no way to tell work from a hang.
            if let interior = progress.interiorLine {
                HStack(spacing: 8) {
                    ProgressView(value: Double(progress.childrenMoved ?? 0),
                                 total: Double(max(progress.childrenTotal ?? 1, 1)))
                        .progressViewStyle(.linear)
                        .tint(accent.opacity(0.7))
                        .frame(maxWidth: 180)
                    Text(interior)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                // The figure people actually want while something long runs:
                // how much has moved and how fast it is going. Worded to say
                // where the bytes are moving — at the provider, not through
                // this Mac — because "transferred" would imply the user's own
                // bandwidth is being spent.
                if let bytes = progress.interiorBytesLine {
                    Text(bytes)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let engine = progress.engineLine {
                    Text(engine)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text("This folder is being merged into one that already exists, so it moves an item at a time rather than in a single rename. The total climbs as sub-folders are opened — nothing is counted until it is known. Nothing is downloaded to this Mac.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // A SECOND ATTEMPT MUST LOOK LIKE ONE
            //
            // A step being retried holds the same position on the bar — that is
            // deliberate, and it is what keeps progress monotone — so without
            // this line a retry is indistinguishable from a step that has hung.
            // "prevent the feeling of it being infinitely stuck" is the stated
            // requirement for this window, and a silent 8-second backoff on a
            // step that already failed once is exactly that feeling.
            if let retryLine = progress.retryLine {
                calloutLine(
                    icon: "arrow.clockwise",
                    tint: accent,
                    text: retryLine + (progress.retryWaitLine.map { " — \($0)" } ?? "")
                        + " The destination is re-checked before anything is repeated, so a step that "
                        + "actually finished is never done twice."
                )
            }

            Text("Each folder is checked at its new location before the next one starts, so a large folder can "
                 + "sit on one step for a while. A step that fails for a passing reason — a dropped connection, "
                 + "a provider asking you to try later — is tried again a few seconds apart, up to three times, "
                 + "and says so above. If this is interrupted, nothing is lost — pressing Repair again picks up "
                 + "exactly where it stopped.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(progress.destinationName)
        .background { BackupHealthCardBackground(accentColor: accent) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text([progress.headline, progress.overallLine, progress.retryLine]
            .compactMap { $0 }
            .joined(separator: ". ") + "."))
    }

    /// The read pass. Still a row per destination — with five destinations and
    /// one of them minutes slower than the rest, a single spinner refuses to
    /// say which one to blame.
    private var probeCard: some View {
        let rows = runner.probeRows
        let finished = rows.filter(\.isFinished).count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Checking destination \(min(finished + 1, max(rows.count, 1))) of \(rows.count)")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }

            ProgressView(value: rows.isEmpty ? 0 : Double(finished) / Double(rows.count))
                .progressViewStyle(.linear)
                .tint(accent)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows) { row in
                    probeRow(row)
                }
            }

            Text("Nothing is changed by checking, so Cancel is always safe — it stops waiting straight away, even "
                 + "part-way through a destination.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: accent) }
    }

    private func probeRow(_ row: ICloudReshapeRunner.ProbeRow) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: row.stage.symbolName)
                .font(.callout)
                .foregroundStyle(probeTint(row))
                .frame(width: 18)
                .symbolEffect(.pulse, isActive: row.isActive)

            VStack(alignment: .leading, spacing: 1) {
                Text(row.syncName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(secondaryLine(remote: row.remoteLabel, path: row.destinationPath,
                                   onAnotherDevice: row.onAnotherDevice))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(row.detail)
                .font(.caption)
                .foregroundStyle(row.stage == .timedOut || row.stage == .notAttempted ? .primary : .secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 200, alignment: .trailing)
        }
        // The fs string is support-desk detail, not a headline. It stays one
        // hover away rather than shouting over the name the user chose.
        .help(row.destinationKey)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("\(row.syncName), \(row.detail)"))
    }

    private func probeTint(_ row: ICloudReshapeRunner.ProbeRow) -> Color {
        switch row.stage {
        case .readingTopLevel, .readingAppsFolder: return accent
        // Waiting in line is normal, not a problem: secondary, not a warning.
        case .queuedBehind: return .secondary
        case .planned: return .green
        case .timedOut: return .red
        case .notAttempted: return .yellow
        case .waiting, .cancelled, .skipped: return .secondary
        }
    }

    private func sizingCard(_ sizing: ICloudReshapeRunner.SizingProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Measuring folder \(min(sizing.completedMoves + 1, sizing.totalMoves)) of \(sizing.totalMoves)")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
            }
            ProgressView(value: sizing.totalMoves == 0
                         ? 0
                         : Double(sizing.completedMoves) / Double(sizing.totalMoves))
                .progressViewStyle(.linear)
                .tint(.blue)
            Text(sizing.currentPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("Measuring is optional and changes none of the moves. Nothing is changed by counting.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(sizing.destinationKey)
        .background { BackupHealthCardBackground(accentColor: .blue) }
    }

    private var finishedCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 4) {
                Text("Repaired")
                    .font(.subheadline.weight(.semibold))
                Text("Each destination was rearranged, checked at the destination, and its two backups combined "
                     + "into one. The combined backup is switched back on; the one it replaced is gone. Check "
                     + "again to see them in their new shape.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: .green) }
    }

    private var emptyResultCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.green)
            Text("No split iCloud backups were found. There is nothing here to repair.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: .green) }
    }

    // MARK: Failure

    /// Loud, specific, actionable — and at the TOP of the window, above the
    /// plans, because a half-repaired destination is the state that needs
    /// attention before anything else on this screen.
    private func failureCard(_ failure: ICloudDestinationReshape.RepairFailure) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(failure.headline)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(.red)

            Text(failure.reason)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Where this destination stands now")
                    .font(.caption.weight(.semibold))
                ForEach(Array(failure.state.enumerated()), id: \.offset) { _, line in
                    Text("• \(line)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("What to do")
                    .font(.caption.weight(.semibold))
                ForEach(Array(failure.remedies.enumerated()), id: \.offset) { index, line in
                    Text("\(index + 1). \(line)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if !busy {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        // ONE press, not two. Re-reads the destination as it is
                        // now and then carries on with only the work that is
                        // left — and stops, showing the reason, if that read
                        // refuses this destination.
                        pill("Retry", tint: .red) { Task { await runner.retryAfterFailure() } }
                        pill("Check again", tint: .secondary) { startCheck() }
                    }
                    Text("Retry re-reads the destination as it is now and then continues with only the work that "
                         + "is left. If that read refuses this destination, the repair stops there and shows you "
                         + "why rather than carrying on. ‘Check again’ does the reading half on its own.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(failure.destinationKey)
        .background { BackupHealthCardBackground(accentColor: .red) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(failure.headline))
    }

    // MARK: Log

    private var logDisclosure: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(runner.log.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 6)
        } label: {
            Text("Step-by-step record (\(runner.log.count))")
                .font(.subheadline.weight(.semibold))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BackupHealthCardBackground(accentColor: .secondary) }
    }

    private var footer: some View {
        Text("Nothing on this screen runs on its own. The repair moves folders inside your storage — it never "
             + "downloads or deletes your files, and the only thing it removes is an empty folder at the end.")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Small pieces

    private func calloutLine(icon: String, tint: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 16)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// "Ark — iCloud Drive", with the internal device prefix stripped and a
    /// note when the folder lives on another Mac (the family of destination
    /// that is legitimately offline for days at a time).
    private func secondaryLine(remote: String, path: String, onAnotherDevice: Bool) -> String {
        ICloudReshapeRunner.secondaryLine(remote: remote, path: path, onAnotherDevice: onAnotherDevice)
    }

    private func remoteLabel(_ candidate: ICloudReshapeRunner.Candidate) -> String {
        DeviceIdentifier.displayName(for: candidate.plan.remote ?? "this Mac")
    }

    private func isOnAnotherDevice(_ candidate: ICloudReshapeRunner.Candidate) -> Bool {
        guard let remote = candidate.plan.remote else { return false }
        return DeviceIdentifier.isDeviceSpecificRemote(remote)
            && !remote.hasPrefix(DeviceIdentifier.shared.prefix)
    }

    // MARK: Controls

    /// The project's glass pill: a capsule of real glass, tinted by its label
    /// only. No second background behind it and no border of its own — see
    /// `RcloneEnvironmentView` / `SSLCertificateView` for the same control.
    @ViewBuilder
    private func pill(_ title: String, tint: Color, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .foregroundStyle(enabled ? tint : Color.secondary)
                .contentShape(Capsule())
                .glassEffect(.regular, in: .capsule)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
    }
}

#endif
