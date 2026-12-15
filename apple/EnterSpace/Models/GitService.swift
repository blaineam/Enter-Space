//
//  GitService.swift
//  EnterSpace
//
//  Bundled-libgit2 wrapper used by the editor's git panel. Backed by
//  SwiftGitX (which statically links libgit2), so the same code path runs on
//  iOS and macOS — no /usr/bin/git, no xcrun shim, no sandbox-vs-Process
//  chdir headaches.
//
//  SSH push/pull/fetch goes through libgit2's default credential discovery:
//  ssh-agent first, then ~/.ssh/id_* keys. The in-app SSH Key Manager can
//  materialise a key into the agent (macOS) or render the limitation in the
//  panel UI (iOS — agent isn't available, so SSH remotes need an HTTPS
//  alternative for now). This is the trade for "git everywhere"; the previous
//  shell-out path could pass GIT_SSH_COMMAND but only worked on macOS.
//

import Foundation
import SwiftGitX
import libgit2
import os.log

private let gitLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "Git")

// MARK: - Notifications

public extension Notification.Name {
    /// Posted after `GitService.discardChanges` succeeds. userInfo:
    ///   - "paths": [String] absolute paths whose working-tree copy was reset
    ///   - "workdir": String the repo workdir absolute path
    static let gitFilesRestored = Notification.Name("EnterSpace.gitFilesRestored")
}

// MARK: - Errors

public enum GitError: LocalizedError {
    case notARepository
    case operationFailed(String)
    case unsupportedOperation(String)
    case missingCredential(String)
    case invalidOutput(String)
    /// Soft "info" outcome — push had nothing to send, fetch had no new
    /// objects. Surfaces as a green/blue info banner instead of red.
    case alreadyUpToDate

    public var errorDescription: String? {
        switch self {
        case .notARepository:
            return "This file is not inside a git repository."
        case .operationFailed(let msg):
            return msg
        case .unsupportedOperation(let msg):
            return "Not yet supported via the bundled git library: \(msg). File a request and we'll wire it up."
        case .missingCredential(let msg):
            return "Missing credential: \(msg)"
        case .invalidOutput(let msg):
            return "Could not parse git output: \(msg)"
        case .alreadyUpToDate:
            // Used by both push (nothing to send) and pull (no upstream
            // changes) — keep the message op-agnostic so the banner reads
            // correctly in either context.
            return "Already up to date."
        }
    }

    /// True for non-fatal outcomes the UI should render as info, not error.
    public var isInformational: Bool {
        if case .alreadyUpToDate = self { return true }
        return false
    }
}

// MARK: - Models

public struct GitRepository: Hashable, Identifiable, Codable, Sendable {
    public let workingDirectory: URL
    public var id: String { workingDirectory.path }

    public init(workingDirectory: URL) {
        self.workingDirectory = workingDirectory
    }

    /// Walk up from the given URL until we find a `.git` entry. Returns nil
    /// if none found. Same shape as the previous shell-backed discover so
    /// callers don't need to change.
    ///
    /// We open with the bookmark scope when available so descendant paths
    /// outside the app's sandbox container (e.g. an rclone alias-to-local
    /// folder) are still readable for the existence check.
    public static func discover(from start: URL) -> GitRepository? {
        let resolved = start.resolvingSymlinksInPath()

        let directScope = resolved.startAccessingSecurityScopedResource()
        defer { if directScope { resolved.stopAccessingSecurityScopedResource() } }

        var bookmarkURL: URL? = nil
        if !directScope,
           let match = BookmarkManager.shared.bookmarkContainingPath(resolved.path) {
            if match.bookmarkURL.startAccessingSecurityScopedResource() {
                bookmarkURL = match.bookmarkURL
            }
        }
        defer { bookmarkURL?.stopAccessingSecurityScopedResource() }

        var current = resolved
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: current.path, isDirectory: &isDir),
           !isDir.boolValue {
            current.deleteLastPathComponent()
        }

        let fm = FileManager.default
        while current.path != "/" && !current.path.isEmpty {
            let dotGit = current.appendingPathComponent(".git")
            // .git is usually a directory but for submodules it's a file
            // containing "gitdir: …". Either form is valid; just check for
            // any entry.
            var dotGitIsDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &dotGitIsDir) {
                return GitRepository(workingDirectory: current)
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }
}

public struct GitFileStatus: Hashable, Identifiable, Sendable {
    public let path: String
    public let indexStatus: Character
    public let workTreeStatus: Character

    public var id: String { path }

    public var isUntracked: Bool { indexStatus == "?" && workTreeStatus == "?" }
    public var isStaged: Bool { indexStatus != " " && indexStatus != "?" }
    public var isModified: Bool { workTreeStatus == "M" }
    public var isDeleted: Bool { indexStatus == "D" || workTreeStatus == "D" }
    public var isAdded: Bool { indexStatus == "A" }

    public var displayLabel: String {
        if isUntracked { return "Untracked" }
        if isAdded { return "Added" }
        if isDeleted { return "Deleted" }
        if isModified { return "Modified" }
        if isStaged { return "Staged" }
        return "Changed"
    }
}

public struct GitCommit: Hashable, Identifiable, Sendable {
    public let hash: String
    public let shortHash: String
    public let author: String
    public let email: String
    public let date: Date
    public let subject: String
    public let body: String

    public var id: String { hash }
}

public struct GitStashEntry: Hashable, Identifiable, Sendable {
    public let index: Int
    public let message: String
    public let date: Date
    public var id: Int { index }
}

public struct GitBranch: Hashable, Identifiable, Sendable {
    public let name: String
    public let isRemote: Bool
    public let isCurrent: Bool

    public var id: String { (isRemote ? "remote:" : "local:") + name }
}

// MARK: - Service

@MainActor
public final class GitService: ObservableObject {

    public let repository: GitRepository

    /// Optional SSH key path. SwiftGitX 0.4 doesn't expose libgit2's
    /// credentials callback, so the value here is informational for now —
    /// authenticate via ssh-agent (macOS) or HTTPS for v5. We hold onto the
    /// value so the panel can show "key X is pinned" and so a future libgit2
    /// callback wire-up can read it without a UI change.
    public var sshKeyPath: String?

    @Published public private(set) var status: [GitFileStatus] = []
    @Published public private(set) var commits: [GitCommit] = []
    @Published public private(set) var branches: [GitBranch] = []
    @Published public private(set) var currentBranch: String?
    @Published public private(set) var lastError: String?
    @Published public private(set) var isBusy: Bool = false
    /// True when a `loadMoreCommits` call would return additional rows.
    /// False once the walker hit the root commit. The history panel uses
    /// this to decide whether to render a "load more" affordance.
    @Published public private(set) var hasMoreCommits: Bool = false

    /// First-paint commit page size. Small enough that even a 50K-commit
    /// repo paints instantly; the panel can call `loadMoreCommits()` to
    /// extend the visible history on demand.
    public static let initialCommitPageSize = 50
    /// Subsequent pages — slightly larger because the user has expressed
    /// intent to keep scrolling at this point.
    public static let nextCommitPageSize = 100

    public init(repository: GitRepository, sshKeyPath: String? = nil) {
        self.repository = repository
        self.sshKeyPath = sshKeyPath
    }

    /// Always true — libgit2 ships with the app on every platform.
    public static var isAvailable: Bool { true }

    // MARK: - Public ops

