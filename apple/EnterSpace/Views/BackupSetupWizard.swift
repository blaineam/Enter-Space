//
//  BackupSetupWizard.swift
//  Enter Space
//
//  Multi-step modal sheet that walks the user from "no backup configured" to
//  "iCloud + Photos + (macOS) home folder all backed up to an encrypted remote,
//  with a recommended secondary location for 3-2-1 and a quick Time Portal tour."
//
//  Step inventory:
//    1. Welcome — what we're about to do
//    2. Destination — pick or create an encrypted remote
//    3. iCloud Drive — opt in / pick local source
//    4. Photos — opt in (PhotosKit, no source pick needed)
//    5. Home (macOS only) — opt in via HomeBackupTemplate flow
//    6. 3-2-1 — show current coverage, optionally add a second remote
//    7. Time Portal tour — explain `.previous-versions` + how to restore
//    8. Done — summary + link to Recovery guide
//
//  Step state lives in `BackupWizardModel`. Each step renders a child view that
//  reads/writes that model and decides whether the user can Next. Cancel /
//  dismiss at any step is allowed; the wizard records whatever was completed
//  so a re-open continues sensibly.
//

import SwiftUI

// MARK: - Step enumeration

enum BackupWizardStep: Int, CaseIterable, Identifiable {
    case welcome
    case destination
    case iCloud
    case photos
    case homeFolder        // macOS only — automatically skipped on iOS
    case threeTwoOne
    case timePortal
    case done

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome:      return "Welcome"
        case .destination:  return "Where will your backups live?"
        case .iCloud:       return "Back up iCloud Drive"
        case .photos:       return "Back up your Photos library"
        case .homeFolder:   return "Back up your home folder"
        case .threeTwoOne:  return "3-2-1: Multiple copies"
        case .timePortal:   return "Time Portal: Recovery"
        case .done:         return "All set"
        }
    }
}

// MARK: - Wizard model

/// Mutable session state for one run of the wizard. Owned by the host
/// BackupSetupWizardView via @StateObject; child step views read/write through
/// the @EnvironmentObject they receive.
final class BackupWizardModel: ObservableObject {
    /// Current step. Mutating this advances the wizard.
    @Published var step: BackupWizardStep = .welcome

    /// The destination remote the user picked or created. May be nil until they
    /// pass step 2. Subsequent template-creation steps use this as the default
    /// destination remote so the user doesn't have to re-pick.
    @Published var chosenDestinationRemote: String?

    /// Path under chosenDestinationRemote where backups will go. By convention
    /// we use "Backup/<MachineName>" but the user can edit before continuing.
    @Published var destinationPathPrefix: String = "Backup"

    /// Set of step IDs the user has explicitly completed (added a sync, etc.).
    /// Drives the "All set" summary at the end.
    @Published var completedSteps: Set<Int> = []

    /// Last error from any step (for inline display).
    @Published var lastError: String?

    /// Reset every wizard-session field to its initial value. Called by the
    /// host (ContentView on iOS) after a user-initiated close (X / Done) or
    /// a fresh launch from menu/banner, so the next session starts blank.
    /// CTA-initiated dismisses do NOT call this — the model survives so the
    /// wizard re-presents with the user's previous destination, completed
    /// steps, and path prefix intact.
    func reset() {
        step = .welcome
        chosenDestinationRemote = nil
        destinationPathPrefix = "Backup"
        completedSteps = []
        lastError = nil
    }

    /// Skips the home-folder step on iOS — there's no exposed user home there.
    func nextStep() {
        var next = step
        repeat {
            guard let nextStep = BackupWizardStep(rawValue: next.rawValue + 1) else {
                return // already at .done
            }
            next = nextStep
        } while !isApplicable(next)
        step = next
    }

    /// Mirror of nextStep that walks backward, skipping inapplicable steps.
    func previousStep() {
        var prev = step
        repeat {
            guard let prevStep = BackupWizardStep(rawValue: prev.rawValue - 1) else {
                return
            }
            prev = prevStep
        } while !isApplicable(prev)
        step = prev
    }

    /// Returns false for steps that don't apply on the current platform.
    private func isApplicable(_ candidate: BackupWizardStep) -> Bool {
        #if os(iOS)
        // No home folder on iOS — sandbox doesn't expose it; HomeBackupTemplate
        // is macOS-only.
        if candidate == .homeFolder { return false }
        #endif
        return true
    }

    /// Whether the current step has been completed enough to "Continue".
    /// Returning false disables the Continue button (Skip remains available).
    /// This lets the wizard nudge users to actually act before moving on
    /// without trapping them — Skip is always an out.
    ///
    /// - Parameter syncs: snapshot of `ScheduledSyncManager.shared.scheduledSyncs`
    ///   so this stays a pure function. Callers pass the current state in.
    func canContinue(from step: BackupWizardStep, syncs: [ScheduledSync]) -> Bool {
        switch step {
        case .welcome:
            // No action required — explainer only.
            return true
        case .destination:
            // Need a destination picked; the chooser explicitly sets this.
            return chosenDestinationRemote != nil
        case .iCloud:
            // Either the user tapped the CTA in this session, or an iCloud
            // Drive sync already exists from a previous run.
            if completedSteps.contains(step.rawValue) { return true }
            return syncs.contains { $0.isEnabled && Self.coversICloudDrive($0) }
        case .photos:
            if completedSteps.contains(step.rawValue) { return true }
            return syncs.contains { $0.isEnabled && $0.syncType == .photosBackup }
        case .homeFolder:
            #if os(macOS)
            if completedSteps.contains(step.rawValue) { return true }
            // See BackupHealth.realUserHomeDirectory — `FileManager`'s answer is
            // wrong inside the sandbox container, so we go straight to getpwuid.
            guard let home = BackupHealth.realUserHomeDirectory() else { return false }
            return syncs.contains { s in
                s.isEnabled && s.sourceRemote == nil && s.sourcePath == home
            }
            #else
            return true // step is skipped on iOS anyway
            #endif
        case .threeTwoOne:
            // Informational. The CTA is optional — you're allowed to ack 3-2-1
            // and move on even if you only have one destination right now.
            return true
        case .timePortal:
            // Pure educational tour.
            return true
        case .done:
            return true
        }
    }

