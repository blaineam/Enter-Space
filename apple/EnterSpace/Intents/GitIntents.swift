//
//  GitIntents.swift
//  Enter Space
//
//  Git from Shortcuts, matching how git actually works in Enter Space:
//  the libgit2-backed GitService operates on LOCAL working directories —
//  the local side of a Git Mirror (remote folder ↔ local clone kept in
//  sync via rclone) or a local folder bookmark that contains a repo.
//
//  Chain: Write File Content (edit a remote file, e.g. the mirrored
//  copy) → Commit Changes (stage-all + commit in the local repo) →
//  Push Branch (libgit2 push to origin). For mirrored repos, pull-down /
//  push-up of the rclone side stays in the app's Git Mirror panel.
//

import Foundation
import AppIntents

// MARK: - Repo entity

struct GitRepoEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Git Repository")
    static var defaultQuery = GitRepoEntityQuery()

    /// Working-directory path (GitRepository.id).
    var id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Path")
    var path: String

    init(repository: GitRepository) {
        self.id = repository.id
        self.path = repository.workingDirectory.path
        self.name = repository.workingDirectory.lastPathComponent
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(path)",
            image: .init(systemName: "arrow.triangle.branch")
        )
    }

    var repository: GitRepository {
        GitRepository(workingDirectory: URL(fileURLWithPath: path, isDirectory: true))
    }
}

struct GitRepoEntityQuery: EntityQuery, EntityStringQuery {

    func entities(for identifiers: [String]) async throws -> [GitRepoEntity] {
        identifiers.compactMap { id in
            let url = URL(fileURLWithPath: id, isDirectory: true)
            guard let repo = GitRepository.discover(from: url) else { return nil }
            return GitRepoEntity(repository: repo)
        }
    }

    func entities(matching string: String) async throws -> [GitRepoEntity] {
        await Self.knownRepos().filter {
            $0.name.localizedCaseInsensitiveContains(string)
                || $0.path.localizedCaseInsensitiveContains(string)
        }
    }

    func suggestedEntities() async throws -> [GitRepoEntity] {
        await Self.knownRepos()
    }

    /// Repos Enter Space knows about: Git Mirror local destinations and
    /// local folder bookmarks that contain a repository.
    @MainActor
    static func knownRepos() -> [GitRepoEntity] {
        var seen = Set<String>()
        var out: [GitRepoEntity] = []

        func add(_ url: URL) {
            guard let repo = GitRepository.discover(from: url) else { return }
            guard seen.insert(repo.id).inserted else { return }
            out.append(GitRepoEntity(repository: repo))
        }

        for mirror in GitMirrorManager.shared.mirrors {
            add(mirror.localFolderURL)
        }
        for bookmark in BookmarkManager.shared.bookmarks {
            if let url = bookmark.resolveURL() {
                add(url)
            }
        }
        return out
    }
}

// MARK: - Branch entity

struct GitBranchEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Git Branch")
    static var defaultQuery = GitBranchEntityQuery()

    /// "<repo path>#<branch name>"
    var id: String

    @Property(title: "Branch")
    var name: String

    @Property(title: "Repository")
    var repoPath: String

    init(repoPath: String, name: String) {
        self.id = "\(repoPath)#\(name)"
        self.repoPath = repoPath
        self.name = name
    }

    static func parse(_ id: String) -> (repoPath: String, branch: String)? {
        guard let hash = id.lastIndex(of: "#") else { return nil }
        let repo = String(id[..<hash])
        let branch = String(id[id.index(after: hash)...])
        guard !repo.isEmpty, !branch.isEmpty else { return nil }
        return (repo, branch)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\((repoPath as NSString).lastPathComponent)",
            image: .init(systemName: "point.3.connected.trianglepath.dotted")
        )
    }
}

struct GitBranchEntityQuery: EntityQuery {

    func entities(for identifiers: [String]) async throws -> [GitBranchEntity] {
        identifiers.compactMap { id in
            guard let (repo, branch) = GitBranchEntity.parse(id) else { return nil }
            return GitBranchEntity(repoPath: repo, name: branch)
        }
    }