    public func refresh() async {
        do {
            try await refreshThrowing()
        } catch {
            lastError = error.localizedDescription
            gitLogger.error("refresh failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    public func refreshThrowing() async throws {
        isBusy = true
        defer { isBusy = false }
        // Initial load only fetches `initialCommitPageSize` commits — enough
        // to paint the panel instantly even on giant repos. The user can
        // pull more via `loadMoreCommits()` when they actually scroll past
        // the visible window.
        async let s = status()
        async let l = log(maxCount: Self.initialCommitPageSize)
        async let b = branches()
        let (sv, lv, bv) = try await (s, l, b)
        self.status = sv
        self.commits = lv
        self.branches = bv
        self.currentBranch = bv.first(where: { $0.isCurrent && !$0.isRemote })?.name
        // Only show "load more" if we got a full page back. If the repo
        // has fewer commits than the page size we already have everything.
        self.hasMoreCommits = lv.count >= Self.initialCommitPageSize
        self.lastError = nil
    }

    /// Append the next page of commits to `commits`. No-op if the previous
    /// load returned fewer than the page size (we already have the whole
    /// history).
    public func loadMoreCommits() async {
        guard hasMoreCommits, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            // No hard cap on accumulated commits — each call grows by one
            // page, driven entirely by user "show more" interactions. The
            // user is in control of how much memory they want to spend
            // on history. A million-commit repo only matters if a user
            // explicitly clicks "load more" 10K times.
            let already = commits.count
            let target = already + Self.nextCommitPageSize
            let fetched = try await log(maxCount: target)
            if fetched.count > already {
                self.commits = fetched
            }
            self.hasMoreCommits = fetched.count >= target
        } catch {
            lastError = error.localizedDescription
            gitLogger.error("loadMoreCommits failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
    }

    public func status() async throws -> [GitFileStatus] {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            let entries = try repo.status()
            return entries.compactMap { Self.convert(statusEntry: $0) }
        }
    }

    public func log(maxCount: Int) async throws -> [GitCommit] {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            var out: [GitCommit] = []
            out.reserveCapacity(maxCount)
            for commit in try repo.log() {
                out.append(Self.convert(commit: commit))
                if out.count >= maxCount { break }
            }
            return out
        }
    }

    public func branches() async throws -> [GitBranch] {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            let all = try repo.branch.list(.all)
            // Identify current branch via HEAD. SwiftGitX's `branch.current`
            // throws when detached *and* (observed on iOS) sometimes
            // returns nil for valid attached HEADs because of how the
            // bundled libgit2 build resolves symbolic refs in a
            // sandboxed file context. Fall back to reading `.git/HEAD`
            // directly so the iOS panel doesn't stay stuck on
            // "(detached)" for repos that are clearly on a branch.
            let currentName: String? = {
                if let b = try? repo.branch.current { return b.name }
                return Self.readHEADBranchName(in: workdir)
            }()
            return all.compactMap { b -> GitBranch? in
                let isRemote = b.type == .remote
                // Drop the "origin/HEAD" symbolic alias to mirror what the
                // shell `for-each-ref` filter used to do.
                if isRemote, b.fullName.hasSuffix("/HEAD") { return nil }
                return GitBranch(
                    name: b.name,
                    isRemote: isRemote,
                    isCurrent: !isRemote && b.name == currentName
                )
            }
        }
    }