    /// Does this sync back up the user's iCloud Drive?
    ///
    /// True for the UNIFIED shape (source `~/Library/Mobile Documents`, which
    /// contains iCloud Drive as a subfolder) and for the older NARROW shape
    /// (source `com~apple~CloudDocs`). False for the legacy "(App Data)"
    /// companion: it is rooted at the parent but excludes CloudDocs, so it
    /// holds app containers only. Counting it here would let a user finish the
    /// wizard with their actual documents backed up nowhere.
    static func coversICloudDrive(_ sync: ScheduledSync) -> Bool {
        guard sync.sourceRemote == nil else { return false }
        if sync.sourcePath.contains("Mobile Documents/\(ICloudDriveBackupTemplate.cloudDocsContainerName)") {
            return true
        }
        return ICloudDriveBackupTemplate.isMobileDocumentsRooted(sync.sourcePath)
            && !ICloudDriveBackupTemplate.excludesCloudDocs(sync.filters)
    }

    /// Default destination subpath for a given backup kind. Composed from
    /// the user's destinationPathPrefix + a kind-specific subfolder.
    func defaultDestinationPath(for kind: BackupKind) -> String {
        let prefix = destinationPathPrefix.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        let base = prefix.isEmpty ? "" : "\(prefix)/"
        switch kind {
        // "iCloud", not "iCloud Drive": the job now covers all of
        // `~/Library/Mobile Documents`, so the destination holds
        // `com~apple~CloudDocs/` next to every app's container and calling the
        // whole thing "iCloud Drive" would misname it.
        //
        // The rename also keeps a returning user out of a hole. The two-job era
        // suggested `<prefix>/iCloud Drive` and laid CloudDocs content directly
        // in it. A unified job pointed at that same folder would see every one
        // of those files as misplaced and rewrite the tree — a full re-upload,
        // and the old app-data job's `Apps/` subtree deleted underneath it.
        // Suggesting a fresh folder means the old backup is never touched by
        // the new shape. Existing syncs keep the destination they were saved
        // with; this only changes what we PROPOSE.
        case .iCloud:   return "\(base)iCloud"
        case .photos:   return "\(base)Photos"
        case .home:     return "\(base)Home"
        }
    }

    enum BackupKind { case iCloud, photos, home }
}

// MARK: - Persistence

/// Tiny helper to record wizard completion so subsequent invocations can skip
/// the welcome step. Backed by UserDefaults — no cross-process needs here.
enum BackupWizardStorage {
    private static let completedKey = "BackupWizardCompletedAt"

    static var lastCompletedAt: Date? {
        get { UserDefaults.standard.object(forKey: completedKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: completedKey) }
    }
}

// MARK: - Host

struct BackupSetupWizardView: View {
    // Model is owned by the parent (ContentView on iOS uses @StateObject so
    // state survives across the CTA dismiss / re-present cycle; macOS app
    // creates a fresh one per window open by passing the default below).
    // Declared @ObservedObject so changes drive re-renders without us owning
    // the object's lifecycle.
    @ObservedObject private var model: BackupWizardModel
    @EnvironmentObject private var rcloneManager: RcloneManager
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    @Environment(\.dismiss) private var dismiss

    /// Designated initializer. Callers that don't care about preserving wizard
    /// state across closes (macOS Window scene, tests, fresh-launch sites)
    /// can omit `model` and get a fresh one. iOS ContentView passes its own
    /// @StateObject-owned instance so completed-step / destination / path-
    /// prefix selections persist when the wizard dismisses to run a CTA flow
    /// and re-presents afterward.
    init(model: BackupWizardModel = BackupWizardModel(), initialStep: BackupWizardStep = .welcome) {
        self._model = ObservedObject(wrappedValue: model)
        self.initialStep = initialStep
    }

    /// Stars get a CONSTANT base-speed drift (not zero), so the field always
    /// has motion. StarFieldView's animation logic is gated by
    /// `isHoldWarp || smoothedWarpSpeed < 0.01` — setting warpSpeed below
    /// that threshold lets stars animate continuously at baseSpeed. The
    /// previous 0.02 value was actually ABOVE the threshold and froze them.
    @State private var ambientWarp: CGFloat = 0

    /// iOS-only: Recovery guide is presented as a LOCAL sheet attached to
    /// the wizard host so that it can appear while the wizard itself is up.
    /// Routing through ContentView's sheet would queue the recovery guide
    /// to appear AFTER the wizard closes (iOS can't present a sheet from a
    /// view that sits beneath another active sheet). macOS uses its own
    /// window so this gate is only needed on iOS.
    #if os(iOS)
    @State private var showingRecoveryGuide: Bool = false
    #endif

    /// Optional starting step — used when re-entering the wizard at a specific
    /// stage (e.g. "Continue from where you left off"). Defaults to .welcome.
    var initialStep: BackupWizardStep = .welcome

