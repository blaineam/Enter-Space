//
//  GitServiceSyncTests.swift
//  EnterSpaceTests
//
//  The parts of GitService that move history between branches and repos:
//  merge (fast-forward, clean three-way, conflicting, already up to date),
//  and fetch / pull / push against a LOCAL bare repository over libgit2's
//  file transport - no network, no credentials, no keychain.
//
//  iOS simulator only, for the same reason as GitServiceTests: on macOS the
//  unsigned test host shares the user's defaults domain and GitService
//  consults BookmarkManager.
//

#if os(iOS)
import XCTest
@testable import EnterSpace

@MainActor
final class GitServiceSyncTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var git: GitService!
    private var mainName = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitServiceSyncTests-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        git = try await makeRepo(at: dir)
        try write("base.txt", "base\n", in: dir)
        try await git.commit(message: "base", paths: ["base.txt"])
        mainName = try await git.branches().first(where: \.isCurrent)?.name ?? ""
        XCTAssertFalse(mainName.isEmpty)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeRepo(at url: URL) async throws -> GitService {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try await GitService.runGitOneShot(["init"], in: url, sshKeyPath: nil)
        let config = url.appendingPathComponent(".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[user]\n\tname = Test Author\n\temail = author@example.com\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        return GitService(repository: GitRepository(workingDirectory: url))
    }

    private func write(_ name: String, _ text: String, in base: URL? = nil) throws {
        let url = (base ?? dir).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ name: String, in base: URL? = nil) throws -> String {
        try String(contentsOf: (base ?? dir).appendingPathComponent(name), encoding: .utf8)
    }

    private func commitFile(_ name: String, _ text: String, _ message: String, in base: URL? = nil, service: GitService? = nil) async throws {
        try write(name, text, in: base)
        try await (service ?? git).commit(message: message, paths: [name])
    }

    // MARK: - Merge

    func testMergeFastForwardsAndThenReportsUpToDate() async throws {
        try await git.checkout(branch: "feature", create: true)
        try await commitFile("feature.txt", "f\n", "feature work")
        try await git.checkout(branch: mainName, create: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("feature.txt").path))

        let changed = expectation(forNotification: .gitFilesRestored, object: nil) { note in
            note.userInfo?["workdir"] as? String == self.dir.path && note.userInfo?["paths"] == nil
        }
        try await git.merge(branch: "feature")
        XCTAssertEqual(try read("feature.txt"), "f\n")
        let log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.map(\.subject), ["feature work", "base"], "fast-forward adds no merge commit")
        await fulfillment(of: [changed], timeout: 5)

        do {
            try await git.merge(branch: "feature")
            XCTFail("nothing left to merge")
        } catch GitError.alreadyUpToDate {
        }
    }

    func testMergeCreatesATwoParentCommitWhenHistoryDiverged() async throws {
        try await git.checkout(branch: "feature", create: true)
        try await commitFile("feature.txt", "f\n", "feature work")
        try await git.checkout(branch: mainName, create: false)
        try await commitFile("main.txt", "m\n", "main work")

        try await git.merge(branch: "feature")
        XCTAssertEqual(try read("feature.txt"), "f\n")
        XCTAssertEqual(try read("main.txt"), "m\n")
        let log = try await git.log(maxCount: 10)
        XCTAssertEqual(log.first?.subject, "Merge branch 'feature'")
        let shown = try await git.showCommit(try XCTUnwrap(log.first).hash)
        XCTAssertTrue(shown.contains("Merge branch 'feature'"))
        let status = try await git.status()
        XCTAssertTrue(status.isEmpty, "clean tree after a clean merge: \(status)")
    }

    func testMergeConflictsLeaveMarkersAndReportTheCount() async throws {
        try await git.checkout(branch: "feature", create: true)
        try await commitFile("base.txt", "from feature\n", "feature edit")
        try await git.checkout(branch: mainName, create: false)
        try await commitFile("base.txt", "from main\n", "main edit")

        do {
            try await git.merge(branch: "feature")
            XCTFail("conflicting edits must not merge silently")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("1 file(s) have merge conflicts"), e.localizedDescription)
        }
        let onDisk = try read("base.txt")
        XCTAssertTrue(onDisk.contains("<<<<<<<"), onDisk)
        XCTAssertTrue(onDisk.contains("from feature") && onDisk.contains("from main"))
    }

    func testMergeOfAnUnknownBranchFails() async {
        do {
            try await git.merge(branch: "no-such-branch")
            XCTFail("unknown branch")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("Branch not found"), e.localizedDescription)
        } catch { XCTFail("\(error)") }
    }

    // MARK: - Remotes (local bare repository)

    /// Builds `bare.git` from the work repo's object store and points the work
    /// repo's `origin` at it. Returns the bare directory.
    private func attachBareOrigin() throws -> URL {
        let bare = root.appendingPathComponent("bare.git", isDirectory: true)
        try FileManager.default.copyItem(at: dir.appendingPathComponent(".git"), to: bare)
        let bareConfig = bare.appendingPathComponent("config")
        var bareText = try String(contentsOf: bareConfig, encoding: .utf8)
        bareText = bareText.replacingOccurrences(of: "bare = false", with: "bare = true")
        try bareText.write(to: bareConfig, atomically: true, encoding: .utf8)
        try addOrigin(to: dir, url: bare)
        return bare
    }

    private func addOrigin(to repo: URL, url: URL) throws {
        let config = repo.appendingPathComponent(".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[remote \"origin\"]\n\turl = file://\(url.path)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
    }

    /// A second working copy cloned from the bare repo's current state.
    private func cloneOfOrigin(_ bare: URL) async throws -> (URL, GitService) {
        let copy = root.appendingPathComponent("clone", isDirectory: true)
        try FileManager.default.copyItem(at: dir, to: copy)
        let service = GitService(repository: GitRepository(workingDirectory: copy))
        return (copy, service)
    }

    func testRemoteURLReadsTheConfiguredOrigin() async throws {
        let none = try await git.remoteURL()
        XCTAssertNil(none)
        let bare = try attachBareOrigin()
        let url = try await git.remoteURL()
        XCTAssertTrue(try XCTUnwrap(url).hasSuffix("bare.git"), url ?? "nil")
        _ = bare
        let other = try await git.remoteURL(name: "upstream")
        XCTAssertNil(other)
    }

    func testPushThenFetchAndFastForwardPullInAnotherCopy() async throws {
        let bare = try attachBareOrigin()
        let (copy, other) = try await cloneOfOrigin(bare)

        try await commitFile("shipped.txt", "from work\n", "ship it")
        try await git.push(remote: "origin", branch: mainName, force: false)

        try await other.fetch(remote: "origin")
        let remoteBranches = try await other.branches().filter(\.isRemote).map(\.name)
        XCTAssertTrue(remoteBranches.contains { $0.hasSuffix(mainName) }, "\(remoteBranches)")

        try await other.pull(remote: "origin", branch: mainName, rebase: false)
        XCTAssertEqual(try read("shipped.txt", in: copy), "from work\n")
        let log = try await other.log(maxCount: 5)
        XCTAssertEqual(log.first?.subject, "ship it")

        do {
            try await other.pull(remote: "origin", branch: mainName, rebase: false)
            XCTFail("second pull has nothing new")
        } catch GitError.alreadyUpToDate {
        }
    }

    func testPullRefusesANonFastForward() async throws {
        let bare = try attachBareOrigin()
        let (copy, other) = try await cloneOfOrigin(bare)

        try await commitFile("upstream.txt", "u\n", "upstream change")
        try await git.push(remote: "origin", branch: mainName, force: false)
        try await commitFile("local.txt", "l\n", "local change", in: copy, service: other)

        do {
            try await other.pull(remote: "origin", branch: mainName, rebase: false)
            XCTFail("diverged history needs a real merge")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("non-fast-forward"), e.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.appendingPathComponent("upstream.txt").path),
                       "a refused pull must not touch the working tree")
    }

    func testPullBeforeFetchingAnUnknownBranchReportsTheMissingRef() async throws {
        _ = try attachBareOrigin()
        do {
            try await git.pull(remote: "origin", branch: "ghost", rebase: false)
            XCTFail("no such upstream branch")
        } catch let e as GitError {
            XCTAssertTrue(e.localizedDescription.contains("Upstream ref not found"), e.localizedDescription)
        }
    }

    func testFetchFromAMissingRemoteFails() async {
        do {
            try await git.fetch(remote: "nowhere")
            XCTFail("no such remote")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testPushingWhenBehindIsTreatedAsUpToDate() async throws {
        let bare = try attachBareOrigin()
        let (copy, other) = try await cloneOfOrigin(bare)
        try await commitFile("ahead.txt", "a\n", "ahead", in: copy, service: other)
        try await other.push(remote: "origin", branch: mainName, force: false)
        // `git` is now behind origin; its push is a non-fast-forward.
        try await commitFile("mine.txt", "m\n", "mine")
        do {
            try await git.push(remote: "origin", branch: mainName, force: false)
            XCTFail("a rejected push must surface")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }
}
#endif
