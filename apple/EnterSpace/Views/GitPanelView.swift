//
//  GitPanelView.swift
//  EnterSpace
//
//  Side panel for the in-app code editor. Shows the current branch, working
//  tree status, and a recent commit list, with toolbar buttons for the common
//  operations (fetch / pull / push / commit). Driven entirely off a
//  per-repository GitService; instances are cached by GitServiceCache so the
//  panel survives editor tab switches without losing state.
//

import SwiftUI
import os.log

private let panelLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "GitPanel")

// MARK: - Cache

/// Process-wide cache so we don't rebuild a GitService each time the user
/// switches editor tabs. Keyed by the repo's working directory path.
@MainActor
final class GitServiceCache {
    static let shared = GitServiceCache()
    private var services: [String: GitService] = [:]

    private init() {}

    func service(for repo: GitRepository) -> GitService {
        if let existing = services[repo.id] { return existing }
        let svc = GitService(repository: repo)
        // Restore the user's previously-pinned SSH key, if any.
        if let id = GitCredentialStore.shared.sshKeyId(forRepoPath: repo.id),
           let key = SSHKeyManager.shared.keys.first(where: { $0.id == id }),
           !key.hasPassphrase,
           let url = SSHKeyManager.shared.materializeKeyToTempFile(key, passphrase: nil) {
            svc.sshKeyPath = url.path
        }
        services[repo.id] = svc
        return svc
    }
}

// MARK: - Panel

struct GitPanelView: View {
    let fileURL: URL?

    @State private var repository: GitRepository?
    @State private var service: GitService?

    var body: some View {
        Group {
            if !GitService.isAvailable {
                unsupportedPlaceholder
            } else if let service, let repository {
                GitPanelContent(service: service, repository: repository)
            } else {
                noRepoPlaceholder
            }
        }
        .onAppear { detectRepository() }
        .onChange(of: fileURL) { _, _ in detectRepository() }
    }

    private func detectRepository() {
        guard GitService.isAvailable else { return }
        guard let url = fileURL else {
            repository = nil
            service = nil
            return
        }
        if let repo = GitRepository.discover(from: url) {
            if repository?.id != repo.id {
                repository = repo
                let svc = GitServiceCache.shared.service(for: repo)
                service = svc
                Task { await svc.refresh() }
            }
        } else {
            repository = nil
            service = nil
        }
    }