    var body: some View {
        // Outer GeometryReader matches WelcomeView's working layout —
        // critical because it gives the ZStack a hard width to honor,
        // preventing children from claiming undefined widths via
        // .ignoresSafeArea propagation. Inner VStack uses geometry.size.width
        // explicitly so step content can't escape the screen.
        GeometryReader { geometry in
        ZStack {
            // Immersive gradient backdrop — same palette as WelcomeView's
            // space theme. Color drifts per step to give the wizard a sense
            // of progression.
            LinearGradient(
                colors: [gradientTop(for: model.step), gradientBottom(for: model.step)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.5), value: model.step)

            // Ambient star field — same component used by WelcomeView, kept at
            // zero warp so it animates at the slow baseSpeed for ambient drift.
            // ignoresSafeArea so stars fill the whole window edge to edge,
            // including behind the (now-transparent) title bar.
            StarFieldView(
                warpSpeed: $ambientWarp,
                warpDirection: 0,
                isHoldWarp: false,
                starCount: 200
            )
            .ignoresSafeArea()
            .opacity(0.9)

            // Soft circular highlight behind the card for depth.
            Circle()
                .fill(.white.opacity(0.06))
                .blur(radius: 80)
                .frame(width: 600, height: 600)
                .offset(x: -120, y: -180)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top chrome. On macOS the window already has native chrome
                // (traffic-light buttons) — adding our own ✕ would mean TWO
                // close affordances. On iOS the wizard is a sheet without
                // native chrome, so we surface a close button there.
                HStack {
                    #if os(iOS)
                    Button {
                        // Signal ContentView that this is a USER-initiated
                        // close (not a CTA-initiated one), so it knows to
                        // clear pendingWizardResumeStep — next launch starts
                        // at .welcome.
                        NotificationCenter.default.post(name: .backupWizardUserDidDismiss, object: nil)
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .circle)
                    #else
                    // Invisible spacer — keeps the title centered when the
                    // macOS branch omits the close button.
                    Color.clear.frame(width: 28, height: 28)
                    #endif

                    Spacer()

                    Text(verbatim: NSLocalizedString(model.step.title, tableName: "Localizable", bundle: .main, value: model.step.title, comment: ""))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(.white.opacity(0.10)))

                    Spacer()

                    // Symmetric spacer keeps the title pill centered.
                    Color.clear.frame(width: 28, height: 28)
                }
                #if os(macOS)
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 8)
                #else
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
                #endif

                // Glass card holding the current step's content. Plain padding
                // only — no .frame modifiers — because every frame I added
                // (including the GeometryReader-pinned width) fought with the
                // ScrollView's intrinsic sizing and produced content that
                // overflowed the screen on iPhone. SwiftUI's ScrollView +
                // padding inheritance handles widths correctly on its own as
                // long as we don't override with explicit frames.
                ScrollView {
                    Group {
                        switch model.step {
                        case .welcome:      WelcomeStep()
                        case .destination:  DestinationStep()
                        case .iCloud:       ICloudStep()
                        case .photos:       PhotosStep()
                        case .homeFolder:   HomeFolderStep()
                        case .threeTwoOne:  ThreeTwoOneStep()
                        case .timePortal:   TimePortalStep()
                        case .done:         DoneStep()
                        }
                    }
                    .environmentObject(model)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(macOS)
                    .padding(28)
                    #else
                    .padding(16)
                    #endif
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(.regularMaterial)
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                            )
                    )
                    #if os(macOS)
                    .frame(maxWidth: 580)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 24)
                    #else
                    .padding(.horizontal, 12)
                    #endif
                    .padding(.vertical, 12)
                    // CRITICAL: vertical ScrollView proposes nil width to its
                    // content (the SwiftUI quirk that broke every previous
                    // attempt). With nil proposed width, .frame(maxWidth:
                    // .infinity) falls back to the child's natural ideal width
                    // — which for a VStack containing Text is the unwrapped
                    // single-line width. Setting an explicit width from the
                    // outer GeometryReader forces ScrollView to propose a
                    // real number, and Text actually wraps.
                    #if os(iOS)
                    .frame(width: geometry.size.width)
                    #endif
                    .id(model.step)
                }

                // Page-indicator dots — replaces the old strip-of-bars at top.
                BackupWizardPageDots(current: model.step, completed: model.completedSteps)
                    .padding(.bottom, 8)

                // Nav chrome — Back / Skip / Continue. Glass-styled to
                // sit cleanly over the gradient.
                let canContinue = model.canContinue(from: model.step, syncs: syncManager.scheduledSyncs)
                HStack(spacing: 10) {
                    if model.step != .welcome {
                        Button("Back") { model.previousStep() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                    }
                    Spacer()
                    if model.step != .done {
                        Button("Skip") { model.nextStep() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 10)
                        Button("Continue") {
                            model.nextStep()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!canContinue)
                    } else {
                        Button("Done") {
                            BackupWizardStorage.lastCompletedAt = Date()
                            // User-initiated close — clear resume step on
                            // iOS so a fresh open starts at .welcome rather
                            // than re-entering at the previous step.
                            NotificationCenter.default.post(name: .backupWizardUserDidDismiss, object: nil)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                #if os(macOS)
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
                #else
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
                #endif
            }
            // CRITICAL on iOS: explicit width — not just maxWidth — so the
            // nav buttons at the bottom (which aren't inside the ScrollView
            // and therefore don't benefit from the ScrollView's own frame fix)
            // inherit a real number from the VStack and constrain themselves
            // properly. macOS keeps maxWidth-based sizing so the card can
            // center inside a wider resized window.
            #if os(iOS)
            .frame(width: geometry.size.width, height: geometry.size.height)
            #else
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
        .preferredColorScheme(.dark) // gradients pop against dark UI
        .onAppear {
            model.step = initialStep
        }
        // iOS-only Recovery guide sheet, presented locally so the user can
        // open it WHILE the wizard is up. macOS uses its own window scene.
        #if os(iOS)
        .sheet(isPresented: $showingRecoveryGuide) {
            RecoveryGuideView()
        }
        .onReceive(NotificationCenter.default.publisher(for: .backupWizardLocalRecoveryRequest)) { _ in
            showingRecoveryGuide = true
        }
        // iOS: wizard dismissal for step CTAs is handled by ContentView, which
        // owns the fullScreenCover's binding and can sequence dismiss-then-
        // present atomically. See ContentView's onReceive cluster for
        // .backupWizardRequest* notifications — it flips showingBackupWizard
        // = false, then on a short delay sets the secondary sheet's flag.
        #endif
        // Explicit hard width on the ZStack — stops content from rendering
        // wider than the screen on iPhone.
        .frame(width: geometry.size.width, height: geometry.size.height)
        } // closes GeometryReader
        // No outer .ignoresSafeArea() — the background layers (gradient,
        // star field, glow circle) each call it themselves, so they DO
        // extend edge to edge. Leaving the wizard root inside the safe area
        // keeps the chrome and nav buttons clear of the dynamic island and
        // home indicator on iPhone.
    }

    /// Step-keyed top color of the gradient. Soft drift across the flow so
    /// progressing through steps feels like motion rather than a static screen.
    private func gradientTop(for step: BackupWizardStep) -> Color {
        switch step {
        case .welcome:      return Color(red: 0.18, green: 0.08, blue: 0.46)
        case .destination:  return Color(red: 0.10, green: 0.18, blue: 0.45)
        case .iCloud:       return Color(red: 0.08, green: 0.28, blue: 0.50)
        case .photos:       return Color(red: 0.32, green: 0.12, blue: 0.45)
        case .homeFolder:   return Color(red: 0.20, green: 0.32, blue: 0.40)
        case .threeTwoOne:  return Color(red: 0.32, green: 0.20, blue: 0.10)
        case .timePortal:   return Color(red: 0.15, green: 0.32, blue: 0.30)
        case .done:         return Color(red: 0.10, green: 0.35, blue: 0.18)
        }
    }

    private func gradientBottom(for step: BackupWizardStep) -> Color {
        switch step {
        case .welcome:      return Color(red: 0.06, green: 0.04, blue: 0.20)
        case .destination:  return Color(red: 0.04, green: 0.08, blue: 0.22)
        case .iCloud:       return Color(red: 0.04, green: 0.12, blue: 0.24)
        case .photos:       return Color(red: 0.12, green: 0.05, blue: 0.22)
        case .homeFolder:   return Color(red: 0.06, green: 0.14, blue: 0.18)
        case .threeTwoOne:  return Color(red: 0.16, green: 0.08, blue: 0.05)
        case .timePortal:   return Color(red: 0.06, green: 0.14, blue: 0.16)
        case .done:         return Color(red: 0.04, green: 0.16, blue: 0.09)
        }
    }
}

