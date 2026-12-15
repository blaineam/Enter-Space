//
//  DestinationCleanupView.swift
//  Enter Space
//
//  The window in front of `DestinationCleanup`.
//
//  WHAT THIS SCREEN IS FOR
//  -----------------------
//  Two shipped releases put junk on people's remotes that the exclusions now prevent going forward
//  but can never remove: 411 GB of NSItemProvider staging, and a `Docker.raw` stored at its sparse
//  apparent size of 3.6 TiB. This is where that gets taken back off.
//
//  THREE RULES THIS SCREEN OBEYS
//  -----------------------------
//  1. SCANNING IS NOT DELETING, AND LOOKS LIKE IT. The first button reads the destination and
//     nothing else. There is no path from opening this sheet to a deletion that does not pass
//     through a list the user has seen and a confirmation naming the count and the size.
//
//  2. EVERY LINE SAYS WHY IT IS THERE. Not "3.6 TB — remove?" but "reports 3.6 TB, holds 4.5 GB",
//     or the exact built-in rule the path matched. A delete list the user cannot audit is a delete
//     list the user has to take on faith, and this one is proposing to remove files from their
//     only offsite copy.
//
//  3. INFERENCE IS SEPARATED FROM EVIDENCE, VISIBLY. Files matched by name, or measured sparse on
//     the local disk, are evidence: pre-ticked, one button. Files that are merely very large are
//     an inference from the one number a remote can report, and they live in their own section,
//     unticked, behind a separate switch the user has to reach for. `DestinationCleanupRunner`
//     enforces the same split independently — the UI is not the only thing standing between an
//     unexplained file and a deletion.
//
//  WHY THE SIZES LOOK WRONG, AND WHY THAT IS CORRECT
//  -------------------------------------------------
//  A reclaim figure here is what the DESTINATION is storing, not what the file contains. For the
//  sparse case those differ by a factor of 800, and the destination's number is the true one for
//  this purpose: it is the bytes being paid for and the bytes that come back. The row shows both
//  so the difference is never a surprise.
//

import SwiftUI

struct DestinationCleanupView: View {

    let sync: ScheduledSync
    /// Injectable so the previews below can render every state without an rclone daemon — and so
    /// nothing in a preview can reach a real destination.
    let remote: DestinationCleanupRemote

    @Environment(\.dismiss) private var dismiss
    @StateObject private var ackGate = DestructiveTaskGate()

    enum Phase {
        case idle
        case scanning
        case loaded(DestinationCleanupPlan)
        case deleting
        case finished(DestinationCleanupOutcome)
        case problem(String)
    }

    @State private var phase: Phase
    @State private var selection: Set<String>
    /// The second gesture that arms the unexplained section. Deliberately not remembered between
    /// scans — each scan re-earns it.
    @State private var reviewedUnexplained: Bool
    @State private var confirming = false
    /// Testability seam: start the scan as soon as the sheet appears, as if the button was pressed.
    private let scanOnAppear: Bool

    /// `initialPhase`, `initialSelection`, `initialReviewed` and `scanOnAppear` exist so a test can
    /// put the sheet in any state without pressing buttons; the app only ever uses the defaults.
    init(sync: ScheduledSync,
         remote: DestinationCleanupRemote = RcloneDestinationCleanupRemote(),
         initialPhase: Phase = .idle,
         initialSelection: Set<String> = [],
         initialReviewed: Bool = false,
         scanOnAppear: Bool = false) {
        self.sync = sync
        self.remote = remote
        self.scanOnAppear = scanOnAppear
        _phase = State(initialValue: initialPhase)
        _selection = State(initialValue: initialSelection)
        _reviewedUnexplained = State(initialValue: initialReviewed)
    }

    private var runner: DestinationCleanupRunner {
        DestinationCleanupRunner(remote: remote)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Clean Up Destination")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 580, minHeight: 480)
        #endif
        .task {
            if scanOnAppear { await scan() }
        }
    }