    func suggestedEntities() async throws -> [GitBranchEntity] {
        var out: [GitBranchEntity] = []
        for repo in await GitRepoEntityQuery.knownRepos().prefix(5) {
            let service = await GitServiceCache.shared.service(for: repo.repository)
            if let branches = try? await service.branches() {
                out.append(contentsOf: branches
                    .filter { !$0.isRemote }
                    .map { GitBranchEntity(repoPath: repo.id, name: $0.name) })
            }
        }
        return out
    }
}

// MARK: - Write File Content

struct WriteFileContentIntent: AppIntent {
    static var title: LocalizedStringResource = "Write File Content"
    static var description = IntentDescription(
        "Writes text to a file on a storage source (creating or overwriting it). When Time Portal versioning is enabled, the previous content is kept as a recoverable version — same behavior as saving in the code editor.",
        categoryName: "Files"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "Path", description: "File path relative to the source's root, e.g. notes/todo.md")
    var path: String

    @Parameter(title: "Content")
    var content: String

    static var parameterSummary: some ParameterSummary {
        Summary("Write \(\.$content) to \(\.$path) on \(\.$remote)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        let cleanPath = OfflinePin.normalize(path)
        guard !cleanPath.isEmpty else {
            throw EnterSpaceIntentError.message("A file path is required.")
        }
        try await IntentServices.fileOps.ensureReady()
        try await IntentServices.fileOps.writeText(remote: remote.id, path: cleanPath, text: content)
        let entity = FileEntity.adHoc(
            remote: remote.id, path: cleanPath,
            size: Int64(content.utf8.count), modificationDate: Date(),
            sources: SpotlightIndexManager.discoverSources())
        return .result(value: entity, dialog: "Wrote \(entity.name) on \(remote.displayName).")
    }
}

// MARK: - Commit Changes

struct CommitChangesIntent: AppIntent {
    static var title: LocalizedStringResource = "Commit Changes"
    static var description = IntentDescription(
        "Stages all working-tree changes in a local git repository (a Git Mirror clone or a bookmarked folder) and commits them.",
        categoryName: "Git"
    )

    @Parameter(title: "Repository")
    var repo: GitRepoEntity

    @Parameter(title: "Message")
    var message: String

    static var parameterSummary: some ParameterSummary {
        Summary("Commit changes in \(\.$repo) with message \(\.$message)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<GitRepoEntity> & ProvidesDialog {
        try IntentPlan.require()
        let cleanMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMessage.isEmpty else {
            throw EnterSpaceIntentError.message("A commit message is required.")
        }
        let service = GitServiceCache.shared.service(for: repo.repository)
        let status = try await service.status()
        let changedPaths = status.map(\.path)
        guard !changedPaths.isEmpty else {
            throw EnterSpaceIntentError.message("Nothing to commit — the working tree is clean.")
        }
        try await service.commit(message: cleanMessage, paths: changedPaths)
        return .result(
            value: repo,
            dialog: "Committed \(changedPaths.count) file\(changedPaths.count == 1 ? "" : "s") in \(repo.name).")
    }
}

// MARK: - Push Branch

struct PushBranchIntent: AppIntent {
    static var title: LocalizedStringResource = "Push Branch"
    static var description = IntentDescription(
        "Pushes a branch of a local git repository to its origin remote.",
        categoryName: "Git"
    )

    @Parameter(title: "Repository")
    var repo: GitRepoEntity

    @Parameter(title: "Branch", description: "Branch to push. Empty pushes the current branch.")
    var branch: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Push \(\.$branch) in \(\.$repo)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<GitRepoEntity> & ProvidesDialog {
        try IntentPlan.require()
        let service = GitServiceCache.shared.service(for: repo.repository)
        var branchName = branch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if branchName.isEmpty {
            try await service.refreshThrowing()
            guard let current = service.currentBranch else {
                throw EnterSpaceIntentError.message("Couldn't determine the current branch of \(repo.name).")
            }
            branchName = current
        }
        try await service.push(remote: "origin", branch: branchName, force: false)
        return .result(value: repo, dialog: "Pushed \(branchName) to origin.")
    }
}