// MARK: - Progress strip

/// Compact page-indicator dots — one per applicable step. Filled dot for the
/// current step, completed dots get a green tint. Replaces the old strip-of-
/// bars at the top of the wizard (kept below as `BackupWizardProgressStrip`
/// for reference; not currently used).
private struct BackupWizardPageDots: View {
    let current: BackupWizardStep
    let completed: Set<Int>

    var body: some View {
        // Filter homeFolder out on iOS so the dot count matches the actual flow.
        let steps: [BackupWizardStep] = {
            var all = BackupWizardStep.allCases
            #if os(iOS)
            all.removeAll { $0 == .homeFolder }
            #endif
            return all
        }()
        HStack(spacing: 8) {
            ForEach(steps) { step in
                Circle()
                    .fill(color(for: step))
                    .frame(width: step == current ? 9 : 6, height: step == current ? 9 : 6)
                    .animation(.spring(response: 0.4, dampingFraction: 0.7), value: current)
            }
        }
    }

    private func color(for step: BackupWizardStep) -> Color {
        if step == current { return .white }
        if completed.contains(step.rawValue) { return .green.opacity(0.7) }
        return .white.opacity(0.3)
    }
}

private struct BackupWizardProgressStrip: View {
    let current: BackupWizardStep
    let completed: Set<Int>
    var onTap: (BackupWizardStep) -> Void

    var body: some View {
        // Filter out homeFolder on iOS so the dot count matches the actual flow.
        let steps: [BackupWizardStep] = {
            var all = BackupWizardStep.allCases
            #if os(iOS)
            all.removeAll { $0 == .homeFolder }
            #endif
            return all
        }()
        HStack(spacing: 6) {
            ForEach(steps) { step in
                Button {
                    onTap(step)
                } label: {
                    Capsule()
                        .fill(color(for: step))
                        .frame(height: 6)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "\(step.title)\(completed.contains(step.rawValue) ? ", completed" : "")"))
            }
        }
    }

    private func color(for step: BackupWizardStep) -> Color {
        if step.rawValue == current.rawValue { return .accentColor }
        if completed.contains(step.rawValue) { return .green.opacity(0.7) }
        if step.rawValue < current.rawValue { return .secondary.opacity(0.5) }
        return .secondary.opacity(0.2)
    }
}

// MARK: - Step views

private struct WelcomeStep: View {
    @EnvironmentObject private var model: BackupWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "shield.checkered")
                .font(.system(size: 56))
                .foregroundStyle(.tint)

            Text("Set up a comprehensive backup")
                .font(.title2.weight(.semibold))

            Text("This wizard walks you through:")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 12) {
                bullet("Choosing (or creating) an encrypted destination remote")
                bullet("Backing up iCloud Drive so deletions can't disappear forever")
                bullet("Backing up your Photos library separately from iCloud Photos")
                #if os(macOS)
                bullet("Optionally backing up your whole home folder with version history")
                #endif
                bullet("Adding a second destination to satisfy the 3-2-1 rule")
                bullet("A quick tour of Time Portal for restoring earlier versions")
            }
            .font(.callout)

            Text("You can skip any step and come back later from Settings → Backup Setup.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
    }

    @ViewBuilder private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(.tint)
            Text(verbatim: NSLocalizedString(text, tableName: "Localizable", bundle: .main, value: text, comment: ""))
            Spacer()
        }
    }
}

