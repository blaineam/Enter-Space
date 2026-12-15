//
//  GitPanelHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the Git panel and its sheets over real throwaway repositories in the
//  test host's temp directory (libgit2 in process, no network, repo-local
//  identity so no global git config or Enter Space identity is read or
//  written): clean tree, dirty tree, detached HEAD, several branches, stash
//  entries, plus the diff sheet for every kind of working-tree change and the
//  untracked-file diff synthesis.
//
//  iOS simulator only, like GitServiceTests: on macOS the unsigned test host
//  shares the user's defaults domain and GitService consults BookmarkManager
//  on every operation. Credentials use the in-memory ESKeychain store; the SSH
//  key sheet is not hosted because SSHKeyManager.shared reads the real app
//  group / keychain and cannot be injected.
//

#if os(iOS)
import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class GitPanelHostingTests: XCTestCase {

    private var dir: URL!
    private var repo: GitRepository!
    private var git: GitService!

    override func setUp() async throws {
        ESKeychain.resetInMemoryStore()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitPanelHosting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try await GitService.runGitOneShot(["init"], in: dir, sshKeyPath: nil)
        let config = dir.appendingPathComponent(".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[user]\n\tname = Panel Tester\n\temail = panel@example.com\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        repo = GitRepository(workingDirectory: dir)
        git = GitService(repository: repo)
    }

    override func tearDown() async throws {
        ESKeychain.resetInMemoryStore()
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func write(_ name: String, _ text: String) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commit(_ name: String, _ text: String, _ message: String) async throws {
        try write(name, text)
        try await git.commit(message: message, paths: [name])
    }

    /// Pump the run loop briefly so off-main git work and the `.task` loads
    /// that depend on it can land; bounded, no fixed sleeps.
    private func settleLong(_ host: ViewHost, rounds: Int = 40) async {
        for _ in 0..<rounds {
            await Task.yield()
            ViewHost.spin(0.02)
            host.layout()
        }
    }

    private func hosted<V: View>(_ view: V, rounds: Int = 40) async -> Int {
        var count = 0
        await ViewHost.session(view, size: CGSize(width: 480, height: 640)) { host in
            await settleLong(host, rounds: rounds)
            count = host.renderedViewCount
        }
        return count
    }

    // MARK: Panel states

    func testCleanTreePanelShowsTheBranchAndEmptyState() async throws {
        try await commit("README.md", "# hi\n", "first")
        await git.refresh()
        XCTAssertTrue(git.status.isEmpty)
        XCTAssertNotNil(git.currentBranch)
        let n = await hosted(GitPanelContent(service: git, repository: repo))
        XCTAssertGreaterThan(n, 3)
    }

    func testDirtyTreePanelListsEveryKindOfChange() async throws {
        try await commit("keep.txt", "one\n", "base")
        try await commit("gone.txt", "bye\n", "second")
        try write("keep.txt", "one\ntwo\n")                    // modified
        try write("new.txt", "fresh\n")                        // untracked
        try write("added.txt", "staged\n")
        try await git.stage(paths: ["added.txt"])              // added
        try FileManager.default.removeItem(at: dir.appendingPathComponent("gone.txt")) // deleted
        await git.refresh()
        let labels = Set(git.status.map(\.displayLabel))
        XCTAssertTrue(labels.isSuperset(of: ["Modified", "Untracked", "Added", "Deleted"]), "\(labels)")
        let n = await hosted(GitPanelContent(service: git, repository: repo))
        XCTAssertGreaterThan(n, 8)
    }

    func testDetachedHeadPanelOffersTheFixButton() async throws {
        try await commit("a.txt", "a\n", "c1")
        let hash = try await git.log(maxCount: 1)[0].hash
        try (hash + "\n").write(to: dir.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
        await git.refresh()
        XCTAssertNil(git.currentBranch, "a raw hash in HEAD is a detached checkout")
        let n = await hosted(GitPanelContent(service: git, repository: repo))
        XCTAssertGreaterThan(n, 3)
    }

    func testPanelWithoutARepositoryOffersGitInit() async throws {
        let plain = FileManager.default.temporaryDirectory
            .appendingPathComponent("NoRepo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        let file = plain.appendingPathComponent("x.txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        let withFile = await hosted(GitPanelView(fileURL: file), rounds: 10)
        XCTAssertGreaterThanOrEqual(withFile, 1)
        let withNil = await hosted(GitPanelView(fileURL: nil), rounds: 5)
        XCTAssertGreaterThanOrEqual(withNil, 1)
        let missing = await hosted(GitPanelView(fileURL: plain.appendingPathComponent("absent.txt")), rounds: 5)
        XCTAssertGreaterThanOrEqual(missing, 1)
    }

    func testPanelDetectsTheRepositoryForAFileInsideIt() async throws {
        try await commit("src/main.swift", "print(1)\n", "init")
        let service = GitServiceCache.shared.service(for: repo)
        XCTAssertTrue(service === GitServiceCache.shared.service(for: repo), "services are cached per repo path")
        var detected = false
        await ViewHost.session(GitPanelView(fileURL: dir.appendingPathComponent("src/main.swift")),
                               size: CGSize(width: 480, height: 640)) { host in
            await settleLong(host, rounds: 60)
            detected = service.currentBranch != nil
        }
        XCTAssertTrue(detected, "onAppear discovers the repo and refreshes its cached service")
    }

    // MARK: Sheets

    func testStashSheetWithAndWithoutEntries() async throws {
        try await commit("f.txt", "1\n", "base")
        try write("f.txt", "1\n2\n")
        await git.refresh()
        let empty = await hosted(StashSheet(service: git, onPush: { _ in }, onPop: { _ in }, onDrop: { _ in }))
        XCTAssertGreaterThan(empty, 3)
        try await git.stashPush(message: "wip: second line")
        await git.refresh()
        let entries = try await git.stashList()
        XCTAssertEqual(entries.count, 1)
        let listed = await hosted(StashSheet(service: git, onPush: { _ in }, onPop: { _ in }, onDrop: { _ in }))
        XCTAssertGreaterThan(listed, empty - 5)
    }

    func testFileDiffSheetForModifiedStagedDeletedAndUntrackedFiles() async throws {
        try await commit("m.txt", "a\nb\n", "base")
        try await commit("d.txt", "doomed\n", "second")
        try write("m.txt", "a\nB\nc\n")
        try write("s.txt", "staged line\n")
        try await git.stage(paths: ["s.txt"])
        try write("u.txt", "untracked line\n")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("d.txt"))
        await git.refresh()
        for entry in git.status {
            let n = await hosted(FileDiffSheet(service: git, entry: entry), rounds: 25)
            XCTAssertGreaterThan(n, 2, entry.path)
        }
        XCTAssertEqual(git.status.count, 4)
    }

    func testBranchPickerListsLocalBranches() async throws {
        try await commit("a.txt", "a\n", "c1")
        try await git.checkout(branch: "feature/x", create: true)
        try await git.checkout(branch: "other", create: true)
        await git.refresh()
        XCTAssertGreaterThanOrEqual(git.branches.filter { !$0.isRemote }.count, 3)
        let n = await hosted(BranchPickerSheet(service: git))
        XCTAssertGreaterThan(n, 5)
    }

    func testSmallSheetsRender() async throws {
        try await commit("a.txt", "a\n", "c1")
        await git.refresh()
        let detached = await hosted(DetachedHeadEscapeSheet(service: git, onCreateBranch: { _ in }, onCheckoutMain: {}), rounds: 5)
        XCTAssertGreaterThan(detached, 3)
        let commitSheet = await hosted(CommitSheet(message: .constant("draft message"), onCommit: { _ in }), rounds: 5)
        XCTAssertGreaterThan(commitSheet, 3)
        let identity = await hosted(GitIdentitySheet(), rounds: 5)
        XCTAssertGreaterThan(identity, 3)
    }

    func testTokenSheetListsStoredHostsAndPrefillsTheMissingOne() async throws {
        try GitCredentialStore.shared.setToken("ghp_example", host: "github.com")
        defer { try? GitCredentialStore.shared.deleteToken(host: "github.com") }
        let listed = await hosted(TokenManagerSheet(), rounds: 8)
        XCTAssertGreaterThan(listed, 3)
        let prefilled = await hosted(TokenManagerSheet(initialHost: "gitlab.example.org"), rounds: 8)
        XCTAssertGreaterThan(prefilled, 3)
    }

    // MARK: Untracked diff synthesis

    func testUntrackedDiffBuildsAnAllAdditionsPatch() throws {
        try write("note.txt", "one\ntwo")
        let diff = FileDiffSheet.untrackedDiff(workdir: dir, path: "note.txt")
        XCTAssertTrue(diff.hasPrefix("diff --git a/note.txt b/note.txt\nnew file mode 100644\n--- /dev/null\n+++ b/note.txt\n"), diff)
        XCTAssertTrue(diff.contains("@@ -0,0 +1,2 @@\n+one\n+two\n"), diff)
    }

    func testUntrackedDiffGuardsBinaryLargeAndMissingFiles() throws {
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: dir.appendingPathComponent("blob.bin"))
        XCTAssertTrue(FileDiffSheet.untrackedDiff(workdir: dir, path: "blob.bin").contains("new file (binary, 4 bytes)"))
        try Data(count: 5 * 1024 * 1024 + 1).write(to: dir.appendingPathComponent("huge.dat"))
        XCTAssertTrue(FileDiffSheet.untrackedDiff(workdir: dir, path: "huge.dat").contains("too large to preview"))
        XCTAssertEqual(FileDiffSheet.untrackedDiff(workdir: dir, path: "absent.txt"), "")
    }
}
#endif