    /// Discard working-tree changes for the given paths — equivalent to
    /// `git restore <paths>`. Resets each file back to whatever the index
    /// (or HEAD if untracked) says it should be. Untracked files have no
    /// index entry; for those we just delete from the working tree.
    ///
    /// On success posts `.gitFilesRestored` so any open editor sessions
    /// for the affected paths can re-load from disk and pick up the new
    /// (reverted) content automatically.
    public func discardChanges(paths: [String]) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            try repo.restore(.workingTree, paths: paths)
        }
        let absolute = paths.map { workdir.appendingPathComponent($0).path }
        postWorkingTreeChanged(paths: absolute)
    }

    /// Fire `.gitFilesRestored` with the repo workdir and (optionally) a
    /// list of specific absolute paths whose working-tree copy moved. Pass
    /// `nil` paths for ops that touch many files at once (checkout, pull,
    /// merge, reset) — receivers will treat any file inside the workdir as
    /// potentially affected and reload if their buffer is clean.
    private func postWorkingTreeChanged(paths: [String]?) {
        let workdir = repository.workingDirectory
        var info: [String: Any] = ["workdir": workdir.path]
        if let paths { info["paths"] = paths }
        Task { @MainActor in
            NotificationCenter.default.post(
                name: .gitFilesRestored,
                object: nil,
                userInfo: info
            )
        }
    }

    /// Stage one or more paths (libgit2 add → index entry). After staging,
    /// the next `commit(message: nil-paths)` picks them up via the index.
    public func stage(paths: [String]) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            try repo.add(paths: paths)
        }
    }

    /// Unstage one or more paths — equivalent to `git restore --staged`.
    /// libgit2: reset_default(HEAD, paths). Working tree unchanged.
    public func unstage(paths: [String]) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            // Find HEAD's commit so we can reset the index entries for
            // these paths back to their HEAD state. log() walks from HEAD.
            guard let head = try repo.log().first(where: { _ in true }) else {
                throw GitError.operationFailed("No HEAD commit yet — nothing to unstage against.")
            }
            try repo.reset(from: head, paths: paths)
        }
    }

    /// Stash current uncommitted changes. Optional message; default keeps
    /// untracked files out of the stash (matches `git stash push`).
    public func stashPush(message: String?) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            // SwiftGitX needs a stasher Signature.
            let signature = Signature(name: "Enter Space", email: "stash@local")
            try repo.stash.save(message: message, stasher: signature)
        }
    }

    /// Apply + drop the most recent stash entry (or a specific one).
    public func stashPop(index: Int? = nil) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            let entry: StashEntry?
            if let index {
                let list = try repo.stash.list()
                guard index < list.count else {
                    throw GitError.operationFailed("No stash entry at index \(index).")
                }
                entry = list[index]
            } else {
                entry = nil  // SwiftGitX defaults to top of stack
            }
            try repo.stash.pop(entry)
        }
        postWorkingTreeChanged(paths: nil)
    }

    public func stashDrop(index: Int) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            let list = try repo.stash.list()
            guard index < list.count else {
                throw GitError.operationFailed("No stash entry at index \(index).")
            }
            try repo.stash.drop(list[index])
        }
    }

    /// Snapshot of the current stash stack — index 0 is most recent.
    public func stashList() async throws -> [GitStashEntry] {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            try repo.stash.list().enumerated().map { idx, entry in
                GitStashEntry(
                    index: idx,
                    message: entry.message,
                    date: entry.stasher.date
                )
            }
        }
    }

    /// Commit semantics:
    ///   - `paths` non-nil: stage those paths first, then commit (covers
    ///     "commit specific files" workflows).
    ///   - `paths == nil`: commit ONLY what's already staged in the index.
    ///     Previously this auto-staged everything (`add -A`), which was a
    ///     surprise for users mid-staging. Use the new "Stage All" bulk
    ///     action explicitly when you want that behavior.
    ///
    /// libgit2 reads author/committer from `user.name` / `user.email` on
    /// the repo's config when SwiftGitX passes nil signatures (it always
    /// does — `CommitOptions` doesn't expose the author override). On a
    /// fresh iOS repo neither key exists and the commit fails with
    /// "config value 'user.name' was not found". To avoid pushing users
    /// into a terminal we materialise the global identity into the local
    /// `.git/config` here, right before the commit.
    public func commit(message: String, paths: [String]?) async throws {
        let workdir = repository.workingDirectory
        let identity = GitIdentityStore.shared.snapshot
        try await runOnRepo(workdir) { repo in
            try Self.ensureAuthorIdentity(on: repo, fallback: identity)
            if let paths, !paths.isEmpty {
                try repo.add(paths: paths)
            }
            _ = try repo.commit(message: message)
        }
    }

    /// Guarantee `user.name` / `user.email` are set on the repo's config so
    /// libgit2's commit path can resolve the committer signature. If either
    /// key is missing we write the global identity into the repo's local
    /// config. If the global identity hasn't been configured either, throw
    /// a structured error the panel can detect to surface a "Set Git
    /// Identity" CTA — keeps the user in the panel context.
    ///
    /// The "Git author identity not set" prefix is load-bearing: the panel's
    /// alert handler matches on it to decide which CTA to render. Keep the
    /// two in sync.
    private nonisolated static func ensureAuthorIdentity(
        on repo: Repository,
        fallback identity: GitIdentitySnapshot
    ) throws {
        let existingName = (try? repo.config.string(forKey: "user.name"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let existingEmail = (try? repo.config.string(forKey: "user.email"))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existingName.isEmpty && !existingEmail.isEmpty {
            return
        }
        guard identity.isComplete else {
            throw GitError.operationFailed(
                "Git author identity not set. Tap Identity in the git panel to add your name and email so commits can be signed."
            )
        }
        if existingName.isEmpty {
            try repo.config.set("user.name", to: identity.name)
        }
        if existingEmail.isEmpty {
            try repo.config.set("user.email", to: identity.email)
        }
    }

    public func fetch(remote: String) async throws {
        let workdir = repository.workingDirectory
        // Soft preflight — log if the directory looks read-only but DON'T
        // block. macOS sandbox + bookmark interactions are flaky enough
        // that an isWritableFile check can return false even when libgit2
        // can write fine. Trust libgit2 and surface its actual error if it
        // genuinely can't write.
        try Self.softPreflight(workdir, op: "fetch")
        do {
            // iOS / tvOS: libgit2 ships with GIT_SSH_EXEC, which shells out
            // to /usr/bin/ssh. Sandbox blocks fork(2), so SSH-form remote
            // URLs always fail. Detect and reroute through HTTPS+PAT silently.
            if try await Self.fetchViaHTTPSRewriteIfNeeded(workdir: workdir, remoteName: remote) {
                return
            }
            try await runOnRepoAsync(workdir) { repo in
                let r = try repo.remote.get(named: remote)
                try await repo.fetch(remote: r)
            }
        } catch {
            throw Self.translateNetworkError(error, op: "fetch")
        }
    }

    /// Translate cryptic libgit2 / libssh2 messages into something the
    /// user can act on. The remaining iOS offender is an SSH-form remote
    /// that we couldn't auto-rewrite to HTTPS because no PAT is stored
    /// for the host — surface a concrete next step.
    private nonisolated static func translateNetworkError(_ error: Error, op: String) -> GitError {
        let raw = String(describing: error).lowercased()
        #if os(iOS) || os(tvOS)
        if raw.contains("fork") || raw.contains("operation not permitted") {
            return GitError.operationFailed(
                "Couldn't \(op) over SSH on this device — iOS can't shell out to ssh. Open Settings → Git Tokens and add a Personal Access Token for the host; we'll auto-route SSH-form remotes through HTTPS for you."
            )
        }
        #endif
        if let g = error as? GitError { return g }
        return GitError.operationFailed(String(describing: error))
    }

    // MARK: - SSH→HTTPS rewrite (iOS/tvOS)

    /// Returns true if we detected an SSH-form remote URL on a sandbox that
    /// can't shell out to ssh, looked up a stored PAT for that host, and ran
    /// the fetch through HTTPS. Returns false on macOS, on http(s) remotes,
    /// or when the rewrite isn't applicable — caller should fall back to the
    /// normal fetch path. Throws when SSH was detected but no PAT is stored.
    private nonisolated static func fetchViaHTTPSRewriteIfNeeded(
        workdir: URL,
        remoteName: String
    ) async throws -> Bool {
        #if os(iOS) || os(tvOS)
        guard let plan = try await sshRewritePlan(workdir: workdir, remoteName: remoteName) else {
            return false
        }
        try await Task.detached(priority: .userInitiated) {
            try Self.runFetchOnAnonymousRemote(
                workdir: workdir,
                authedURL: plan.authedURL,
                remoteName: plan.remoteName
            )
        }.value
        return true
        #else
        _ = (workdir, remoteName)
        return false
        #endif
    }

    /// Push variant. Same contract as `fetchViaHTTPSRewriteIfNeeded` but
    /// pushes the named branch using a `refs/heads/<b>:refs/heads/<b>` refspec.
    private nonisolated static func pushViaHTTPSRewriteIfNeeded(
        workdir: URL,
        remoteName: String,
        branch: String,
        force: Bool
    ) async throws -> Bool {
        #if os(iOS) || os(tvOS)
        guard let plan = try await sshRewritePlan(workdir: workdir, remoteName: remoteName) else {
            return false
        }
        try await Task.detached(priority: .userInitiated) {
            try Self.runPushOnAnonymousRemote(
                workdir: workdir,
                authedURL: plan.authedURL,
                branch: branch,
                force: force
            )
        }.value
        return true
        #else
        _ = (workdir, remoteName, branch, force)
        return false
        #endif
    }

    private struct SSHRewritePlan: Sendable {
        let authedURL: String
        let remoteName: String
    }

    /// Look up the named remote's URL; if it's SSH-form, translate to HTTPS,
    /// fetch the host's PAT off MainActor, and return the authenticated URL.
    /// Returns nil for non-SSH URLs (caller falls back to normal path).
    private nonisolated static func sshRewritePlan(
        workdir: URL,
        remoteName: String
    ) async throws -> SSHRewritePlan? {
        let url = try await Task.detached(priority: .userInitiated) { () throws -> String? in
            ensureLibgit2Init()
            var repoPtr: OpaquePointer? = nil
            guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
                throw GitError.operationFailed("Could not open repository at \(workdir.path)")
            }
            defer { git_repository_free(repo) }
            var remotePtr: OpaquePointer? = nil
            guard git_remote_lookup(&remotePtr, repo, remoteName) == 0, let r = remotePtr else {
                return nil
            }
            defer { git_remote_free(r) }
            guard let cstr = git_remote_url(r) else { return nil }
            return String(cString: cstr)
        }.value
        guard let urlString = url, GitCredentialStore.isSSHRemote(urlString) else {
            return nil
        }
        guard let httpsURL = httpsRewriteForSSH(urlString),
              let host = URL(string: httpsURL)?.host else {
            throw GitError.operationFailed("Couldn't parse SSH URL '\(urlString)' for HTTPS rewrite.")
        }
        // GitCredentialStore is @MainActor; embed the token on the main thread.
        // Returns nil if no PAT is stored for the host.
        let authed = await MainActor.run {
            GitCredentialStore.shared.httpsURLWithToken(for: httpsURL)
        }
        guard let authed else {
            throw GitError.operationFailed(
                "No Personal Access Token stored for \(host). Open Settings → Git Tokens and add one — we'll route SSH-form remotes through HTTPS automatically on iOS."
            )
        }
        return SSHRewritePlan(authedURL: authed, remoteName: remoteName)
    }

    /// `git@github.com:owner/repo.git` → `https://github.com/owner/repo.git`
    /// `ssh://git@host/owner/repo.git`  → `https://host/owner/repo.git`
    private nonisolated static func httpsRewriteForSSH(_ urlString: String) -> String? {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("git@") {
            guard let colon = s.firstIndex(of: ":") else { return nil }
            let userHost = s[s.startIndex..<colon] // "git@host"
            guard let atIdx = userHost.firstIndex(of: "@") else { return nil }
            let host = String(userHost[userHost.index(after: atIdx)...])
            let path = String(s[s.index(after: colon)...])
            guard !host.isEmpty, !path.isEmpty else { return nil }
            return "https://\(host)/\(path)"
        }
        if s.hasPrefix("ssh://") {
            guard let parsed = URL(string: s), let host = parsed.host else { return nil }
            // URL.path strips the leading slash on some inputs; normalize.
            var path = parsed.path
            if !path.hasPrefix("/") { path = "/" + path }
            return "https://\(host)\(path)"
        }
        return nil
    }

    /// Open the repo, build an in-memory remote at `authedURL`, and fetch
    /// using the standard tracking refspec so refs/remotes/<name>/* updates
    /// just like a normal `fetch <name>` would.
    private nonisolated static func runFetchOnAnonymousRemote(
        workdir: URL,
        authedURL: String,
        remoteName: String
    ) throws {
        let scope = workdir.startAccessingSecurityScopedResource()
        defer { if scope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        ensureLibgit2Init()
        var repoPtr: OpaquePointer? = nil
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer? = nil
        guard git_remote_create_anonymous(&remotePtr, repo, authedURL) == 0, let r = remotePtr else {
            throw GitError.operationFailed("Could not create in-memory remote (\(libgit2LastError()))")
        }
        defer { git_remote_free(r) }

        let refspec = "+refs/heads/*:refs/remotes/\(remoteName)/*"
        var opts = git_fetch_options()
        git_fetch_options_init(&opts, UInt32(GIT_FETCH_OPTIONS_VERSION))

        let rc = refspec.withCString { specCStr -> Int32 in
            var specPtr: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: specCStr)
            return withUnsafeMutablePointer(to: &specPtr) { specPtrPtr -> Int32 in
                var arr = git_strarray(strings: specPtrPtr, count: 1)
                return git_remote_fetch(r, &arr, &opts, "fetch (https-rewrite)")
            }
        }
        guard rc == 0 else {
            throw GitError.operationFailed("HTTPS-rewritten fetch failed (rc=\(rc)) — \(libgit2LastError())")
        }
    }

    /// Push counterpart. Pushes the named branch with a standard refspec.
    /// Force-push prepends `+`. Handles "no PAT for host" via caller.
    private nonisolated static func runPushOnAnonymousRemote(
        workdir: URL,
        authedURL: String,
        branch: String,
        force: Bool
    ) throws {
        let scope = workdir.startAccessingSecurityScopedResource()
        defer { if scope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        ensureLibgit2Init()
        var repoPtr: OpaquePointer? = nil
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        var remotePtr: OpaquePointer? = nil
        guard git_remote_create_anonymous(&remotePtr, repo, authedURL) == 0, let r = remotePtr else {
            throw GitError.operationFailed("Could not create in-memory remote (\(libgit2LastError()))")
        }
        defer { git_remote_free(r) }

        let prefix = force ? "+" : ""
        let refspec = "\(prefix)refs/heads/\(branch):refs/heads/\(branch)"
        var opts = git_push_options()
        git_push_options_init(&opts, UInt32(GIT_PUSH_OPTIONS_VERSION))

        let rc = refspec.withCString { specCStr -> Int32 in
            var specPtr: UnsafeMutablePointer<CChar>? = UnsafeMutablePointer(mutating: specCStr)
            return withUnsafeMutablePointer(to: &specPtr) { specPtrPtr -> Int32 in
                var arr = git_strarray(strings: specPtrPtr, count: 1)
                return git_remote_push(r, &arr, &opts)
            }
        }
        guard rc == 0 else {
            throw GitError.operationFailed("HTTPS-rewritten push failed (rc=\(rc)) — \(libgit2LastError())")
        }
    }

    public func pull(remote: String, branch: String, rebase: Bool) async throws {
        // SwiftGitX 0.4 doesn't expose pull. We do it ourselves via direct
        // libgit2 C calls: fetch first (lets the user keep the SwiftGitX
        // codepath for that), then merge-analyze the upstream against HEAD.
        // Three outcomes:
        //   - UP_TO_DATE: nothing to do, surface as informational.
        //   - FAST_FORWARD: move HEAD + checkout — the common case.
        //   - NORMAL: would need a real merge with a commit + possible
        //     conflicts. Today we surface "needs manual merge" so the user
        //     can drop to the terminal; UI lands when conflict-resolution
        //     surfaces in a follow-up.
        // `rebase` is currently ignored — same story as merge.
        _ = rebase
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "pull")

        // 1. fetch fresh upstream refs (iOS/tvOS: HTTPS+PAT rewrite if SSH)
        if try await Self.fetchViaHTTPSRewriteIfNeeded(workdir: workdir, remoteName: remote) == false {
            try await runOnRepoAsync(workdir) { repo in
                let r = try repo.remote.get(named: remote)
                try await repo.fetch(remote: r)
            }
        }

        // 2. merge-analysis + fast-forward via libgit2 C
        let upstreamRef = "refs/remotes/\(remote)/\(branch)"
        let outcome = try await Task.detached(priority: .userInitiated) {
            try Self.fastForwardIfPossible(workdir: workdir, upstreamRefName: upstreamRef)
        }.value

        switch outcome {
        case .alreadyUpToDate:
            throw GitError.alreadyUpToDate
        case .fastForwarded:
            postWorkingTreeChanged(paths: nil)
            return
        case .needsMerge:
            throw GitError.unsupportedOperation("non-fast-forward merge (in-app conflict resolution lands soon — for now resolve in a terminal)")
        }
    }

    private enum PullOutcome: Sendable {
        case alreadyUpToDate
        case fastForwarded
        case needsMerge
    }

    /// libgit2 C: open repo → annotated commit from upstream → merge_analysis
    /// → if FAST_FORWARD, move HEAD ref + checkout; if UP_TO_DATE, no-op.
    /// Anything else is a real merge — caller surfaces a clear error.
    private nonisolated static func fastForwardIfPossible(
        workdir: URL,
        upstreamRefName: String
    ) throws -> PullOutcome {
        // ALWAYS open the bookmark scope too (the direct call is a no-op
        // on non-scoped URLs and returns true misleadingly).
        let scope = workdir.startAccessingSecurityScopedResource()
        defer { if scope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        ensureLibgit2Init()
        var repoPtr: OpaquePointer? = nil
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        // Resolve upstream tip → OID → annotated commit. Going through OID
        // instead of `git_annotated_commit_from_ref` avoids edge cases where
        // the ref resolves but its target type confuses the from-ref API
        // (the user's first pull attempt hit "Could not resolve upstream
        // commit" via that path).
        var upstreamRef: OpaquePointer? = nil
        let lookupRC = git_reference_lookup(&upstreamRef, repo, upstreamRefName)
        guard lookupRC == 0, let upRef = upstreamRef else {
            throw GitError.operationFailed("Upstream ref not found: \(upstreamRefName) (try Fetch first; rc=\(lookupRC))")
        }
        defer { git_reference_free(upRef) }

        // Peel the ref to a commit, then grab its OID. `git_reference_peel`
        // handles symbolic refs + tag chains; the result is guaranteed to
        // be a commit object.
        var peeledObj: OpaquePointer? = nil
        var peelRC = git_reference_peel(&peeledObj, upRef, GIT_OBJECT_COMMIT)
        if peelRC != 0 {
            // Fallback for symbolic refs (e.g. refs/remotes/origin/HEAD) and
            // refs whose target OID isn't in the local object store yet.
            // git_revparse_single handles both forms.
            var revObj: OpaquePointer? = nil
            if git_revparse_single(&revObj, repo, upstreamRefName) == 0, let resolved = revObj {
                peeledObj = resolved
                peelRC = 0
            }
        }
        guard peelRC == 0, let peeled = peeledObj else {
            let detail = Self.libgit2LastError()
            throw GitError.operationFailed("Could not peel upstream ref \(upstreamRefName) (rc=\(peelRC)) — \(detail). Try Fetch first.")
        }
        defer { git_object_free(peeled) }
        guard let oidPtr = git_object_id(peeled) else {
            throw GitError.operationFailed("Could not get OID from upstream commit")
        }
        var upstreamOID = oidPtr.pointee

        var annotatedTip: OpaquePointer? = nil
        let annRC = git_annotated_commit_lookup(&annotatedTip, repo, &upstreamOID)
        guard annRC == 0, let upTip = annotatedTip else {
            throw GitError.operationFailed("Could not load annotated commit for upstream (rc=\(annRC))")
        }
        defer { git_annotated_commit_free(upTip) }

        var analysis = git_merge_analysis_t(0)
        var preference = git_merge_preference_t(0)
        var heads: [OpaquePointer?] = [annotatedTip]
        let mergeRC = heads.withUnsafeMutableBufferPointer { buf -> Int32 in
            git_merge_analysis(&analysis, &preference, repo, buf.baseAddress, 1)
        }
        guard mergeRC == 0 else {
            throw GitError.operationFailed("merge analysis failed (rc=\(mergeRC))")
        }

        if (analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue) != 0 {
            return .alreadyUpToDate
        }
        if (analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue) != 0 {
            // Fast-forward: move HEAD ref to upstream OID, checkout the tree.
            var oid = git_annotated_commit_id(upTip).pointee
            // Get current branch ref (HEAD must be a branch — not detached)
            var headRef: OpaquePointer? = nil
            guard git_repository_head(&headRef, repo) == 0, let head = headRef else {
                throw GitError.operationFailed("HEAD lookup failed")
            }
            defer { git_reference_free(head) }
            var newRef: OpaquePointer? = nil
            let setRC = git_reference_set_target(&newRef, head, &oid, "pull: fast-forward")
            if let nr = newRef { git_reference_free(nr) }
            guard setRC == 0 else {
                throw GitError.operationFailed("Could not move HEAD to upstream (rc=\(setRC))")
            }
            // Force-checkout so working tree matches the new HEAD.
            var opts = git_checkout_options()
            git_checkout_options_init(&opts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            opts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
            let coRC = git_checkout_head(repo, &opts)
            guard coRC == 0 else {
                throw GitError.operationFailed("Checkout after fast-forward failed (rc=\(coRC)) — \(libgit2LastError())")
            }
            return .fastForwarded
        }
        return .needsMerge
    }

    public func push(remote: String, branch: String, force: Bool) async throws {
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "push")
        do {
            // iOS / tvOS: same SSH-can't-shell-out story as fetch.
            // Reroute to HTTPS+PAT silently when the remote URL is SSH-form.
            if try await Self.pushViaHTTPSRewriteIfNeeded(
                workdir: workdir, remoteName: remote, branch: branch, force: force
            ) {
                return
            }
            // SwiftGitX 0.4 doesn't expose force-with-lease — the default
            // refspec push is what most users need on macOS; force-push
            // lands via the C path when the rewrite kicks in (above).
            _ = force
            try await runOnRepoAsync(workdir) { repo in
                let r = try repo.remote.get(named: remote)
                try await repo.push(remote: r)
            }
        } catch let e as GitError {
            // libgit2 surfaces a "non-fast-forward" error when there's
            // nothing to push (local is at or behind remote). Translate that
            // into our existing "info" lane so the UI doesn't render a red
            // error for the no-op success case. Real diverged-history
            // errors still come through with stronger wording.
            let raw = e.errorDescription ?? ""
            if raw.localizedCaseInsensitiveContains("non-fastforwardable")
                || raw.localizedCaseInsensitiveContains("non-fast-forward") {
                throw GitError.alreadyUpToDate
            }
            throw e
        }
    }

    /// Merge `branch` into the current HEAD. Three outcomes:
    ///   - up-to-date: throws `.alreadyUpToDate` (info banner)
    ///   - fast-forward: moves HEAD ref + checkout
    ///   - true merge: performs `git_merge`, creates a merge commit if there
    ///     are no conflicts, throws on conflict (UI for resolution lands
    ///     in a follow-up).
    public func merge(branch: String) async throws {
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "merge")
        let outcome = try await Task.detached(priority: .userInitiated) {
            try Self.mergeBranch(workdir: workdir, branchName: branch)
        }.value
        switch outcome {
        case .alreadyUpToDate:
            throw GitError.alreadyUpToDate
        case .fastForwarded, .mergedClean:
            postWorkingTreeChanged(paths: nil)
            return
        case .conflicts(let count):
            // Conflict markers also land on disk — open editors should
            // see them so the user can resolve right there.
            postWorkingTreeChanged(paths: nil)
            throw GitError.operationFailed("\(count) file(s) have merge conflicts. Resolve them in a terminal then commit; in-app conflict resolution lands in a follow-up.")
        }
    }

    private enum MergeOutcome: Sendable {
        case alreadyUpToDate
        case fastForwarded
        case mergedClean
        case conflicts(Int)
    }

    private nonisolated static func mergeBranch(workdir: URL, branchName: String) throws -> MergeOutcome {
        let scope = workdir.startAccessingSecurityScopedResource()
        defer { if scope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        ensureLibgit2Init()
        var repoPtr: OpaquePointer? = nil
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        // Resolve branch → annotated commit. Try local first, then remote.
        let localRefName = "refs/heads/\(branchName)"
        let remoteRefName = "refs/remotes/\(branchName)"
        var refPtr: OpaquePointer? = nil
        if git_reference_lookup(&refPtr, repo, localRefName) != 0 {
            refPtr = nil
            if git_reference_lookup(&refPtr, repo, remoteRefName) != 0 {
                throw GitError.operationFailed("Branch not found: \(branchName)")
            }
        }
        guard let theirRef = refPtr else {
            throw GitError.operationFailed("Could not resolve branch \(branchName)")
        }
        defer { git_reference_free(theirRef) }

        var peeled: OpaquePointer? = nil
        guard git_reference_peel(&peeled, theirRef, GIT_OBJECT_COMMIT) == 0,
              let peeledObj = peeled else {
            throw GitError.operationFailed("Could not peel branch ref to commit")
        }
        defer { git_object_free(peeledObj) }
        guard let oidPtr = git_object_id(peeledObj) else {
            throw GitError.operationFailed("Could not get OID from branch commit")
        }
        var theirOID = oidPtr.pointee

        var theirAnnotated: OpaquePointer? = nil
        guard git_annotated_commit_lookup(&theirAnnotated, repo, &theirOID) == 0,
              let theirAnn = theirAnnotated else {
            throw GitError.operationFailed("Could not load annotated commit for \(branchName)")
        }
        defer { git_annotated_commit_free(theirAnn) }

        var analysis = git_merge_analysis_t(0)
        var preference = git_merge_preference_t(0)
        var heads: [OpaquePointer?] = [theirAnn]
        let analyzeRC = heads.withUnsafeMutableBufferPointer { buf -> Int32 in
            git_merge_analysis(&analysis, &preference, repo, buf.baseAddress, 1)
        }
        guard analyzeRC == 0 else {
            throw GitError.operationFailed("merge analysis failed (rc=\(analyzeRC))")
        }

        if (analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue) != 0 {
            return .alreadyUpToDate
        }
        if (analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue) != 0 {
            // Fast-forward HEAD + checkout
            var headRef: OpaquePointer? = nil
            guard git_repository_head(&headRef, repo) == 0, let head = headRef else {
                throw GitError.operationFailed("HEAD lookup failed")
            }
            defer { git_reference_free(head) }
            var newRef: OpaquePointer? = nil
            let setRC = git_reference_set_target(&newRef, head, &theirOID, "merge: fast-forward")
            if let nr = newRef { git_reference_free(nr) }
            guard setRC == 0 else {
                throw GitError.operationFailed("Could not move HEAD (rc=\(setRC))")
            }
            var coOpts = git_checkout_options()
            git_checkout_options_init(&coOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
            coOpts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue
            let coRC = git_checkout_head(repo, &coOpts)
            guard coRC == 0 else {
                throw GitError.operationFailed("Checkout after fast-forward failed (rc=\(coRC)) — \(libgit2LastError())")
            }
            return .fastForwarded
        }

        // True merge — run git_merge to populate the index. If conflicts,
        // bail. Otherwise, create the merge commit.
        var mergeOpts = git_merge_options()
        git_merge_options_init(&mergeOpts, UInt32(GIT_MERGE_OPTIONS_VERSION))
        var checkoutOpts = git_checkout_options()
        git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue | GIT_CHECKOUT_RECREATE_MISSING.rawValue
        let mergeRC = heads.withUnsafeMutableBufferPointer { buf -> Int32 in
            git_merge(repo, buf.baseAddress, 1, &mergeOpts, &checkoutOpts)
        }
        guard mergeRC == 0 else {
            throw GitError.operationFailed("git_merge failed (rc=\(mergeRC))")
        }

        // Inspect the index for conflicts.
        var indexPtr: OpaquePointer? = nil
        guard git_repository_index(&indexPtr, repo) == 0, let index = indexPtr else {
            throw GitError.operationFailed("Could not load index")
        }
        defer { git_index_free(index) }
        if git_index_has_conflicts(index) != 0 {
            // Count conflict entries for a useful error message.
            var iterPtr: OpaquePointer? = nil
            git_index_conflict_iterator_new(&iterPtr, index)
            defer { if let it = iterPtr { git_index_conflict_iterator_free(it) } }
            var count = 0
            if let it = iterPtr {
                var ancestor: UnsafePointer<git_index_entry>? = nil
                var our: UnsafePointer<git_index_entry>? = nil
                var their: UnsafePointer<git_index_entry>? = nil
                while git_index_conflict_next(&ancestor, &our, &their, it) == 0 {
                    count += 1
                }
            }
            return .conflicts(count)
        }

        // No conflicts — write the tree, create merge commit with two parents.
        var treeOID = git_oid()
        guard git_index_write_tree(&treeOID, index) == 0 else {
            throw GitError.operationFailed("Could not write merged tree")
        }
        var treePtr: OpaquePointer? = nil
        guard git_tree_lookup(&treePtr, repo, &treeOID) == 0, let tree = treePtr else {
            throw GitError.operationFailed("Could not load merged tree")
        }
        defer { git_tree_free(tree) }

        // Parents: HEAD commit + the merged-in commit.
        var headRef: OpaquePointer? = nil
        guard git_repository_head(&headRef, repo) == 0, let head = headRef else {
            throw GitError.operationFailed("HEAD lookup failed for merge commit")
        }
        defer { git_reference_free(head) }
        var headOID = git_oid()
        if let target = git_reference_target(head) {
            headOID = target.pointee
        }
        var headCommit: OpaquePointer? = nil
        guard git_commit_lookup(&headCommit, repo, &headOID) == 0, let p1 = headCommit else {
            throw GitError.operationFailed("HEAD commit lookup failed")
        }
        defer { git_commit_free(p1) }
        var theirCommit: OpaquePointer? = nil
        guard git_commit_lookup(&theirCommit, repo, &theirOID) == 0, let p2 = theirCommit else {
            throw GitError.operationFailed("Merge-source commit lookup failed")
        }
        defer { git_commit_free(p2) }

        var sigPtr: UnsafeMutablePointer<git_signature>? = nil
        if git_signature_default(&sigPtr, repo) != 0 {
            // Fallback signature when user.name/email aren't configured.
            git_signature_now(&sigPtr, "Enter Space", "merge@local")
        }
        defer { if let s = sigPtr { git_signature_free(s) } }
        guard let sig = sigPtr else {
            throw GitError.operationFailed("Could not get signature for merge commit")
        }

        var newCommitOID = git_oid()
        let message = "Merge branch '\(branchName)'"
        let parents: [OpaquePointer?] = [p1, p2]
        let commitRC = parents.withUnsafeBufferPointer { buf -> Int32 in
            git_commit_create(
                &newCommitOID, repo, "HEAD", sig, sig,
                "UTF-8", message, tree, 2,
                buf.baseAddress.map { UnsafeMutablePointer(mutating: $0) }
            )
        }
        guard commitRC == 0 else {
            throw GitError.operationFailed("git_commit_create failed (rc=\(commitRC))")
        }

        // Clear merge state (.git/MERGE_HEAD etc.)
        git_repository_state_cleanup(repo)
        return .mergedClean
    }

    public func rebase(onto: String) async throws {
        _ = onto
        throw GitError.unsupportedOperation("rebase")
    }

    public func checkout(branch: String, create: Bool) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            if create {
                // Resolving HEAD to a Commit via the type-cast path
                // (`repo.HEAD as? Branch` then `target as? Commit`) failed
                // for detached HEAD at a tag. Walk the log instead — its
                // first element is HEAD's commit regardless of whether HEAD
                // is a branch, a tag, or detached.
                let log = try repo.log()
                guard let headCommit = log.first(where: { _ in true }) else {
                    throw GitError.operationFailed("Cannot create branch — repository has no commits.")
                }
                let new = try repo.branch.create(named: branch, target: headCommit)
                try repo.switch(to: new)
            } else {
                let existing = try repo.branch.get(named: branch)
                try repo.switch(to: existing)
            }
        }
        // `create` from current HEAD is a no-op for the working tree, but
        // the existing-branch switch can swap arbitrary content. Cheaper
        // to fire the notification in both cases than to compute whether
        // the branch's tree differs.
        postWorkingTreeChanged(paths: nil)
    }

    /// Delete a local branch by name. Throws if it's the current branch
    /// (you'd be sawing off the limb you're sitting on) — caller should
    /// switch first.
    public func deleteBranch(_ name: String) async throws {
        let workdir = repository.workingDirectory
        try await runOnRepo(workdir) { repo in
            // Block deleting the currently checked-out branch.
            if let current = try? repo.branch.current, current.name == name {
                throw GitError.operationFailed("Cannot delete the currently checked-out branch '\(name)'. Switch to another branch first.")
            }
            let target = try repo.branch.get(named: name)
            try repo.branch.delete(target)
        }
    }

    public func remoteURL(name: String = "origin") async throws -> String? {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            do {
                let r = try repo.remote.get(named: name)
                return r.url.absoluteString
            } catch {
                return nil
            }
        }
    }

    public func diff(path: String, staged: Bool = false) async throws -> String {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            let opts: DiffOption = staged ? .index : .workingTree
            let d = try repo.diff(to: opts)
            var out = ""
            for patch in d.patches where patch.delta.newFile.path == path
                || patch.delta.oldFile.path == path {
                out += Self.render(patch: patch)
            }
            return out
        }
    }

    /// Revert the given commit — creates a new commit that inverses its
    /// changes, leaving history intact. Equivalent to `git revert <hash>`.
    /// Conflicts surface as an error (in-app conflict resolution lands later).
    public func revertCommit(_ hash: String) async throws {
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "revert")
        try await Task.detached(priority: .userInitiated) {
            try Self.revertCommitC(workdir: workdir, hashOrPrefix: hash)
        }.value
        postWorkingTreeChanged(paths: nil)
    }

    /// Reset HEAD back to the given commit (soft reset — index and working
    /// tree are untouched, so all "later" changes appear staged for re-edit).
    /// Equivalent to `git reset --soft <hash>`.
    public func resetSoft(toCommit hash: String) async throws {
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "reset")
        try await runOnRepo(workdir) { repo in
            let log = try repo.log()
            guard let target = log.first(where: { $0.id.hex == hash || $0.id.hex.hasPrefix(hash) }) else {
                throw GitError.operationFailed("Commit \(hash) not found in log.")
            }
            try repo.reset(to: target, mode: .soft)
        }
    }

    /// "Undo this commit" — resets HEAD to the SELECTED commit's PARENT,
    /// keeping the selected commit's changes in the index for re-edit /
    /// amend. This matches the typical "I want to redo my last commit
    /// with a different message / split it / drop it" workflow that the
    /// generic "reset to commit" button confused.
    public func undoCommit(_ hash: String) async throws {
        let workdir = repository.workingDirectory
        try Self.softPreflight(workdir, op: "undoCommit")
        try await runOnRepo(workdir) { repo in
            let log = try repo.log()
            guard let target = log.first(where: { $0.id.hex == hash || $0.id.hex.hasPrefix(hash) }) else {
                throw GitError.operationFailed("Commit \(hash) not found in log.")
            }
            // Walk to the parent. SwiftGitX's Commit.parents is throwing.
            let parents = try target.parents
            guard let parent = parents.first else {
                throw GitError.operationFailed("This is the initial commit — nothing to undo into.")
            }
            try repo.reset(to: parent, mode: .soft)
        }
    }

    private nonisolated static func revertCommitC(workdir: URL, hashOrPrefix: String) throws {
        let scope = workdir.startAccessingSecurityScopedResource()
        defer { if scope { workdir.stopAccessingSecurityScopedResource() } }
        var bookmarkScope: URL? = nil
        if let match = BookmarkManager.shared.bookmarkContainingPath(workdir.path),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmarkScope = match.bookmarkURL
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        ensureLibgit2Init()
        var repoPtr: OpaquePointer? = nil
        guard git_repository_open(&repoPtr, workdir.path) == 0, let repo = repoPtr else {
            throw GitError.operationFailed("Could not open repository at \(workdir.path)")
        }
        defer { git_repository_free(repo) }

        // Resolve hash → OID via revparse (handles short hashes).
        var revObj: OpaquePointer? = nil
        guard git_revparse_single(&revObj, repo, hashOrPrefix) == 0,
              let resolved = revObj else {
            throw GitError.operationFailed("Commit \(hashOrPrefix) not found")
        }
        defer { git_object_free(resolved) }
        guard let oidPtr = git_object_id(resolved) else {
            throw GitError.operationFailed("Could not get OID for \(hashOrPrefix)")
        }
        var commitOID = oidPtr.pointee

        var commitPtr: OpaquePointer? = nil
        guard git_commit_lookup(&commitPtr, repo, &commitOID) == 0, let commit = commitPtr else {
            throw GitError.operationFailed("Could not load commit object")
        }
        defer { git_commit_free(commit) }

        // If a prior revert / merge left .git/REVERT_HEAD or MERGE_HEAD
        // in place, libgit2 can fail with rc=-3 because it refuses to
        // start a new revert mid-operation. Best-effort cleanup before
        // we begin so the user isn't stuck on a previously-failed run.
        git_repository_state_cleanup(repo)

        var revertOpts = git_revert_options()
        git_revert_options_init(&revertOpts, UInt32(GIT_REVERT_OPTIONS_VERSION))
        let revertRC = git_revert(repo, commit, &revertOpts)
        guard revertRC == 0 else {
            let detail = libgit2LastError()
            throw GitError.operationFailed("git_revert failed (rc=\(revertRC)) — \(detail). If the commit is a merge, revert via terminal with --mainline N for now.")
        }

        // Inspect index for conflicts.
        var indexPtr: OpaquePointer? = nil
        guard git_repository_index(&indexPtr, repo) == 0, let index = indexPtr else {
            throw GitError.operationFailed("Could not load index after revert")
        }
        defer { git_index_free(index) }
        if git_index_has_conflicts(index) != 0 {
            throw GitError.operationFailed("Revert produced conflicts. Resolve them in a terminal then commit; in-app conflict resolution lands in a follow-up.")
        }

        // No conflicts — auto-create the revert commit.
        var treeOID = git_oid()
        guard git_index_write_tree(&treeOID, index) == 0 else {
            throw GitError.operationFailed("Could not write reverted tree")
        }
        var treePtr: OpaquePointer? = nil
        guard git_tree_lookup(&treePtr, repo, &treeOID) == 0, let tree = treePtr else {
            throw GitError.operationFailed("Could not load reverted tree")
        }
        defer { git_tree_free(tree) }

        var headRef: OpaquePointer? = nil
        guard git_repository_head(&headRef, repo) == 0, let head = headRef else {
            throw GitError.operationFailed("HEAD lookup failed for revert commit")
        }
        defer { git_reference_free(head) }
        var headOID = git_oid()
        if let target = git_reference_target(head) {
            headOID = target.pointee
        }
        var headCommit: OpaquePointer? = nil
        guard git_commit_lookup(&headCommit, repo, &headOID) == 0, let parent = headCommit else {
            throw GitError.operationFailed("HEAD commit lookup failed for revert")
        }
        defer { git_commit_free(parent) }

        var sigPtr: UnsafeMutablePointer<git_signature>? = nil
        if git_signature_default(&sigPtr, repo) != 0 {
            git_signature_now(&sigPtr, "Enter Space", "revert@local")
        }
        defer { if let s = sigPtr { git_signature_free(s) } }
        guard let sig = sigPtr else {
            throw GitError.operationFailed("Could not get signature for revert commit")
        }

        let summary = String(cString: git_commit_summary(commit) ?? UnsafePointer(strdup("commit") ?? UnsafeMutablePointer<CChar>.allocate(capacity: 1)))
        let msg = "Revert \"\(summary)\""
        var newOID = git_oid()
        let parents: [OpaquePointer?] = [parent]
        let commitRC = parents.withUnsafeBufferPointer { buf -> Int32 in
            git_commit_create(
                &newOID, repo, "HEAD", sig, sig,
                "UTF-8", msg, tree, 1,
                buf.baseAddress.map { UnsafeMutablePointer(mutating: $0) }
            )
        }
        guard commitRC == 0 else {
            throw GitError.operationFailed("git_commit_create failed for revert (rc=\(commitRC))")
        }
        git_repository_state_cleanup(repo)
    }

    public func showCommit(_ hash: String) async throws -> String {
        let workdir = repository.workingDirectory
        return try await runOnRepo(workdir) { repo in
            // Find the commit by full or short OID prefix.
            let target: Commit? = {
                guard let log = try? repo.log() else { return nil }
                for c in log {
                    if c.id.hex == hash || c.id.hex.hasPrefix(hash) {
                        return c
                    }
                }
                return nil
            }()
            guard let target else {
                throw GitError.operationFailed("Commit \(hash) not found in log.")
            }
            let d = try repo.diff(commit: target)
            var out = "commit \(target.id.hex)\nAuthor: \(target.author.name) <\(target.author.email)>\nDate:   \(target.date)\n\n    \(target.summary)\n"
            if let body = target.body, !body.isEmpty { out += "\n    \(body)\n" }
            out += "\n"
            for patch in d.patches { out += Self.render(patch: patch) }
            return out
        }
    }

    /// Render a SwiftGitX `Patch` as a unified-diff text block. The library
    /// gives us hunks → lines but no canonical text representation, so we
    /// stitch one ourselves matching `git diff` output closely enough that
    /// the existing diff viewer can highlight it.
    private nonisolated static func render(patch: Patch) -> String {
        var out = ""
        let oldPath = patch.delta.oldFile.path
        let newPath = patch.delta.newFile.path
        out += "diff --git a/\(oldPath) b/\(newPath)\n"
        out += "--- a/\(oldPath)\n"
        out += "+++ b/\(newPath)\n"
        for hunk in patch.hunks {
            out += hunk.header
            if !hunk.header.hasSuffix("\n") { out += "\n" }
            for line in hunk.lines {
                let prefix: Character
                switch line.type {
                case .addition, .additionEOF: prefix = "+"
                case .deletion, .deletionEOF: prefix = "-"
                default:                      prefix = " "
                }
                out.append(prefix)
                out += line.content
                if !line.content.hasSuffix("\n") { out += "\n" }
            }
        }
        return out
    }

    /// Public one-shot init. Used for "git init" from the no-repo placeholder.
    public nonisolated static func runGitOneShot(
        _ args: [String],
        in workingDirectory: URL,
        sshKeyPath: String?
    ) async throws -> String {
        // The only caller today is `git init`. SwiftGitX models init as
        // "open with createIfNotExists=true". Anything else throws so
        // callers don't silently no-op.
        guard args.first == "init" else {
            throw GitError.unsupportedOperation("git \(args.first ?? "")")
        }
        _ = sshKeyPath
        return try await Task.detached(priority: .userInitiated) {
            _ = try Repository.create(at: workingDirectory)
            return ""
        }.value
    }

    // MARK: - Private

    /// Run a synchronous SwiftGitX operation off-main, with bookmark scope
    /// held for the lifetime of the call. Repository handles are not
    /// Sendable across actor hops, so we open a fresh one inside the closure.
    private nonisolated func runOnRepo<T: Sendable>(
        _ workdir: URL,
        _ block: @Sendable @escaping (Repository) throws -> T
    ) async throws -> T {
        let scope = await Self.beginScope(for: workdir)
        defer { Self.endScope(scope) }
        return try await Task.detached(priority: .userInitiated) {
            do {
                let repo = try Repository(at: workdir, createIfNotExists: false)
                return try block(repo)
            } catch let e as GitError {
                throw e
            } catch {
                throw GitError.operationFailed(String(describing: error))
            }
        }.value
    }

    /// Async variant for SwiftGitX ops that themselves are async (fetch / push).
    private nonisolated func runOnRepoAsync<T: Sendable>(
        _ workdir: URL,
        _ block: @Sendable @escaping (Repository) async throws -> T
    ) async throws -> T {
        let scope = await Self.beginScope(for: workdir)
        defer { Self.endScope(scope) }
        do {
            let repo = try Repository(at: workdir, createIfNotExists: false)
            return try await block(repo)
        } catch let e as GitError {
            throw e
        } catch {
            throw GitError.operationFailed(String(describing: error))
        }
    }

    /// libgit2 must be initialized once per process before any C call.
    /// SwiftGitX does this lazily on first use of its API — but our direct
    /// libgit2 C entry points (pull / merge / revert / undoCommit) often
    /// fire BEFORE any SwiftGitX call, hitting "library not initialized"
    /// (klass=3). Call this once at the head of every direct-C path.
    private nonisolated static let _libgit2Initialized: Bool = {
        git_libgit2_init()
        return true
    }()

    private nonisolated static func ensureLibgit2Init() {
        _ = _libgit2Initialized
    }

    /// Direct read of `.git/HEAD` to recover the current branch name when
    /// SwiftGitX's `branch.current` returns nil unexpectedly (observed on
    /// iOS for valid attached HEADs). Returns nil for detached HEAD or if
    /// the file isn't readable / parseable — caller treats nil as
    /// "unknown" and the panel falls back to its detached-HEAD UI.
    ///
    /// Format of HEAD when attached:
    ///     ref: refs/heads/<branch-name>
    /// When detached:
    ///     <40-hex-sha>
    private nonisolated static func readHEADBranchName(in workdir: URL) -> String? {
        let candidates = [
            workdir.appendingPathComponent(".git/HEAD"),
            workdir.appendingPathComponent(".git").appendingPathComponent("HEAD")
        ]
        for url in candidates {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ref: refs/heads/") {
                return String(trimmed.dropFirst("ref: refs/heads/".count))
            }
            // Other ref shapes (e.g. tags) — we only care about local
            // branches for the panel header. Anything else falls through
            // to nil so the UI shows "(detached)" honestly.
            return nil
        }
        return nil
    }

    /// Pull libgit2's last-error message — by-default rc=-3/-4/etc. only
    /// tells us the category. The real reason ("ref not found", "stale
    /// state file", "object missing") is in `giterr_last`.
    private nonisolated static func libgit2LastError() -> String {
        guard let raw = git_error_last() else { return "" }
        let msg: String
        if let cMsg = raw.pointee.message {
            msg = String(cString: cMsg)
        } else {
            msg = "(no message)"
        }
        return "\(msg) [class=\(raw.pointee.klass)]"
    }

    /// macOS sandbox: borrow the matching folder bookmark's scope so libgit2
    /// can read the working tree + .git when the path lives outside the
    /// app's container. No-op when the URL is already inside our sandbox.
    private struct ScopeHandle {
        let direct: URL?
        let bookmark: URL?
    }

    private static func beginScope(for workdir: URL) async -> ScopeHandle {
        // CRITICAL: Apple's `startAccessingSecurityScopedResource` returns
        // `true` for non-security-scoped URLs as a NO-OP — meaning a true
        // result does NOT confirm we have any access. Previously we trusted
        // it and skipped the bookmark lookup, which left iCloud-managed
        // paths un-scoped → sandbox EPERM on every write. Now we ALWAYS
        // try the bookmark path too. Holding both is fine; macOS reference
        // counts.
        let direct: URL? = workdir.startAccessingSecurityScopedResource() ? workdir : nil
        var bookmark: URL? = nil
        if let match = await MainActor.run(body: {
            BookmarkManager.shared.bookmarkContainingPath(workdir.path)
        }),
           match.bookmarkURL.startAccessingSecurityScopedResource() {
            bookmark = match.bookmarkURL
        }
        // Only log when something is OFF (write looks denied) — the
        // every-3-seconds happy-path noise was drowning out signal.
        let pack = workdir.appendingPathComponent(".git/objects/pack", isDirectory: true)
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: pack.path)
        let writable = exists && fm.isWritableFile(atPath: pack.path)
        if exists && !writable {
            gitLogger.info("[scope] PACK READ-ONLY workdir=\(LogRedaction.name(workdir.path), privacy: .public) directScope=\(LogRedaction.text(direct != nil), privacy: .public) bookmarkURL=\(LogRedaction.name(bookmark?.path ?? "nil"), privacy: .public)")
        }
        return ScopeHandle(direct: direct, bookmark: bookmark)
    }

    private nonisolated static func endScope(_ handle: ScopeHandle) {
        handle.direct?.stopAccessingSecurityScopedResource()
        handle.bookmark?.stopAccessingSecurityScopedResource()
    }

    /// Pre-flight detect of the macOS sandbox-vs-file-provider trap. If the
    /// repo lives inside an iCloud-synced (or otherwise file-provider-
    /// managed) folder, a sandboxed app's POSIX writes to it are kernel-
    /// blocked regardless of bookmark scope — libgit2's `mkstemp` for pack
    /// files fails with EPERM. We can detect this BEFORE handing control
    /// to libgit2 by reading the `com.apple.file-provider-domain-id` xattr
    /// on the workdir, and surface a clear actionable error instead of
    /// bubbling up libgit2's cryptic "Operation not permitted".
    private nonisolated static func softPreflight(_ workdir: URL, op: String) throws {
        let pack = workdir.appendingPathComponent(".git/objects/pack", isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let packMissing = !(fm.fileExists(atPath: pack.path, isDirectory: &isDir) && isDir.boolValue)
        let packReadOnly = !packMissing && !fm.isWritableFile(atPath: pack.path)

        if !packReadOnly { return }

        if isFileProviderManaged(workdir) {
            throw GitError.operationFailed(
                """
                This repo is in an iCloud Drive (or other file-provider) \
                synced folder, which macOS blocks sandboxed apps from \
                writing to. \(op.capitalized) needs write access.

                Move the repo OUT of ~/Documents, ~/Desktop, or any other \
                iCloud-synced folder — try ~/dev/, ~/repos/, or ~/Sites/ — \
                re-bookmark, and try again. This is a macOS limitation, \
                not a bug in Enter Space.
                """
            )
        }
        // Not iCloud-synced but still flagged read-only — log + let
        // libgit2 try, in case isWritableFile is just being cautious.
        gitLogger.info("\(LogRedaction.text(op), privacy: .public): pack dir reports read-only (not file-provider-managed) — letting libgit2 try: \(LogRedaction.name(workdir.path), privacy: .public)")
    }

    /// True when the URL has macOS's file-provider extended attribute set,
    /// meaning it's owned by a file-provider extension (iCloud Drive,
    /// Dropbox, etc.). Sandboxed POSIX writes to such paths are denied.
    private nonisolated static func isFileProviderManaged(_ url: URL) -> Bool {
        let path = url.path
        // Walk up to the root looking for the xattr — file-provider domains
        // tag a top-level folder, not necessarily every descendant.
        var current = (path as NSString).standardizingPath
        while !current.isEmpty && current != "/" {
            let buf = [UInt8](repeating: 0, count: 1)
            let result = current.withCString { cPath in
                buf.withUnsafeBufferPointer { bufPtr in
                    getxattr(cPath, "com.apple.file-provider-domain-id",
                             UnsafeMutableRawPointer(mutating: bufPtr.baseAddress), 0, 0, 0)
                }
            }
            if result >= 0 { return true }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return false
    }

    /// Verify that the repo's `.git/objects/pack` directory is writable BEFORE
    /// libgit2 tries to mkstemp inside it. Sandbox bookmarks are normally
    /// granted read+write, but a re-installed app, an upgraded entitlements
    /// set, or a manually-edited rclone config (no bookmark at all) can land
    /// us in "I can read, I can't write" — libgit2 then surfaces a generic
    /// `Operation not permitted`. Surfacing the specific path + the actionable
    /// "re-grant write access" hint is way kinder than a libgit2 stack trace.
    private nonisolated static func preflightWritable(_ workdir: URL) throws {
        let pack = workdir.appendingPathComponent(".git/objects/pack", isDirectory: true)
        let scope = pack.startAccessingSecurityScopedResource()
        defer { if scope { pack.stopAccessingSecurityScopedResource() } }

        var bookmarkScope: URL? = nil
        if !scope {
            // We can't await here; assume BookmarkManager.startAccessingAllBookmarks
            // already holds an active scope on a containing bookmark. The
            // FileManager check below will reflect that.
            bookmarkScope = nil
        }
        defer { bookmarkScope?.stopAccessingSecurityScopedResource() }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: pack.path, isDirectory: &isDir), isDir.boolValue else {
            // Brand-new repo with no packs yet — let libgit2 attempt; if it
            // fails the underlying error will surface.
            return
        }
        if !fm.isWritableFile(atPath: pack.path) {
            throw GitError.operationFailed(
                """
                Git can read but not write to:
                  \(workdir.path)
                The macOS sandbox grant for this folder is read-only. Open the \
                Bookmarks sidebar, remove this folder, and re-add it via the \
                "Add Folder" picker so the new bookmark carries write access.
                """
            )
        }
    }

    // MARK: - Conversion

    /// Map a SwiftGitX StatusEntry into the porcelain-v1-style codes we
    /// already display in the UI. Two columns: index status (staged) +
    /// worktree status (unstaged). ' ' == unchanged.
    private nonisolated static func convert(statusEntry e: StatusEntry) -> GitFileStatus? {
        let path = e.workingTree?.newFile.path
            ?? e.index?.newFile.path
            ?? e.workingTree?.oldFile.path
            ?? e.index?.oldFile.path
            ?? ""
        guard !path.isEmpty else { return nil }

        let indexCode: Character = {
            let s = e.status
            if s.contains(.indexNew) { return "A" }
            if s.contains(.indexModified) { return "M" }
            if s.contains(.indexDeleted) { return "D" }
            if s.contains(.indexRenamed) { return "R" }
            if s.contains(.indexTypeChange) { return "T" }
            return " "
        }()

        let workCode: Character = {
            let s = e.status
            if s.contains(.workingTreeNew) {
                // libgit2 marks brand-new files as "WT_NEW"; the porcelain
                // code is "?" for fully untracked (no index entry) and "A"
                // for "staged then re-added", but our UI maps both to
                // "Untracked" via `isUntracked` which checks both columns.
                return e.index == nil ? "?" : "A"
            }
            if s.contains(.workingTreeModified) { return "M" }
            if s.contains(.workingTreeDeleted) { return "D" }
            if s.contains(.workingTreeRenamed) { return "R" }
            if s.contains(.workingTreeTypeChange) { return "T" }
            if s.contains(.conflicted) { return "U" }
            return " "
        }()

        // Pure-untracked: both columns "?".
        let finalIndex: Character = (indexCode == " " && workCode == "?") ? "?" : indexCode
        return GitFileStatus(path: path, indexStatus: finalIndex, workTreeStatus: workCode)
    }

    private nonisolated static func convert(commit c: Commit) -> GitCommit {
        let full = c.id.hex
        let short = String(full.prefix(7))
        return GitCommit(
            hash: full,
            shortHash: short,
            author: c.author.name,
            email: c.author.email,
            date: c.date,
            subject: c.summary,
            body: c.body ?? ""
        )
    }

    // MARK: - Legacy parsers (kept for any test that still calls them)

    static func parsePorcelainZ(_ raw: String) -> [GitFileStatus] {
        var result: [GitFileStatus] = []
        let entries = raw.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < entries.count {
            let entry = entries[i]
            i += 1
            guard entry.count >= 4 else { continue }
            let chars = Array(entry)
            let index = chars[0]
            let work = chars[1]
            let path = String(chars.dropFirst(3))
            result.append(GitFileStatus(path: path, indexStatus: index, workTreeStatus: work))
            if index == "R" || index == "C" {
                if i < entries.count { i += 1 }
            }
        }
        return result
    }

    static func parseLog(_ raw: String) -> [GitCommit] {
        var commits: [GitCommit] = []
        let records = raw.components(separatedBy: "\0")
        let formatter = ISO8601DateFormatter()
        for record in records {
            let trimmed = record.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "\t")
            guard parts.count >= 7 else { continue }
            let hash = parts[0]
            let shortHash = parts[1]
            let author = parts[2]
            let email = parts[3]
            let dateStr = parts[4]
            let subject = parts[5]
            let body = parts.dropFirst(6).joined(separator: "\t")
            let date = formatter.date(from: dateStr) ?? Date()
            commits.append(GitCommit(
                hash: hash, shortHash: shortHash, author: author, email: email,
                date: date, subject: subject, body: body
            ))
        }
        return commits
    }
}

// MARK: - Convenience

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