private struct DestinationStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var showingCryptSetup = false
    @State private var showingPathBrowser = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pick a destination remote, then choose where the backups land inside it. Encrypted remotes hide your files from the storage provider — recommended for any cloud you don't directly control.")
                .font(.callout)
                .foregroundStyle(.secondary)

            // ─── Destination remote (compact menu) ──────────────────────
            VStack(alignment: .leading, spacing: 6) {
                Text("Destination remote")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                Menu {
                    if !cryptRemotes.isEmpty {
                        Section("Encrypted (recommended)") {
                            ForEach(cryptRemotes, id: \.self) { name in
                                Button {
                                    model.chosenDestinationRemote = name
                                    model.completedSteps.insert(BackupWizardStep.destination.rawValue)
                                } label: {
                                    Label(name, systemImage: "lock.shield.fill")
                                }
                            }
                        }
                    }
                    if !otherRemotes.isEmpty {
                        Section("Other") {
                            ForEach(otherRemotes, id: \.self) { name in
                                Button {
                                    model.chosenDestinationRemote = name
                                    model.completedSteps.insert(BackupWizardStep.destination.rawValue)
                                } label: {
                                    Text(name)
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if let chosen = model.chosenDestinationRemote {
                            // Gold padlock if the chosen remote is crypt; plain folder otherwise.
                            Image(systemName: cryptRemotes.contains(chosen) ? "lock.shield.fill" : "externaldrive.fill")
                                .foregroundStyle(cryptRemotes.contains(chosen) ? .green : .white.opacity(0.85))
                            Text(chosen)
                                .foregroundStyle(.white)
                        } else {
                            Text("Choose a remote…")
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Capsule().fill(.white.opacity(0.10))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
            }

            // Pill-shaped "create encrypted" CTA underneath the picker for the
            // case where the user has no crypt remotes yet (or wants a new one).
            Button {
                showingCryptSetup = true
            } label: {
                Label("Create a new encrypted remote", systemImage: "lock.shield.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .background(Capsule().fill(.tint))
            .glassEffect(.regular, in: .capsule)

            // ─── Folder on remote (path browser) ────────────────────────
            // Only enabled when a remote is selected. Opens RemotePathSelector
            // — the same browser used in Add Sync — so the user can navigate
            // existing folders or create new ones on the chosen remote.
            VStack(alignment: .leading, spacing: 6) {
                Text("Folder on remote")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                Button {
                    showingPathBrowser = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.white.opacity(0.85))
                        Text(model.destinationPathPrefix.isEmpty ? "Backup" : model.destinationPathPrefix)
                            .foregroundStyle(.white)
                        Spacer()
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        Capsule().fill(.white.opacity(0.10))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    )
                }
                .buttonStyle(.plain)
                .disabled(model.chosenDestinationRemote == nil)
                .opacity(model.chosenDestinationRemote == nil ? 0.5 : 1.0)
                Text("Each backup lands inside this folder under its own subdirectory (iCloud Drive, Photos, Home).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // ─── Confirmation summary ───────────────────────────────────
            if let r = model.chosenDestinationRemote {
                let path = model.destinationPathPrefix.isEmpty ? "Backup" : model.destinationPathPrefix
                Label(String(localized: "Backups will live at \(r):/\(path)"), systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
                    .padding(.top, 2)
            }
        }
        .sheet(isPresented: $showingCryptSetup) {
            EncryptedRemoteSetupView(onCreate: { newName in
                model.chosenDestinationRemote = newName
                model.completedSteps.insert(BackupWizardStep.destination.rawValue)
            })
            .environmentObject(rcloneManager)
        }
        // Path browser for the "Folder on remote" picker. Reuses
        // RemotePathSelector — the same component the Add Sync flow uses for
        // browse-and-create folder selection on a remote.
        .sheet(isPresented: $showingPathBrowser) {
            if let remote = model.chosenDestinationRemote {
                RemotePathSelector(
                    remote: remote,
                    initialPath: model.destinationPathPrefix,
                    isPresented: $showingPathBrowser
                ) { selected in
                    // Normalize the chosen path — no leading/trailing slashes
                    // so the wizard's defaultDestinationPath(for:) composition
                    // produces clean paths like `<prefix>/iCloud Drive`.
                    let trimmed = selected.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    model.destinationPathPrefix = trimmed
                }
                #if os(iOS)
                .presentationDetents([.large])
                #endif
            }
        }
    }

    // MARK: - Section helpers

    @ViewBuilder
    private func sectionHeader(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // English catalog keys arrive as plain String from call sites.
            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: NSLocalizedString(subtitle, tableName: "Localizable", bundle: .main, value: subtitle, comment: ""))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.bottom, 2)
    }

    @ViewBuilder
    private func remoteRow(name: String, isCrypt: Bool) -> some View {
        Button {
            model.chosenDestinationRemote = name
            model.completedSteps.insert(BackupWizardStep.destination.rawValue)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: model.chosenDestinationRemote == name
                      ? "largecircle.fill.circle"
                      : "circle")
                    .foregroundStyle(model.chosenDestinationRemote == name ? Color.accentColor : Color.secondary)
                Text(name)
                    .foregroundStyle(.primary)
                Spacer()
                if isCrypt {
                    Label("Encrypted", systemImage: "lock.shield")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.regularMaterial)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Derived lists

    /// Crypt remotes — these are the recommended path. Sorted alphabetically.
    /// Internal remotes (device-specific bookmarks, serve targets, flash
    /// previewer) are filtered out across both lists.
    private var cryptRemotes: [String] {
        rcloneManager.remotes.compactMap { remote -> String? in
            guard let name = remote.name, !name.isEmpty else { return nil }
            if remote.type != "crypt" { return nil }
            if Self.isInternalRemoteName(name) { return nil }
            return name
        }.sorted()
    }

    /// Other (non-crypt, non-alias) remotes the user might pick as a plain
    /// destination — typical for local drives, NAS, etc. Aliases are dropped
    /// because they'd duplicate what the underlying remote already provides.
    private var otherRemotes: [String] {
        rcloneManager.remotes.compactMap { remote -> String? in
            guard let name = remote.name, !name.isEmpty else { return nil }
            if remote.type == "crypt" || remote.type == "alias" { return nil }
            if DirectRcloneInterface.shared.isFilenOrWrapsFilenRemote(name) { return nil }
            if Self.isInternalRemoteName(name) { return nil }
            return name
        }.sorted()
    }

    /// Internal-only remote names that should never appear in user-facing
    /// pickers. Mirrors LocationPathPicker's filter list so behavior is
    /// consistent everywhere.
    static func isInternalRemoteName(_ name: String) -> Bool {
        if DeviceIdentifier.isDeviceSpecificRemote(name) { return true }
        if name.hasSuffix(".flash-previewer") { return true }
        if name.hasPrefix(".enter-space-serve-") { return true }
        return false
    }
}

/// The iCloud step asks for a folder ONE LEVEL UP from the one users think of
/// as iCloud Drive, and that needs to be earned rather than sprung on them.
///
/// `~/Library/Mobile Documents` is the folder that actually holds everything
/// you have in iCloud: `com~apple~CloudDocs` (what Finder labels "iCloud
/// Drive") plus one folder per app that stores documents in iCloud. macOS
/// hands out folder permissions per folder, so a grant on the iCloud Drive
/// folder gives us nothing on its siblings — which is why this used to take two
/// backups, two grants and two rows in the sync list per destination.
///
/// The copy therefore states what the wider grant buys and what the narrower
/// one costs, without dressing it up: picking only the iCloud Drive folder
/// still produces a working backup, it just leaves app documents out, and
/// nothing else in the app covers them.
private struct ICloudStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    private static let detail = """
        iCloud Drive syncs your files across devices. If you (or a misbehaving app) delete a file there, it vanishes from everywhere — and after 30 days it's gone for good. A separate backup gives you a way back.

        Enter Space will ask for a folder called "Mobile Documents". That one folder holds both your iCloud Drive files and the documents your apps keep in iCloud — Pages, Numbers, and anything else that saves there puts its files in its own folder next to iCloud Drive, not inside it.

        You can pick just the iCloud Drive folder instead. That backs up your own files and leaves your apps' documents out, and no other backup in Enter Space covers them.
        """

    var body: some View {
        StepGenericExplainer(
            icon: "icloud.fill",
            title: "iCloud isn't a backup",
            detailText: Self.detail,
            ctaTitle: "Set up iCloud backup",
            ctaHint: model.chosenDestinationRemote.map { String(localized: "Will back up to **\($0):\(model.defaultDestinationPath(for: .iCloud))**.") } ?? String(localized: "Pick a destination on the previous step first."),
            ctaDisabled: model.chosenDestinationRemote == nil,
            isCompleted: ScheduledSyncManager.shared.scheduledSyncs.contains {
                $0.isEnabled && BackupWizardModel.coversICloudDrive($0)
            }
        ) {
            #if os(macOS)
            // Open NSOpenPanel directly here — same flow as the Scheduled
            // Syncs ⋯ menu. On completion, stash template + open the syncs
            // window so its consume-pending-template logic shows the editor.
            // We don't route through ContentView's notification observer
            // because the menu bar popover is dismissed when the wizard is up.
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.message = "Select the “Mobile Documents” folder. It holds your iCloud Drive files and the documents your apps keep in iCloud, so this one folder covers both. Opening the iCloud Drive folder inside it and choosing that instead leaves your apps' documents unprotected."
            panel.prompt = "Back up iCloud"
            // Anchored ON the folder, not on its parent: NSOpenPanel returns
            // its current directory when nothing is selected, so the user can
            // press the button immediately and still grant the parent. Starting
            // in ~/Library would make one stray double-click grant all of it.
            if let conventional = ICloudDriveBackupTemplate.conventionalMobileDocumentsPath {
                panel.directoryURL = conventional
            }
            let captured = openWindow
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                var bookmarkData: Data? = nil
                do {
                    let needsAccess = url.startAccessingSecurityScopedResource()
                    defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                    bookmarkData = try url.bookmarkData(
                        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                } catch {
                    print("⚠️ iCloud wizard step: bookmark create failed — \(error.localizedDescription)")
                }
                // makeUnified whatever they picked: if they narrowed the
                // selection to `com~apple~CloudDocs` the sync is still valid,
                // it just covers less — and BackupHealth's
                // `.iCloudAppDataNeedsAccess` then says so rather than the
                // wizard silently overruling the choice they made.
                let template = ICloudDriveBackupTemplate.makeUnified(
                    mobileDocumentsURL: url,
                    sourceBookmarkData: bookmarkData,
                    destinationRemote: model.chosenDestinationRemote,
                    destinationPath: model.defaultDestinationPath(for: .iCloud),
                    destinationBookmarkData: nil,
                    name: nil
                )
                DispatchQueue.main.async {
                    ScheduledSyncManager.shared.pendingTemplateSync = template
                    captured(id: "scheduled-syncs-window")
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            }
            #else
            NotificationCenter.default.post(name: .backupWizardRequestICloudTemplate, object: nil)
            #endif
            model.completedSteps.insert(BackupWizardStep.iCloud.rawValue)
        }
    }
}

private struct PhotosStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        StepGenericExplainer(
            icon: "photo.stack.fill",
            title: "iCloud Photos isn't a backup either",
            detailText: "Same story as iCloud Drive: a deletion (yours or accidental) propagates to all your devices. A Photos Backup sync exports the originals, edits, and metadata sidecars to your destination.",
            ctaTitle: "Set up Photos backup",
            ctaHint: model.chosenDestinationRemote.map { String(localized: "Will back up to **\($0):\(model.defaultDestinationPath(for: .photos))**.") } ?? String(localized: "Pick a destination on the previous step first."),
            ctaDisabled: model.chosenDestinationRemote == nil,
            isCompleted: ScheduledSyncManager.shared.scheduledSyncs.contains { $0.syncType == .photosBackup && $0.isEnabled }
        ) {
            #if os(macOS)
            // Build template directly — Photos doesn't need a source picker
            // (PhotosKit reads the library directly). Pre-fill destination
            // from what the user picked on the Destination step.
            let template = PhotosBackupTemplate.make(
                destinationRemote: model.chosenDestinationRemote,
                destinationPath: model.defaultDestinationPath(for: .photos),
                destinationBookmarkData: nil,
                name: nil
            )
            ScheduledSyncManager.shared.pendingTemplateSync = template
            openWindow(id: "scheduled-syncs-window")
            NSApplication.shared.activate(ignoringOtherApps: true)
            #else
            NotificationCenter.default.post(name: .backupWizardRequestPhotosTemplate, object: nil)
            #endif
            model.completedSteps.insert(BackupWizardStep.photos.rawValue)
        }
    }
}

private struct HomeFolderStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    // openWindow directly so we don't depend on ContentView's observer being
    // alive — the menu bar popover where ContentView lives is dismissed the
    // moment the wizard window takes focus. Same root cause as the recovery
    // guide bug we already fixed.
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        StepGenericExplainer(
            icon: "house.fill",
            title: "The catch-all: your home folder",
            detailText: "App settings, dotfiles, projects, downloads — everything that isn't in iCloud or Photos. The home backup template applies safe defaults (`.previous-versions/` history, mount-boundary safety, symlink preservation) and a curated exclude list.",
            ctaTitle: "Set up home folder backup",
            ctaHint: model.chosenDestinationRemote.map { String(localized: "Will back up to **\($0):\(model.defaultDestinationPath(for: .home))**.") } ?? String(localized: "Pick a destination on the previous step first."),
            ctaDisabled: model.chosenDestinationRemote == nil,
            isCompleted: ScheduledSyncManager.shared.scheduledSyncs.contains { s in
                #if os(macOS)
                // Sandbox-safe real home lookup — see BackupHealth.realUserHomeDirectory.
                guard let home = BackupHealth.realUserHomeDirectory() else { return false }
                return s.sourcePath == home && s.isEnabled
                #else
                return false
                #endif
            }
        ) {
            #if os(macOS)
            // Open the Scheduled Syncs window directly from the wizard, then
            // post the request notification on a short delay so the view's
            // observer is registered before it fires. ScheduledSyncView owns
            // the actual home-backup flow (NSOpenPanel → bookmark → template).
            //
            // Thread the wizard's chosen destination through the notification
            // so the generated home backup template arrives in the editor with
            // remote + path pre-filled — same UX as the iCloud and Photos
            // steps, where the user lands on a one-tap save instead of having
            // to re-pick a destination they already chose at step 2.
            openWindow(id: "scheduled-syncs-window")
            NSApplication.shared.activate(ignoringOtherApps: true)
            let destRemote = model.chosenDestinationRemote
            let destPath = destRemote != nil ? model.defaultDestinationPath(for: .home) : nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                var userInfo: [AnyHashable: Any] = [:]
                if let destRemote { userInfo["destinationRemote"] = destRemote }
                if let destPath { userInfo["destinationPath"] = destPath }
                NotificationCenter.default.post(
                    name: .requestHomeBackupTemplate,
                    object: nil,
                    userInfo: userInfo.isEmpty ? nil : userInfo
                )
            }
            #else
            NotificationCenter.default.post(name: .backupWizardRequestHomeTemplate, object: nil)
            #endif
            model.completedSteps.insert(BackupWizardStep.homeFolder.rawValue)
        }
    }
}