    // MARK: - Phases

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .idle:
            introduction
        case .scanning:
            progress("Reading \(sync.destinationDescription)…")
        case .loaded(let plan):
            results(plan)
        case .deleting:
            progress("Removing files…")
        case .finished(let outcome):
            summary(outcome)
        case .problem(let text):
            notice(text, systemImage: "exclamationmark.triangle")
        }
    }

    /// Nothing has been read yet, and nothing will be until the button is pressed.
    private var introduction: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Look for junk already at the destination")
                .font(.headline)
            Text("Enter Space skips temporary files, caches and disk images on every run — but a backup made before those rules existed may still be storing them. This reads \(sync.destinationDescription) and shows you what it finds. Nothing is removed until you say so.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            Button("Scan Destination") { Task { await scan() } }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func progress(_ label: String) -> some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 420)
            Button("Scan Again") { Task { await scan() } }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Results

    @ViewBuilder
    private func results(_ plan: DestinationCleanupPlan) -> some View {
        if plan.isEmpty {
            notice("Nothing to clean up. Scanned \(plan.objectsScanned.formatted()) file\(plan.objectsScanned == 1 ? "" : "s") at \(sync.destinationDescription) and found none that the built-in rules would skip.",
                   systemImage: "checkmark.circle")
        } else {
            VStack(spacing: 0) {
                List {
                    Section {
                        Text("Scanned \(plan.objectsScanned.formatted()) files (\(bytes(plan.bytesScanned))) at \(sync.destinationDescription).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        ForEach(plan.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                    }

                    if !plan.confidentCandidates.isEmpty {
                        Section {
                            ForEach(plan.confidentCandidates) { candidate in
                                row(candidate)
                            }
                        } header: {
                            HStack {
                                Text("Safe to remove — \(plan.confidentCandidates.count) file\(plan.confidentCandidates.count == 1 ? "" : "s"), \(bytes(plan.confidentBytes))")
                                Spacer()
                                Button(allConfidentSelected(plan) ? "Deselect All" : "Select All") {
                                    toggleAll(plan)
                                }
                                .font(.callout)
                                .buttonStyle(.plain)
                                .foregroundStyle(.tint)
                            }
                        } footer: {
                            Text("Each of these either matches a built-in exclusion rule or was measured on this \(DeviceIdentifier.kindName) as mostly empty space.")
                        }
                    }

                    if !plan.unexplainedCandidates.isEmpty {
                        Section {
                            Toggle(isOn: $reviewedUnexplained) {
                                Text("I've reviewed these and want to remove the ones I tick")
                                    .font(.callout)
                            }
                            .onChange(of: reviewedUnexplained) { _, armed in
                                // Disarming must also drop anything already ticked, or the switch
                                // would only be advisory and a stale tick could still be submitted.
                                if !armed {
                                    selection.subtract(plan.unexplainedCandidates.map(\.relativePath))
                                }
                            }
                            ForEach(plan.unexplainedCandidates) { candidate in
                                row(candidate).disabled(!reviewedUnexplained)
                            }
                        } header: {
                            Text("Worth a look — \(plan.unexplainedCandidates.count) large file\(plan.unexplainedCandidates.count == 1 ? "" : "s")")
                        } footer: {
                            Text("Nothing here is known to be junk. A remote can only report a file's claimed size, and there was no copy on this \(DeviceIdentifier.kindName) to measure — so these are large files that might be a stranded disk image, or might be exactly what you meant to back up.")
                        }
                    }
                }

                footerBar(plan)
            }
        }
    }

    private func row(_ candidate: DestinationCleanupCandidate) -> some View {
        Button {
            if selection.contains(candidate.relativePath) {
                selection.remove(candidate.relativePath)
            } else {
                selection.insert(candidate.relativePath)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selection.contains(candidate.relativePath)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(candidate.relativePath)
                                     ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .imageScale(.large)

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.relativePath)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(explanation(candidate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Text(bytes(candidate.size))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Why this file is on the list, in the user's terms. Never a bare size.
    private func explanation(_ candidate: DestinationCleanupCandidate) -> String {
        switch candidate.reason {
        case .defaultExclude(let pattern):
            return "Matches the built-in rule \(pattern)"
        case .sparseAtSource(let m):
            let claimed = bytes(m.apparentBytes)
            let real = bytes(m.allocatedBytes)
            return "The copy on this \(DeviceIdentifier.kindName) reports \(claimed) but holds \(real) — the destination is storing the empty space as real data"
        case .largeUnexplainedObject:
            return "Large, and there is no copy on this \(DeviceIdentifier.kindName) to check it against"
        }
    }

    private func footerBar(_ plan: DestinationCleanupPlan) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(selection.count) selected")
                    .font(.callout.weight(.medium))
                Text(bytes(plan.bytes(for: selection)) + " to reclaim")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove Selected…") { ackGate.run(destructive: true) { confirming = true } }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(selection.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .destructiveTaskGate(ackGate)
        .confirmationDialog(
            "Remove \(selection.count) file\(selection.count == 1 ? "" : "s") from \(sync.destinationDescription)?",
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button("Remove \(selection.count) File\(selection.count == 1 ? "" : "s")", role: .destructive) {
                Task { await delete(plan) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This frees \(bytes(plan.bytes(for: selection))) and cannot be undone. These files are removed from the backup only — nothing on this \(DeviceIdentifier.kindName) is touched.")
        }
    }

    // MARK: - Outcome

    private func summary(_ outcome: DestinationCleanupOutcome) -> some View {
        List {
            Section {
                Label("Removed \(outcome.deletedCount) file\(outcome.deletedCount == 1 ? "" : "s"), reclaiming \(bytes(outcome.deletedBytes))",
                     systemImage: "checkmark.circle")
            }

            // Both of these are things the user asked for and did not get, so neither is collapsed
            // away or summarised as a count. See the runner's outcome type.
            if !outcome.refusedPaths.isEmpty {
                Section {
                    ForEach(outcome.refusedPaths, id: \.path) { refusal in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(refusal.path)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("Not removed because \(refusal.reason).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("Kept — \(outcome.refusedPaths.count)")
                } footer: {
                    Text("Enter Space re-checks every file at the moment of deletion. These no longer had a reason behind them, so they were left alone.")
                }
            }

            if !outcome.failedPaths.isEmpty {
                Section("Couldn't remove — \(outcome.failedPaths.count)") {
                    ForEach(outcome.failedPaths, id: \.path) { failure in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(failure.path)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(failure.error)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            Section {
                Button("Scan Again") { Task { await scan() } }
            }
        }
    }

    // MARK: - Actions

    private func scan() async {
        phase = .scanning
        selection = []
        reviewedUnexplained = false
        do {
            let plan = try await runner.scan(sync: sync)
            selection = plan.defaultSelection
            phase = .loaded(plan)
        } catch let refusal as DestinationCleanupRefusal {
            phase = .problem(refusal.errorDescription ?? "This sync can't be cleaned up.")
        } catch {
            phase = .problem("Couldn't read \(sync.destinationDescription): \(error.localizedDescription)")
        }
    }

    private func delete(_ plan: DestinationCleanupPlan) async {
        phase = .deleting
        let outcome = await runner.delete(
            plan: plan,
            approving: selection,
            sync: sync,
            allowUnexplained: reviewedUnexplained
        )
        phase = .finished(outcome)
    }

    // MARK: - Helpers

    private func allConfidentSelected(_ plan: DestinationCleanupPlan) -> Bool {
        !plan.confidentCandidates.isEmpty
            && plan.confidentCandidates.allSatisfy { selection.contains($0.relativePath) }
    }

    private func toggleAll(_ plan: DestinationCleanupPlan) {
        let paths = plan.confidentCandidates.map(\.relativePath)
        if allConfidentSelected(plan) {
            selection.subtract(paths)
        } else {
            selection.formUnion(paths)
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}

// MARK: - Previews

#if DEBUG

/// Preview-only remote. Every preview below uses one, so nothing here can reach a real
/// destination, and the sizes are the real numbers from the two incidents.
private struct PreviewCleanupRemote: DestinationCleanupRemote {
    let objects: [DestinationObject]
    func listObjects(fs: String) async throws -> [DestinationObject] { objects }
    func deleteObject(fs: String, remote: String) async throws {}
}

private func previewSync() -> ScheduledSync {
    ScheduledSync(
        name: "Home backup",
        sourcePath: NSHomeDirectory(),
        sourceRemote: nil,
        destinationPath: "Backup/Home",
        destinationRemote: "Stronghold",
        syncType: .sync,
        triggers: []
    )
}

/// The state that matters: the 411 GB of staging and a 3.6 TiB disk image, side by side with a
/// large file nothing can explain.
#Preview("Findings") {
    DestinationCleanupView(
        sync: previewSync(),
        remote: PreviewCleanupRemote(objects: [
            DestinationObject(
                relativePath: "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
                size: 3_958_241_161_216),
            DestinationObject(
                relativePath: "Library/Containers/com.blaineam.Ari/Data/tmp/TemporaryItems/"
                    + ".com.apple.Foundation.NSItemProvider.TJuHh6/Apps/Haven/HavenFFI.xcframework/x.h",
                size: 214_748_364_800),
            DestinationObject(relativePath: "Library/Caches/com.apple.Safari/Cache.db",
                              size: 1_073_741_824),
            DestinationObject(relativePath: "Archive/unknown-blob.img", size: 42_949_672_960),
        ])
    )
}

#Preview("Nothing to do") {
    DestinationCleanupView(
        sync: previewSync(),
        remote: PreviewCleanupRemote(objects: [
            DestinationObject(relativePath: "Documents/Taxes/2024.pdf", size: 2_000_000),
        ])
    )
}

#endif
