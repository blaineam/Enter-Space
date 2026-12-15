//
//  GitServiceTests.swift
//  EnterSpaceTests
//
//  The code editor's Git panel drives GitService (SwiftGitX + libgit2 in
//  process). These run real git operations against a throwaway repository in
//  the test host's temporary directory: init, status, stage, commit, log,
//  branches, checkout, diff, stash, revert, undo and show — no network.
//
//  iOS simulator only: on macOS the unsigned test host shares the user's
//  defaults domain, and GitService consults BookmarkManager (security-scoped
//  bookmarks) on every operation.
//

#if os(iOS)
import XCTest
@testable import EnterSpace

@MainActor
final class GitServiceTests: XCTestCase {

    private var dir: URL!
    private var git: GitService!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitServiceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await GitService.runGitOneShot(["init"], in: dir, sshKeyPath: nil)
        // A repo-local identity: commits never depend on (or touch) any
        // global git configuration.
        let config = dir.appendingPathComponent(".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[user]\n\tname = Test Author\n\temail = author@example.com\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        git = GitService(repository: GitRepository(workingDirectory: dir))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, _ text: String) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    @discardableResult
    private func commitFile(_ name: String, _ text: String, _ message: String) async throws -> GitCommit {
        try write(name, text)
        try await git.commit(message: message, paths: [name])
        return try await git.log(maxCount: 1)[0]
    }

    func testInitDiscoverAndUnsupportedOneShots() async throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path))
        try write("sub/deep/file.txt", "x")
        let found = GitRepository.discover(from: dir.appendingPathComponent("sub/deep/file.txt"))
        XCTAssertEqual(found?.workingDirectory.resolvingSymlinksInPath().path, dir.resolvingSymlinksInPath().path)
        XCTAssertNil(GitRepository.discover(from: FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID())")))
        do {
            _ = try await GitService.runGitOneShot(["status"], in: dir, sshKeyPath: nil)
            XCTFail("only init is supported as a one-shot")
        } catch GitError.unsupportedOperation(let op) {
            XCTAssertEqual(op, "git status")
        }
        XCTAssertTrue(GitService.isAvailable)
    }

    func testStatusStageCommitAndLog() async throws {
        try write("README.md", "# Hello\n")
        var status = try await git.status()
        XCTAssertEqual(status.map(\.path), ["README.md"])
        XCTAssertTrue(status[0].isUntracked)
        XCTAssertEqual(status[0].displayLabel, "Untracked")

        try await git.stage(paths: ["README.md"])
        status = try await git.status()
        XCTAssertTrue(status[0].isStaged)
        XCTAssertTrue(status[0].isAdded)
        XCTAssertEqual(status[0].displayLabel, "Added")

        try await git.commit(message: "Initial commit", paths: nil)
        let status2 = try await git.status()
        XCTAssertTrue(status2.isEmpty, "clean after commit")

        let log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log[0].subject, "Initial commit")
        XCTAssertEqual(log[0].author, "Test Author")
        XCTAssertEqual(log[0].email, "author@example.com")
        XCTAssertEqual(log[0].hash.count, 40)
        XCTAssertTrue(log[0].hash.hasPrefix(log[0].shortHash))
    }

    func testRefreshPublishesStateAndPagesHistory() async throws {
        for i in 1...3 { try await commitFile("f\(i).txt", "\(i)\n", "commit \(i)") }
        try write("f1.txt", "changed\n")
        try await git.refreshThrowing()
        XCTAssertEqual(git.commits.map(\.subject), ["commit 3", "commit 2", "commit 1"])
        XCTAssertEqual(git.status.map(\.path), ["f1.txt"])
        XCTAssertTrue(git.status[0].isModified)
        XCTAssertEqual(git.status[0].displayLabel, "Modified")
        XCTAssertNotNil(git.currentBranch)
        XCTAssertFalse(git.isBusy)
        XCTAssertNil(git.lastError)
        await git.loadMoreCommits()
        XCTAssertEqual(git.commits.count, 3)
        XCTAssertFalse(git.hasMoreCommits)
    }

    func testDiffWorkingTreeAndStaged() async throws {
        try await commitFile("notes.txt", "one\ntwo\n", "add notes")
        try write("notes.txt", "one\nTWO\nthree\n")
        let working = try await git.diff(path: "notes.txt")
        XCTAssertTrue(working.contains("diff --git a/notes.txt b/notes.txt"), working)
        XCTAssertTrue(working.contains("-two"))
        XCTAssertTrue(working.contains("+TWO"))
        XCTAssertTrue(working.contains("+three"))
        let stagedBefore = try await git.diff(path: "notes.txt", staged: true)
        XCTAssertTrue(stagedBefore.isEmpty)
        try await git.stage(paths: ["notes.txt"])
        let stagedAfter = try await git.diff(path: "notes.txt", staged: true)
        XCTAssertTrue(stagedAfter.contains("+TWO"))
        try await git.unstage(paths: ["notes.txt"])
        let status = try await git.status()
        XCTAssertFalse(status[0].isStaged, "unstage keeps the change but drops it from the index")
    }

    func testDiscardChangesRestoresTheCommittedFile() async throws {
        try await commitFile("a.txt", "original\n", "a")
        try write("a.txt", "scribbled\n")
        let posted = expectation(forNotification: .gitFilesRestored, object: nil)
        try await git.discardChanges(paths: ["a.txt"])
        await fulfillment(of: [posted], timeout: 5)
        XCTAssertEqual(try read("a.txt"), "original\n")
        let status = try await git.status()
        XCTAssertTrue(status.isEmpty)
    }

    func testBranchesCreateSwitchAndDelete() async throws {
        try await commitFile("a.txt", "main\n", "on main")
        let initial = try await git.branches()
        let mainName = try XCTUnwrap(initial.first(where: \.isCurrent)?.name)

        try await git.checkout(branch: "feature", create: true)
        try await commitFile("a.txt", "feature\n", "on feature")
        var branches = try await git.branches()
        XCTAssertEqual(branches.first(where: \.isCurrent)?.name, "feature")
        XCTAssertEqual(Set(branches.map(\.name)), [mainName, "feature"])
        XCTAssertTrue(branches.allSatisfy { !$0.isRemote })

        do {
            try await git.deleteBranch("feature")
            XCTFail("deleting the checked-out branch must be refused")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("currently checked-out"))
        }

        try await git.checkout(branch: mainName, create: false)
        XCTAssertEqual(try read("a.txt"), "main\n", "switching branches swaps the working tree")
        try await git.deleteBranch("feature")
        branches = try await git.branches()
        XCTAssertEqual(branches.map(\.name), [mainName])
        let url = try await git.remoteURL()
        XCTAssertNil(url, "a fresh repo has no origin")
    }

    func testCheckoutCreateNeedsACommit() async throws {
        do {
            try await git.checkout(branch: "x", create: true)
            XCTFail("an empty repository has no HEAD to branch from")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testStashPushListPopAndDrop() async throws {
        try await commitFile("s.txt", "base\n", "base")
        try write("s.txt", "work in progress\n")
        try await git.stashPush(message: "wip one")
        XCTAssertEqual(try read("s.txt"), "base\n", "stash clears the working tree")
        var list = try await git.stashList()
        XCTAssertEqual(list.count, 1)
        XCTAssertTrue(list[0].message.contains("wip one"))
        XCTAssertEqual(list[0].index, 0)

        try await git.stashPop()
        XCTAssertEqual(try read("s.txt"), "work in progress\n")
        list = try await git.stashList()
        XCTAssertTrue(list.isEmpty)

        try await git.stashPush(message: "wip two")
        try await git.stashDrop(index: 0)
        list = try await git.stashList()
        XCTAssertTrue(list.isEmpty)
        do {
            try await git.stashDrop(index: 3)
            XCTFail("dropping a missing stash entry must throw")
        } catch let e as GitError {
            XCTAssertEqual(e.localizedDescription, "No stash entry at index 3.")
        }
    }

    func testRevertUndoAndShowCommit() async throws {
        try await commitFile("r.txt", "v1\n", "first")
        let second = try await commitFile("r.txt", "v2\n", "second")

        let shown = try await git.showCommit(second.shortHash)
        XCTAssertTrue(shown.hasPrefix("commit \(second.hash)"), shown)
        XCTAssertTrue(shown.contains("Author: Test Author <author@example.com>"))
        XCTAssertTrue(shown.contains("    second"))
        XCTAssertTrue(shown.contains("-v1"))
        XCTAssertTrue(shown.contains("+v2"))

        try await git.revertCommit(second.hash)
        XCTAssertEqual(try read("r.txt"), "v1\n", "revert restores the previous content")
        var log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.count, 3)
        XCTAssertTrue(log[0].subject.contains("Revert"), log[0].subject)

        try await git.undoCommit(log[0].hash)
        log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.map(\.subject), ["second", "first"], "undo drops the revert commit")
        let staged = try await git.status()
        XCTAssertTrue(staged.first?.isStaged ?? false, "undo keeps the commit's changes staged")

        try await git.resetSoft(toCommit: String(log[1].hash.prefix(8)))
        log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.map(\.subject), ["first"])

        do {
            try await git.undoCommit(log[0].hash)
            XCTFail("the initial commit has no parent to undo into")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("initial commit"))
        }
        do {
            _ = try await git.showCommit("deadbeef")
            XCTFail("unknown commits must throw")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("not found"))
        }
    }

    func testUnsupportedRebaseAndErrorDescriptions() async {
        do {
            try await git.rebase(onto: "main")
            XCTFail("rebase is not wired up")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("rebase"))
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(GitError.notARepository.errorDescription, "This file is not inside a git repository.")
        XCTAssertEqual(GitError.missingCredential("token").errorDescription, "Missing credential: token")
        XCTAssertEqual(GitError.invalidOutput("x").errorDescription, "Could not parse git output: x")
        XCTAssertTrue(GitError.alreadyUpToDate.isInformational)
        XCTAssertFalse(GitError.operationFailed("x").isInformational)
    }

    func testLegacyParsers() {
        let porcelain = " M edited.txt\0?? new.txt\0R  new-name.txt\0old-name.txt\0D  gone.txt\0"
        let parsed = GitService.parsePorcelainZ(porcelain)
        XCTAssertEqual(parsed.map(\.path), ["edited.txt", "new.txt", "new-name.txt", "gone.txt"])
        XCTAssertTrue(parsed[0].isModified)
        XCTAssertTrue(parsed[1].isUntracked)
        XCTAssertTrue(parsed[2].isStaged)
        XCTAssertEqual(parsed[2].displayLabel, "Staged")
        XCTAssertTrue(parsed[3].isDeleted)
        XCTAssertEqual(parsed[3].displayLabel, "Deleted")

        let log = "abc123\tabc\tAda\tada@example.com\t2026-01-02T03:04:05Z\tSubject\tBody\twith tab\0"
            + "too\tshort\0"
        let commits = GitService.parseLog(log)
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].author, "Ada")
        XCTAssertEqual(commits[0].body, "Body\twith tab")
        XCTAssertEqual(commits[0].date, ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z"))
    }
}
#endif