private struct ThreeTwoOneStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    @ObservedObject private var syncManager = ScheduledSyncManager.shared

    var body: some View {
        let destinations = Set(syncManager.scheduledSyncs.filter(\.isEnabled).compactMap { $0.destinationRemote })
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("3-2-1 in one sentence")
                .font(.title3.weight(.semibold))
            Text("3 copies of important data, on 2 different storage media, with 1 copy offsite (or with a different provider).")
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider().padding(.vertical, 4)

            Text(String(localized: "You currently send backups to \(destinations.count) distinct destination\(destinations.count == 1 ? "" : "s"):"))
                .font(.subheadline)
            if destinations.isEmpty {
                Text("(none yet — finish the earlier steps first)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(destinations).sorted(), id: \.self) { name in
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(name)
                    }
                    .font(.callout)
                }
            }

            if destinations.count < 2 {
                Divider().padding(.vertical, 4)
                Text("To complete 3-2-1, add a second destination at a different provider, on different media, or both. The encrypted option wraps any provider in rclone crypt so they can't read your files; the unencrypted option is faster to set up and fine for trusted destinations like a USB drive you carry.")
                    .font(.callout)

                HStack(spacing: 10) {
                    // Recommended path — encrypted via the helper.
                    Button {
                        NotificationCenter.default.post(name: .backupWizardRequestNewRemote, object: nil)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Encrypted second remote", systemImage: "lock.shield")
                                .font(.subheadline.weight(.medium))
                            Text("Recommended")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderedProminent)

                    // Alternative: any provider (often a local drive). Opens the
                    // plain New Remote sheet; user picks whichever provider.
                    Button {
                        NotificationCenter.default.post(name: .backupWizardRequestUnencryptedRemote, object: nil)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Any remote", systemImage: "externaldrive")
                                .font(.subheadline.weight(.medium))
                            Text("Local drive, second cloud…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Label("Multiple destinations configured — nice.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            }
        }
    }
}