    private var unsupportedPlaceholder: some View {
        // Kept for source compatibility — `GitService.isAvailable` is
        // hard-coded `true` now that libgit2 ships in the bundle. The view
        // path here is unreachable in v5+ builds.
        VStack(spacing: 12) {
            Image(systemName: "arrow.triangle.branch")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("Git tooling unavailable.")
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @State private var initInProgress = false
    @State private var initError: String?

    private var noRepoPlaceholder: some View {
        VStack(spacing: 14) {
            Image(systemName: "questionmark.folder")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("No git repository detected for this file.")
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if let parent = candidateInitDirectory {
                VStack(spacing: 6) {
                    Text("Initialize a new repository here?")
                        .font(.caption)
                    Text(parent.path)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Button {
                        initRepository(at: parent)
                    } label: {
                        if initInProgress {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("git init", systemImage: "plus.circle")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(initInProgress)
                }
                .padding(.top, 8)
            }
            if let initError {
                Text(initError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var candidateInitDirectory: URL? {
        guard let url = fileURL else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        let dir = isDir.boolValue ? url : url.deletingLastPathComponent()
        return dir
    }

    private func initRepository(at dir: URL) {
        initInProgress = true
        initError = nil
        Task {
            do {
                _ = try await GitService.runGitOneShot(["init"], in: dir, sshKeyPath: nil)
                await MainActor.run {
                    initInProgress = false
                    detectRepository()
                }
            } catch {
                await MainActor.run {
                    initInProgress = false
                    initError = "git init failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Content

struct GitPanelContent: View {
    @ObservedObject var service: GitService
    let repository: GitRepository

    @State private var commitMessage: String = ""
    @State private var showingCommitSheet = false
    @State private var showingLogSheet = false
    @State private var showingBranchSheet = false
    @State private var showingSSHKeySheet = false
    @State private var showingTokenSheet = false
    @State private var showingIdentitySheet = false
    /// Host extracted from a "No Personal Access Token stored for X" error,
    /// used to pre-fill the Tokens sheet so the user can fix the missing
    /// PAT in one tap instead of typing the host themselves.
    @State private var tokenSheetPrefilledHost: String?
    @State private var operationError: String?
    @State private var showingError = false
    @State private var rebaseOnPull = false
    /// Short-lived, non-modal status banner. Set by `runOp` on success
    /// (e.g. "Fetched origin", "Already up to date") so the user gets a
    /// confirmation that the op actually ran. Cleared automatically.
    @State private var statusBanner: String?
    @State private var statusBannerTask: Task<Void, Never>?
    /// Sheet flag for the detached-HEAD escape — "Save these commits as a
    /// branch" / "Discard and switch to main".
    @State private var showingDetachedEscape = false
    /// Status row the user just clicked, drives the working-tree diff sheet.
    @State private var diffingFile: GitFileStatus?
    /// Stash management sheet flag.
    @State private var showingStashSheet = false
    /// Pending discard target — opens the confirm alert.
    @State private var pendingDiscardEntry: GitFileStatus?
    /// Pending BULK discard (all/unstaged-only) — opens its own confirm alert.
    private enum BulkDiscardKind: Identifiable {
        case all, unstagedOnly
        var id: Int { self == .all ? 0 : 1 }
        var label: String {
            switch self {
            case .all: return "ALL working-tree changes"
            case .unstagedOnly: return "all UNSTAGED changes"
            }
        }
    }
    @State private var pendingBulkDiscard: BulkDiscardKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            statusList
            Divider()
            footer
        }
        .overlay(alignment: .bottom) {
            if let banner = statusBanner {
                Text(banner)
                    .font(.caption)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: statusBanner)
        .sheet(item: $diffingFile) { entry in
            FileDiffSheet(service: service, entry: entry)
        }
        .sheet(isPresented: $showingStashSheet) {
            StashSheet(service: service) { msg in
                await runOp(
                    { try await service.stashPush(message: msg) },
                    successMessage: "Stashed changes"
                )
            } onPop: { idx in
                await runOp(
                    { try await service.stashPop(index: idx) },
                    successMessage: "Popped stash"
                )
            } onDrop: { idx in
                await runOp(
                    { try await service.stashDrop(index: idx) },
                    successMessage: "Dropped stash"
                )
            }
        }
        .sheet(isPresented: $showingDetachedEscape) {
            DetachedHeadEscapeSheet(service: service) { newBranch in
                Task {
                    await runOp(
                        { try await service.checkout(branch: newBranch, create: true) },
                        successMessage: "On branch \(newBranch)"
                    )
                }
            } onCheckoutMain: {
                Task {
                    guard let target = Self.escapeTargetBranch(in: service.branches) else { return }
                    await runOp(
                        { try await service.checkout(branch: target, create: false) },
                        successMessage: "Checked out \(target)"
                    )
                }
            }
        }
        .alert("Git Error", isPresented: $showingError, actions: {
            // No-PAT flow: surface a one-tap "Add Token" that opens the
            // Tokens sheet with the host pre-filled. Keeps the user in the
            // git panel context so they can immediately retry the op.
            if let host = Self.extractMissingPATHost(from: operationError) {
                Button("Add Token for \(host)") {
                    tokenSheetPrefilledHost = host
                    showingTokenSheet = true
                }
                Button("Cancel", role: .cancel) {}
            } else if Self.isMissingIdentityError(operationError) {
                Button("Set Git Identity") {
                    showingIdentitySheet = true
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        }, message: {
            Text(operationError ?? "Unknown error.")
        })
        .alert(
            "Discard changes to \(pendingDiscardEntry?.path ?? "")?",
            isPresented: Binding(
                get: { pendingDiscardEntry != nil },
                set: { if !$0 { pendingDiscardEntry = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingDiscardEntry = nil }
            Button("Discard", role: .destructive) {
                if let entry = pendingDiscardEntry {
                    pendingDiscardEntry = nil
                    Task {
                        await runOp(
                            { try await service.discardChanges(paths: [entry.path]) },
                            successMessage: "Discarded \(entry.path)"
                        )
                    }
                }
            }
        } message: {
            Text("This will reset the working-tree copy back to whatever the index (or HEAD) has. Cannot be undone.")
        }
        .alert(
            "Discard \(pendingBulkDiscard?.label ?? "")?",
            isPresented: Binding(
                get: { pendingBulkDiscard != nil },
                set: { if !$0 { pendingBulkDiscard = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingBulkDiscard = nil }
            Button("Discard", role: .destructive) {
                guard let kind = pendingBulkDiscard else { return }
                pendingBulkDiscard = nil
                let paths: [String]
                switch kind {
                case .all:
                    paths = service.status.map { $0.path }
                case .unstagedOnly:
                    paths = service.status.filter { !$0.isStaged }.map { $0.path }
                }
                Task {
                    await runOp(
                        { try await service.discardChanges(paths: paths) },
                        successMessage: "Discarded \(paths.count) file(s)"
                    )
                }
            }
        } message: {
            Text("Permanently discards working-tree edits for the selected files. Stash first if you might want them back.")
        }
        .sheet(isPresented: $showingCommitSheet) {
            CommitSheet(message: $commitMessage) { msg in
                Task { await runOp { try await service.commit(message: msg, paths: nil) } }
            }
        }
        .sheet(isPresented: $showingLogSheet) {
            GitLogView(service: service)
        }
        .sheet(isPresented: $showingBranchSheet) {
            BranchPickerSheet(service: service)
        }
        .sheet(isPresented: $showingSSHKeySheet) {
            SSHKeyPickerSheet(repository: repository, service: service)
        }
        .sheet(isPresented: $showingTokenSheet, onDismiss: {
            tokenSheetPrefilledHost = nil
        }) {
            TokenManagerSheet(initialHost: tokenSheetPrefilledHost)
        }
        .sheet(isPresented: $showingIdentitySheet) {
            GitIdentitySheet()
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "arrow.triangle.branch")
                Text(service.currentBranch ?? "(detached)")
                    .font(.headline)
                if service.currentBranch == nil {
                    // Detached-HEAD escape — opens a sheet offering "save
                    // current commits as a new branch" or "discard and
                    // switch to main". The most common reason a user is
                    // stuck detached is an accidental commit-in-detached
                    // state, and they want a one-click fix.
                    Button {
                        showingDetachedEscape = true
                    } label: {
                        Label("Fix", systemImage: "wrench.and.screwdriver")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Save HEAD as a branch or check out main")
                }
                Spacer()
                if service.isBusy {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await service.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh")
                .padding(.trailing, 8)
            }
            Text(repository.workingDirectory.lastPathComponent)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            actionRow
        }
        .padding(10)
    }

    private var actionRow: some View {
        // ScrollView lets the action chips overflow horizontally on narrow
        // panel widths instead of clipping or wrapping awkwardly. iOS-style
        // toolbar overflow without the toolbar API headache.
        ScrollView(.horizontal, showsIndicators: false) {
            actionRowContent
        }
    }

    private var actionRowContent: some View {
        HStack(spacing: 6) {
            Button {
                showingCommitSheet = true
            } label: {
                Label("Commit", systemImage: "checkmark.seal")
                    .labelStyle(.iconOnly)
            }
            .help("Commit staged or all changes")
            .disabled(service.status.isEmpty)

            Button {
                showingStashSheet = true
            } label: {
                Label("Stash", systemImage: "tray.and.arrow.down")
                    .labelStyle(.iconOnly)
            }
            .help("Manage stash")

            Button {
                Task { await runOp(
                    { try await service.fetch(remote: "origin") },
                    successMessage: "Fetched origin"
                ) }
            } label: {
                Label("Fetch", systemImage: "arrow.down.to.line")
                    .labelStyle(.iconOnly)
            }
            .help("Fetch from origin")

            Button {
                Task {
                    guard let branch = service.currentBranch else { return }
                    await runOp(
                        { try await service.pull(remote: "origin", branch: branch, rebase: rebaseOnPull) },
                        successMessage: "Pulled origin/\(branch)"
                    )
                }
            } label: {
                Label("Pull", systemImage: "arrow.down")
                    .labelStyle(.iconOnly)
            }
            .help("Pull from origin")
            .disabled(service.currentBranch == nil)

            Button {
                Task {
                    guard let branch = service.currentBranch else { return }
                    await runOp(
                        { try await service.push(remote: "origin", branch: branch, force: false) },
                        successMessage: "Pushed origin/\(branch)"
                    )
                }
            } label: {
                Label("Push", systemImage: "arrow.up")
                    .labelStyle(.iconOnly)
            }
            .help("Push current branch to origin")
            .disabled(service.currentBranch == nil)

            Button {
                showingBranchSheet = true
            } label: {
                Label("Branches", systemImage: "list.bullet.indent")
                    .labelStyle(.iconOnly)
            }
            .help("Switch branch")

            Button {
                showingLogSheet = true
            } label: {
                Label("History", systemImage: "clock")
                    .labelStyle(.iconOnly)
            }
            .help("View commit history")

            Menu {
                Button(role: .destructive) {
                    pendingBulkDiscard = .all
                } label: {
                    Label("Discard ALL working-tree changes (\(service.status.count) file(s))", systemImage: "arrow.uturn.backward")
                }
                .disabled(service.status.isEmpty)

                Button(role: .destructive) {
                    pendingBulkDiscard = .unstagedOnly
                } label: {
                    Label("Discard unstaged only (\(service.status.filter { !$0.isStaged }.count))", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(service.status.filter { !$0.isStaged }.isEmpty)

                Divider()
                Button {
                    let allPaths = service.status.map { $0.path }
                    Task {
                        await runOp(
                            { try await service.stage(paths: allPaths) },
                            successMessage: "Staged \(allPaths.count) file(s)"
                        )
                    }
                } label: {
                    Label("Stage All", systemImage: "checkmark.circle")
                }
                .disabled(service.status.isEmpty || service.status.allSatisfy { $0.isStaged })

                Button {
                    let stagedPaths = service.status.filter { $0.isStaged }.map { $0.path }
                    Task {
                        await runOp(
                            { try await service.unstage(paths: stagedPaths) },
                            successMessage: "Unstaged \(stagedPaths.count) file(s)"
                        )
                    }
                } label: {
                    Label("Unstage All", systemImage: "circle")
                }
                .disabled(service.status.filter { $0.isStaged }.isEmpty)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .help("Bulk actions: discard / stage / unstage")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    // MARK: Status list

    private var statusList: some View {
        Group {
            if service.status.isEmpty {
                VStack {
                    Spacer()
                    Text("Working tree clean.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List(service.status) { entry in
                    HStack(spacing: 6) {
                        // Per-row stage / unstage chip.
                        Button {
                            Task {
                                if entry.isStaged {
                                    await runOp(
                                        { try await service.unstage(paths: [entry.path]) },
                                        successMessage: "Unstaged \(entry.path)"
                                    )
                                } else {
                                    await runOp(
                                        { try await service.stage(paths: [entry.path]) },
                                        successMessage: "Staged \(entry.path)"
                                    )
                                }
                            }
                        } label: {
                            Image(systemName: entry.isStaged ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(entry.isStaged ? .green : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(entry.isStaged ? "Unstage" : "Stage")
                        Button {
                            diffingFile = entry
                        } label: {
                            HStack {
                                statusBadge(for: entry)
                                Text(entry.path)
                                    .font(.system(.body, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            pendingDiscardEntry = entry
                        } label: {
                            Label("Discard", systemImage: "arrow.uturn.backward")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            pendingDiscardEntry = entry
                        } label: {
                            Label("Discard Changes", systemImage: "arrow.uturn.backward")
                        }
                    }
                }
                #if os(macOS)
                .listStyle(.inset(alternatesRowBackgrounds: true))
                #endif
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func statusBadge(for entry: GitFileStatus) -> some View {
        Text(String(entry.indexStatus) + String(entry.workTreeStatus))
            .font(.system(.caption, design: .monospaced).bold())
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(badgeColor(for: entry))
            .cornerRadius(4)
    }

    private func badgeColor(for entry: GitFileStatus) -> Color {
        switch Self.badge(for: entry) {
        case .untracked: return .gray
        case .deleted: return .red
        case .added: return .green
        case .modified: return .orange
        case .other: return .blue
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Rebase on pull", isOn: $rebaseOnPull)
                .font(.caption)
            HStack {
                // SSH Key picker is macOS-only — iOS / tvOS auto-rewrite
                // SSH-form remotes to HTTPS+PAT (libgit2 ships with the
                // exec-based SSH transport, which sandboxed Apple OSes
                // can't run). Hiding the button on those platforms keeps
                // the panel from advertising auth that doesn't apply.
                #if os(macOS)
                Button {
                    showingSSHKeySheet = true
                } label: {
                    Label("SSH Key", systemImage: "key")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                #endif

                Button {
                    showingTokenSheet = true
                } label: {
                    Label("Tokens", systemImage: "lock.shield")
                        .font(.caption)
                }
                .buttonStyle(.borderless)

                Button {
                    showingIdentitySheet = true
                } label: {
                    Label("Identity", systemImage: "person.text.rectangle")
                        .font(.caption)
                }
                .buttonStyle(.borderless)

                Spacer()
            }
        }
        .padding(10)
    }

    // MARK: Helpers

    /// Detect the iOS "missing PAT for SSH-rewritten remote" error and pull
    /// the host out of it so the alert can offer a one-tap "Add Token for X"
    /// CTA. Matches the exact phrasing thrown by GitService.sshRewritePlan —
    /// keep in sync if that copy changes.
    ///
    /// Splits on whitespace (NOT on `.` — host names contain dots) and then
    /// trims trailing sentence punctuation. Earlier version split on the
    /// first `.` and returned "github" instead of "github.com".
    static func extractMissingPATHost(from message: String?) -> String? {
        guard let message,
              let range = message.range(of: "No Personal Access Token stored for ") else {
            return nil
        }
        let afterPrefix = message[range.upperBound...]
        let firstWord = afterPrefix.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let host = firstWord.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
        return host.isEmpty ? nil : host
    }

    /// Match both the friendly "identity not set" error we throw from
    /// `GitService.commit` AND the raw SwiftGitX "config value 'user.name'
    /// / 'user.email' was not found" passthrough — the latter only fires if
    /// somehow `ensureAuthorIdentity` didn't run (e.g. a future code path
    /// commits without going through `GitService.commit`). Either way the
    /// fix is the same: ask the user for an identity.
    static func isMissingIdentityError(_ message: String?) -> Bool {
        guard let message else { return false }
        if message.contains("Git author identity not set") { return true }
        let lowered = message.lowercased()
        if lowered.contains("config value 'user.name'") { return true }
        if lowered.contains("config value 'user.email'") { return true }
        return false
    }

    /// The long-lived local branch the detached-HEAD escape should switch to:
    /// main, then master, then develop, else the first local branch.
    static func escapeTargetBranch(in branches: [GitBranch]) -> String? {
        let candidates = ["main", "master", "develop"]
        let branchNames = branches.filter { !$0.isRemote }.map { $0.name }
        return candidates.first(where: { branchNames.contains($0) }) ?? branchNames.first
    }

    /// Badge colour classification for a status row.
    enum StatusBadge: Equatable { case untracked, deleted, added, modified, other }
    static func badge(for entry: GitFileStatus) -> StatusBadge {
        if entry.isUntracked { return .untracked }
        if entry.isDeleted { return .deleted }
        if entry.isAdded { return .added }
        if entry.isModified { return .modified }
        return .other
    }

    private func runOp(_ block: @escaping () async throws -> Void, successMessage: String? = nil) async {
        do {
            try await block()
            await service.refresh()
            if let successMessage {
                flashStatus(successMessage)
            }
        } catch let e as GitError where e.isInformational {
            // "Already up to date" etc. — show as a soft banner, not an
            // alert, so it reads like Xcode's "no changes to push" rather
            // than a failure dialog.
            flashStatus(e.errorDescription ?? "Already up to date")
            await service.refresh()
        } catch {
            operationError = error.localizedDescription
            showingError = true
            panelLogger.error("git op failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    /// Show a status banner for ~2.5s. Replaces any prior message.
    private func flashStatus(_ message: String) {
        statusBannerTask?.cancel()
        statusBanner = message
        statusBannerTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled {
                await MainActor.run { statusBanner = nil }
            }
        }
    }
}

// MARK: - Stash Sheet

/// Stash management — input field for a new stash message + push button,
/// plus a list of existing stash entries with pop / drop actions.
struct StashSheet: View {
    @ObservedObject var service: GitService
    /// Async callbacks so the sheet can await completion before reloading
    /// the entry list. The previous fire-and-forget shape kicked the reload
    /// before the underlying stash op finished, so the list looked stale
    /// until the user manually re-opened the sheet.
    let onPush: (String?) async -> Void
    let onPop: (Int) async -> Void
    let onDrop: (Int) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newMessage: String = ""
    @State private var entries: [GitStashEntry] = []
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Push card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Stash current changes")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)
                        TextField("Optional message", text: $newMessage)
                            .textFieldStyle(.roundedBorder)
                            #if os(iOS)
                            .autocapitalization(.none)
                            #endif
                        HStack {
                            Spacer()
                            Button {
                                let trimmed = newMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                                let msg = trimmed.isEmpty ? nil : trimmed
                                newMessage = ""
                                // Await the push so the next reload sees
                                // the new entry instead of the stale list.
                                Task {
                                    await onPush(msg)
                                    await reload()
                                }
                            } label: {
                                Label("Stash Push", systemImage: "tray.and.arrow.down")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(service.status.isEmpty)
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.secondary.opacity(0.08))
                    )

                    // Existing entries
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Existing stash entries")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.secondary)
                        if loading {
                            HStack { ProgressView(); Text("Loading…").foregroundColor(.secondary) }
                                .padding(.vertical, 8)
                        } else if let loadError {
                            Text(loadError).foregroundColor(.red)
                        } else if entries.isEmpty {
                            Text("No stash entries.")
                                .foregroundColor(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(entries) { entry in
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(entry.message.isEmpty ? "(no message)" : entry.message)
                                            .font(.body.monospaced())
                                            .lineLimit(3)
                                        Text(entry.date, style: .relative)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                        HStack(spacing: 8) {
                                            Button {
                                                Task {
                                                    await onPop(entry.index)
                                                    await reload()
                                                }
                                            } label: {
                                                Label("Pop", systemImage: "tray.and.arrow.up")
                                            }
                                            Button(role: .destructive) {
                                                Task {
                                                    await onDrop(entry.index)
                                                    await reload()
                                                }
                                            } label: {
                                                Label("Drop", systemImage: "trash")
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.secondary.opacity(0.05))
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("Stash")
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
        .frame(minWidth: 460, idealWidth: 540, minHeight: 360, idealHeight: 480)
        #endif
        .task { await reload() }
    }

    private func reload() async {
        loading = true
        loadError = nil
        do {
            entries = try await service.stashList()
        } catch {
            loadError = error.localizedDescription
        }
        loading = false
    }
}

// MARK: - File Diff Sheet

/// Shown when the user taps a working-tree status row. Loads the unified
/// diff for that single path (staged + unstaged combined) via the service
/// and renders it through the same DiffTextView used by the commit log.
struct FileDiffSheet: View {
    @ObservedObject var service: GitService
    let entry: GitFileStatus

    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var loadError: String?
    @State private var unstaged: String = ""
    @State private var staged: String = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if loading {
                        ProgressView("Loading diff…").padding()
                    } else if let loadError {
                        Text(loadError).foregroundColor(.red)
                    } else {
                        if !staged.isEmpty {
                            sectionHeader("Staged")
                            DiffTextView(diffText: staged)
                        }
                        if !unstaged.isEmpty {
                            sectionHeader("Unstaged")
                            DiffTextView(diffText: unstaged)
                        }
                        if staged.isEmpty && unstaged.isEmpty {
                            Text(entry.isUntracked
                                 ? "Untracked file — no prior content to diff against."
                                 : "No textual diff available.")
                                .foregroundColor(.secondary)
                                .padding()
                        }
                    }
                }
                .padding()
            }
            .navigationTitle(entry.path)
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
        .frame(minWidth: 640, idealWidth: 760, minHeight: 480, idealHeight: 600)
        #endif
        .task { await load() }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundColor(.secondary)
            .padding(.top, 4)
    }

    private func load() async {
        loading = true
        loadError = nil
        do {
            async let u = service.diff(path: entry.path, staged: false)
            async let s = service.diff(path: entry.path, staged: true)
            let (uv, sv) = try await (u, s)
            unstaged = uv
            staged = sv
            // Untracked files have no prior tracked content, so libgit2's
            // diff returns nothing. Synthesize a "+all-lines" diff from the
            // file content directly so the user actually sees what's about
            // to be added — matches `git diff --no-index /dev/null <file>`.
            if entry.isUntracked && unstaged.isEmpty && staged.isEmpty {
                unstaged = synthesizeUntrackedDiff()
            }
        } catch {
            loadError = error.localizedDescription
        }
        loading = false
    }

    /// Build a unified-diff-shaped synthesis where every line of the
    /// untracked file is an addition. Bounded at ~5MB to avoid pegging the
    /// UI on accidentally-checked-in binaries.
    private func synthesizeUntrackedDiff() -> String {
        Self.untrackedDiff(workdir: service.repository.workingDirectory, path: entry.path)
    }

    /// Pure(ish) core of the untracked-file preview, split out so it can be
    /// unit-tested against a temp directory.
    static func untrackedDiff(workdir: URL, path: String) -> String {
        let url = workdir.appendingPathComponent(path)
        let directScope = workdir.startAccessingSecurityScopedResource()
        defer { if directScope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if !directScope, let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
            return ""
        }
        if data.count > 5 * 1024 * 1024 {
            return "diff --git a/\(path) b/\(path)\nnew file (\(data.count) bytes — too large to preview)\n"
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return "diff --git a/\(path) b/\(path)\nnew file (binary, \(data.count) bytes)\n"
        }
        var out = "diff --git a/\(path) b/\(path)\nnew file mode 100644\n--- /dev/null\n+++ b/\(path)\n"
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        out += "@@ -0,0 +1,\(lines.count) @@\n"
        for line in lines {
            out += "+"
            out += String(line)
            out += "\n"
        }
        return out
    }
}

// MARK: - Detached HEAD Escape Sheet

/// Surfaced when the user clicks "Fix" on a detached-HEAD repo. Two paths:
/// promote the current commits to a fresh branch (preserving them), or
/// abandon and check out a known long-lived branch (main / master / dev).
struct DetachedHeadEscapeSheet: View {
    @ObservedObject var service: GitService
    let onCreateBranch: (String) -> Void
    let onCheckoutMain: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newBranchName: String = "fix-detached-\(Int(Date().timeIntervalSince1970))"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("HEAD is detached — any commits you make here are not on a named branch and will be hard to find later. Pick a way to fix it:")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }

                Section("Save current commits as a new branch") {
                    TextField("Branch name", text: $newBranchName)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        #endif
                    Button {
                        let trimmed = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onCreateBranch(trimmed)
                        dismiss()
                    } label: {
                        Label("Create branch & switch", systemImage: "plus.rectangle.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                }

                Section("Discard and switch") {
                    Text("Pick a long-lived branch to switch to. Local-only commits made while detached will be unreachable.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(role: .destructive) {
                        onCheckoutMain()
                        dismiss()
                    } label: {
                        Label("Checkout main / master / develop", systemImage: "arrow.uturn.backward")
                    }
                }
            }
            .navigationTitle("Detached HEAD")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 420, idealHeight: 480)
        #endif
    }
}

// MARK: - Commit Sheet

struct CommitSheet: View {
    @Binding var message: String
    let onCommit: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                TextEditor(text: $message)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 140)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.3))
                    )
                    .padding(16)
            }
            .navigationTitle("Commit")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Commit") {
                        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onCommit(trimmed)
                        message = ""
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 540, minHeight: 280, idealHeight: 360)
        #endif
    }
}

// MARK: - Branch Picker

struct BranchPickerSheet: View {
    @ObservedObject var service: GitService
    @Environment(\.dismiss) private var dismiss
    @State private var newBranchName: String = ""
    @State private var error: String?
    /// Pending delete target — opens the confirm alert. libgit2 will refuse
    /// to delete the currently-checked-out branch (and so does the service
    /// layer), so we only show the trash chip on non-current local branches.
    @State private var pendingDeleteBranch: GitBranch?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                List {
                    Section("Local") {
                        ForEach(service.branches.filter { !$0.isRemote }) { branch in
                            branchRow(branch)
                        }
                    }
                    Section("Remote") {
                        ForEach(service.branches.filter { $0.isRemote }) { branch in
                            branchRow(branch)
                        }
                    }
                }
                HStack(spacing: 8) {
                    // Glass-effect pill text input on iOS to match the
                    // rest of the v5 UI controls. macOS uses the
                    // standard rounded-border style native to settings
                    // sheets there.
                    TextField("New branch name", text: $newBranchName)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .rect(cornerRadius: 22))
                        #else
                        .textFieldStyle(.roundedBorder)
                        #endif
                    Button {
                        let n = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !n.isEmpty else { return }
                        Task {
                            do {
                                try await service.checkout(branch: n, create: true)
                                await service.refresh()
                                newBranchName = ""
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    } label: {
                        Text("Create")
                            .fontWeight(.semibold)
                            #if os(iOS)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            #endif
                    }
                    #if os(iOS)
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                    .opacity(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    #else
                    .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    #endif
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                if let error {
                    Text(error).font(.caption).foregroundColor(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("Branches")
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
        .frame(minWidth: 460, idealWidth: 540, minHeight: 380, idealHeight: 480)
        #endif
        .alert(
            "Delete branch \(pendingDeleteBranch?.name ?? "")?",
            isPresented: Binding(
                get: { pendingDeleteBranch != nil },
                set: { if !$0 { pendingDeleteBranch = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingDeleteBranch = nil }
            Button("Delete", role: .destructive) {
                guard let b = pendingDeleteBranch else { return }
                pendingDeleteBranch = nil
                Task {
                    do {
                        try await service.deleteBranch(b.name)
                        await service.refresh()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Removes the local branch ref. Commits unique to this branch may become unreachable unless they exist on another branch.")
        }
    }

    private func branchRow(_ branch: GitBranch) -> some View {
        HStack(spacing: 8) {
            if branch.isCurrent {
                Image(systemName: "checkmark")
                    .foregroundColor(.accentColor)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(.clear)
            }
            Text(branch.name)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if !branch.isCurrent {
                if !branch.isRemote {
                    Button("Checkout") {
                        Task {
                            do {
                                try await service.checkout(branch: branch.name, create: false)
                                await service.refresh()
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                }
                Button("Merge") {
                    Task {
                        do {
                            try await service.merge(branch: branch.name)
                            await service.refresh()
                            dismiss()
                        } catch let e as GitError where e.isInformational {
                            self.error = e.errorDescription ?? "Up to date"
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderless)
                .help("Merge \(branch.name) into the current branch")
                if !branch.isRemote {
                    Button(role: .destructive) {
                        pendingDeleteBranch = branch
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete branch \(branch.name)")
                }
            }
        }
    }
}

// MARK: - SSH Key Picker

struct SSHKeyPickerSheet: View {
    let repository: GitRepository
    @ObservedObject var service: GitService
    @StateObject private var sshManager = SSHKeyManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var passphrase: String = ""
    @State private var passphraseKey: SSHKey?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Used as GIT_SSH_COMMAND for push / pull / fetch on SSH-based remotes.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                if sshManager.keys.isEmpty {
                    Spacer()
                    Text("No SSH keys available. Add one in the SSH Key Manager.")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    Spacer()
                } else {
                    List {
                        ForEach(sshManager.keys) { key in
                            keyRow(key)
                        }
                    }
                    #if os(macOS)
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    #endif
                }

                if let key = passphraseKey {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Passphrase for \(key.name)").font(.caption)
                        SecureField("Passphrase", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                        HStack {
                            Spacer()
                            Button("Cancel") {
                                passphraseKey = nil
                                passphrase = ""
                            }
                            Button("Unlock") {
                                apply(key: key, passphrase: passphrase)
                            }
                            .keyboardShortcut(.defaultAction)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }

                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("SSH Key")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button(role: .destructive) {
                        GitCredentialStore.shared.setSSHKeyId(nil, forRepoPath: repository.id)
                        service.sshKeyPath = nil
                        dismiss()
                    } label: {
                        Label("Clear", systemImage: "xmark.circle")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 360, idealHeight: 460)
        #endif
    }

    private func keyRow(_ key: SSHKey) -> some View {
        let pinnedId = GitCredentialStore.shared.sshKeyId(forRepoPath: repository.id)
        let isSelected = pinnedId == key.id
        return HStack {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundColor(isSelected ? .accentColor : .secondary)
            VStack(alignment: .leading) {
                Text(key.name).font(.body)
                Text("\(key.keyType.displayName) · \(key.fingerprintPreview)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if key.hasPassphrase {
                passphraseKey = key
                passphrase = ""
            } else {
                apply(key: key, passphrase: nil)
            }
        }
    }

    private func apply(key: SSHKey, passphrase: String?) {
        guard let url = sshManager.materializeKeyToTempFile(key, passphrase: passphrase) else {
            error = "Could not materialize key (wrong passphrase?)."
            return
        }
        service.sshKeyPath = url.path
        GitCredentialStore.shared.setSSHKeyId(key.id, forRepoPath: repository.id)
        passphraseKey = nil
        self.passphrase = ""
        dismiss()
    }
}

// MARK: - Token Manager

struct TokenManagerSheet: View {
    @StateObject private var store = GitCredentialStore.shared
    @Environment(\.dismiss) private var dismiss
    /// Host name pre-filled when the sheet opens (e.g. user tapped
    /// "Add Token for github.com" from a missing-PAT git error). Nil when
    /// the user opened the sheet from the toolbar without context.
    let initialHost: String?
    @State private var host: String = ""
    @State private var token: String = ""
    @State private var hosts: [String] = []
    @State private var error: String?

    init(initialHost: String? = nil) {
        self.initialHost = initialHost
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Used to construct https://<user>:<token>@host/... for clone / pull / push on HTTPS remotes.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                List {
                    Section("Saved Tokens") {
                        if hosts.isEmpty {
                            Text("No tokens saved yet.").font(.callout).foregroundColor(.secondary)
                        } else {
                            ForEach(hosts, id: \.self) { h in
                                HStack {
                                    Text(h).font(.system(.body, design: .monospaced))
                                    Spacer()
                                    Button("Remove", role: .destructive) {
                                        do {
                                            try store.deleteToken(host: h)
                                            reloadHosts()
                                        } catch {
                                            self.error = error.localizedDescription
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    Section("Add or Update") {
                        TextField("Host (e.g. github.com)", text: $host)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        SecureField("Token", text: $token)
                        // One-tap shortcut to the host's "create new token"
                        // page so the user doesn't have to hunt through
                        // settings menus on github.com / gitlab.com / etc.
                        if let url = Self.tokenCreationURL(for: host) {
                            Link(destination: url) {
                                Label("Generate token on \(host)…", systemImage: "arrow.up.right.square")
                                    .font(.callout)
                            }
                        }
                        Button("Save") {
                            let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
                            let t = token
                            guard !h.isEmpty, !t.isEmpty else { return }
                            do {
                                try store.setToken(t, host: h)
                                host = ""
                                token = ""
                                reloadHosts()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                        .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || token.isEmpty)
                    }
                }
                #if os(macOS)
                .listStyle(.inset(alternatesRowBackgrounds: true))
                #endif

                if let error {
                    Text(error).font(.caption).foregroundColor(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("Tokens")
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
        .frame(minWidth: 480, idealWidth: 540, minHeight: 420, idealHeight: 520)
        #endif
        .onAppear {
            reloadHosts()
            if host.isEmpty, let prefilled = initialHost, !prefilled.isEmpty {
                host = prefilled
            }
        }
    }

    /// Per-host "create token" deep link. Pre-checks `repo` scope where the
    /// host's URL allows it (GitHub does), so the user gets to "paste" with
    /// the right scope already selected.
    static func tokenCreationURL(for host: String) -> URL? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !h.isEmpty else { return nil }
        switch GitHostKind.detect(host: h) {
        case .github:
            return URL(string: "https://\(h)/settings/tokens/new?description=Enter%20Space&scopes=repo")
        case .gitlab:
            return URL(string: "https://\(h)/-/user_settings/personal_access_tokens")
        case .bitbucket:
            return URL(string: "https://bitbucket.org/account/settings/app-passwords/new")
        case .gitea:
            return URL(string: "https://\(h)/user/settings/applications")
        case .other:
            return URL(string: "https://\(h)")
        }
    }

    private func reloadHosts() {
        hosts = store.storedHosts()
    }
}

// MARK: - Identity Sheet

/// Captures the global git author identity (name + email) used to materialise
/// `user.name` / `user.email` into each repo's local config right before a
/// commit. Without these libgit2's commit path throws "config value
/// 'user.name' was not found" — the panel surfaces a "Set Git Identity" CTA
/// from the alert when that error fires, which routes here.
struct GitIdentitySheet: View {
    @StateObject private var store = GitIdentityStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var email: String = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Text("Used as `user.name` / `user.email` on every commit you make from this device. Doesn't roam — each device has its own.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                List {
                    Section("Author") {
                        TextField("Name (e.g. Ada Lovelace)", text: $name)
                            #if os(iOS)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            #endif
                        TextField("Email (e.g. ada@example.com)", text: $email)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.emailAddress)
                            .autocorrectionDisabled()
                            #endif
                    }
                }
                #if os(macOS)
                .listStyle(.inset(alternatesRowBackgrounds: true))
                #endif
            }
            .navigationTitle("Git Identity")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                    }
                    .disabled(
                        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 240, idealHeight: 280)
        #endif
        .onAppear {
            name = store.name
            email = store.email
        }
    }
}