private struct TimePortalStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("Restoring lost or older files")
                .font(.title3.weight(.semibold))
            Text("A backup is only as good as your ability to restore from it. Enter Space ships a Time Portal browser that lets you walk through `.previous-versions/<date>` snapshots produced by every backup-dir-enabled sync.")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                rowExplaining("Right-click any backed-up file or folder",
                              "Choose \"Open Time Portal\" to see every prior version.")
                rowExplaining("Browse the dates",
                              "Each daily snapshot is a date-named subfolder under `.previous-versions/`.")
                rowExplaining("Restore the version you need",
                              "Pick a date and restore the files or folders to any location you want — including the original location, if that's where you need them.")
            }
            .padding(.vertical, 4)

            Text("If you lose this \(DeviceIdentifier.kindName) entirely: install Enter Space on the new one, sign in to your remotes (or import an encrypted rclone.conf you saved), and the same Time Portal tools work against the same backup destinations. See the Recovery guide for the full disaster-recovery walkthrough.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func rowExplaining(_ headline: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.turn.down.right")
                .foregroundStyle(.tint)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: NSLocalizedString(headline, tableName: "Localizable", bundle: .main, value: headline, comment: "")).font(.callout.weight(.medium))
                Text(verbatim: NSLocalizedString(detail, tableName: "Localizable", bundle: .main, value: detail, comment: "")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

private struct DoneStep: View {
    @EnvironmentObject private var model: BackupWizardModel
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    // openWindow is the cleanest way to launch a sibling Window scene from
    // INSIDE this wizard window — routing through ContentView via notification
    // doesn't work because the menu bar popover is closed by the time the
    // wizard is in focus, so ContentView's observer never fires.
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        let enabled = syncManager.scheduledSyncs.filter(\.isEnabled)
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 48))
                .foregroundStyle(.green)
            Text("You're set up")
                .font(.title2.weight(.semibold))
            Text("Recap of what's now protecting your data:")
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(enabled) { sync in
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sync.name).font(.callout.weight(.medium))
                            Text(sync.destinationDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                }
                if enabled.isEmpty {
                    Text("No active backups yet. Re-run the wizard or use the Scheduled Syncs view to add one.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Divider().padding(.vertical, 4)

            Button {
                #if os(macOS)
                // Open directly from the wizard window — the notification path
                // through ContentView is unreliable because the menu bar
                // popover is closed when the wizard is in focus.
                openWindow(id: "recovery-guide-window")
                #else
                // iOS: post to the wizard host (which observes this name and
                // presents a LOCAL sheet). The old route through ContentView's
                // sheet queues and only appears after the wizard closes.
                NotificationCenter.default.post(name: .backupWizardLocalRecoveryRequest, object: nil)
                #endif
            } label: {
                Label("Read the Recovery guide", systemImage: "book.fill")
            }
            .buttonStyle(.bordered)

            Text("If you lose this device, the Recovery guide walks you through getting your data back on a new one.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Generic step explainer

private struct StepGenericExplainer: View {
    let icon: String
    let title: String
    // Renamed from `body` because that collides with SwiftUI's required `body`
    // property — Swift saw both declarations as the same name and rejected.
    let detailText: String
    let ctaTitle: String
    let ctaHint: String
    let ctaDisabled: Bool
    let isCompleted: Bool
    var action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 44))
                .foregroundStyle(.tint)

            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                .font(.title3.weight(.semibold))

            Text(verbatim: NSLocalizedString(detailText, tableName: "Localizable", bundle: .main, value: detailText, comment: ""))
                .font(.callout)
                .foregroundStyle(.secondary)

            // Show a green confirmation note when one is already configured —
            // but ALWAYS keep the CTA visible too, since users running through
            // the wizard a second time may be setting up an ADDITIONAL copy on
            // a different destination for 3-2-1.
            if isCompleted {
                Label("You already have one of these. Setting up another sends to a different destination — useful for 3-2-1.", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                action()
            } label: {
                Label {
                    Text(verbatim: NSLocalizedString(isCompleted ? "Set up another" : ctaTitle, tableName: "Localizable", bundle: .main, value: isCompleted ? "Set up another" : ctaTitle, comment: ""))
                } icon: {
                    Image(systemName: "plus.circle.fill")
                }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .background(Capsule().fill(.tint))
            .glassEffect(.regular, in: .capsule)
            .disabled(ctaDisabled)

            Text(.init(NSLocalizedString(ctaHint, tableName: "Localizable", bundle: .main, value: ctaHint, comment: "")))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Notifications

/// Channel for child step views to ask ContentView to invoke template flows
/// they don't have direct access to. ContentView observes these in its
/// existing onReceive cluster.
extension Notification.Name {
    static let backupWizardRequestICloudTemplate = Notification.Name("backupWizardRequestICloudTemplate")
    static let backupWizardRequestPhotosTemplate = Notification.Name("backupWizardRequestPhotosTemplate")
    static let backupWizardRequestHomeTemplate = Notification.Name("backupWizardRequestHomeTemplate")
    /// 3-2-1 step's "Encrypted second remote" CTA. Triggers the crypt setup helper.
    static let backupWizardRequestNewRemote = Notification.Name("backupWizardRequestNewRemote")
    /// 3-2-1 step's "Any remote" CTA. Triggers the plain New Remote sheet so the
    /// user can wire up an unencrypted destination (typically a local USB drive).
    static let backupWizardRequestUnencryptedRemote = Notification.Name("backupWizardRequestUnencryptedRemote")
    static let backupWizardRequestRecoveryGuide = Notification.Name("backupWizardRequestRecoveryGuide")
    /// Posted by any view that wants ContentView to open the BackupSetupWizard
    /// sheet (e.g. the Scheduled Syncs ⋯ menu, the Help tab, future onboarding).
    /// ContentView flips its `showingBackupWizard` state in response.
    static let launchBackupSetupWizard = Notification.Name("launchBackupSetupWizard")
    /// Banner CTA / wizard step request: trigger the home-backup template flow
    /// (NSOpenPanel for home folder if not yet granted, then build template).
    /// ScheduledSyncView owns the implementation and observes this; ContentView
    /// posts it after opening the syncs window so the receiver is registered.
    static let requestHomeBackupTemplate = Notification.Name("requestHomeBackupTemplate")
    /// iOS-only: DoneStep posts this so the wizard host (which is itself the
    /// active iOS sheet) can present the Recovery guide as a child sheet.
    /// Routing through ContentView's sheet wouldn't work — iOS won't present
    /// a sheet from a view sitting beneath another active sheet, so the
    /// Recovery guide would queue and only appear after the wizard closes.
    static let backupWizardLocalRecoveryRequest = Notification.Name("backupWizardLocalRecoveryRequest")
    /// iOS-only: the wizard posts this when the user explicitly closes it
    /// via the X or Done button — distinguishing user-initiated close from a
    /// CTA-initiated dismiss. ContentView uses this signal to clear
    /// pendingWizardResumeStep so the NEXT open (from the menu, banner,
    /// settings) starts at .welcome instead of re-entering at the step the
    /// user was on. On a CTA-initiated dismiss this notification is NOT
    /// posted, so the resume target survives until the secondary-sheet
    /// dismiss handler re-presents the wizard.
    static let backupWizardUserDidDismiss = Notification.Name("backupWizardUserDidDismiss")
}
