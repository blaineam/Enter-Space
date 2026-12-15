//
//  GitLogViewHostingTests.swift
//  EnterSpaceTests
//
//  The commit-history sheet and its diff renderer. The diff view is hosted with
//  every kind of unified-diff line on both platforms. The sheet itself is hosted
//  over a real throwaway repository on iOS (libgit2 in process, repo-local
//  identity, no network, like GitPanelHostingTests) in its list, detail and
//  failed-diff states; on macOS it is hosted over a service that never touches a
//  repository, with a commit selected so the side-by-side diff pane renders.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class GitLogViewHostingTests: XCTestCase {

    private var dir: URL!
    private var git: GitService!

    override func setUp() async throws {
        ESKeychain.resetInMemoryStore()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitLogHosting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        git = GitService(repository: GitRepository(workingDirectory: dir))
    }

    override func tearDown() async throws {
        ESKeychain.resetInMemoryStore()
        try? FileManager.default.removeItem(at: dir)
    }

    private func commit(_ hash: String = "0123456789abcdef0123456789abcdef01234567", subject: String = "Fix the thing",
                        body: String = "A longer explanation\nof the change.") -> GitCommit {
        GitCommit(hash: hash, shortHash: String(hash.prefix(7)), author: "Panel Tester", email: "panel@example.com",
                  date: Date(timeIntervalSince1970: 1_780_000_000), subject: subject, body: body)
    }

    private func settled<V: View>(_ view: V, rounds: Int = 30) async -> Int {
        var count = 0
        await ViewHost.session(view, size: CGSize(width: 800, height: 640)) { host in
            for _ in 0..<rounds {
                await Task.yield()
                ViewHost.spin(0.01)
                host.layout()
            }
            count = host.renderedViewCount
        }
        return count
    }

    // MARK: DiffTextView

    func testDiffRendersEveryLineKind() async {
        let diff = """
        diff --git a/a.txt b/a.txt
        index 83db48f..bf2a5c1 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1,3 +1,3 @@
         unchanged
        -removed line
        +added line

        \\ No newline at end of file
        """
        let n = await settled(DiffTextView(diffText: diff))
        XCTAssertGreaterThan(n, 0)
        let empty = await settled(DiffTextView(diffText: ""))
        XCTAssertGreaterThan(empty, 0)
    }

    // MARK: Sheet

    func testSheetWithNoCommitsAndNoSelection() async {
        let n = await settled(GitLogView(service: git))
        XCTAssertGreaterThan(n, 1)
    }

    func testSheetWithASelectedCommitShowsItsDiffStates() async {
        let c = commit()
        let loaded = await settled(GitLogView(service: git, initialSelected: c,
                                              initialDiffText: "diff --git a/x b/x\n+one\n-two\n@@ -1 +1 @@\n"))
        XCTAssertGreaterThan(loaded, 3)
        let loading = await settled(GitLogView(service: git, initialSelected: c, initialLoading: true))
        XCTAssertGreaterThan(loading, 3)
        let failed = await settled(GitLogView(service: git, initialSelected: c, initialDiffError: "bad object"))
        XCTAssertGreaterThan(failed, 3)
        let bare = commit(subject: "No body", body: "  \n")
        let noBody = await settled(GitLogView(service: git, initialSelected: bare, initialDiffText: "+x"))
        XCTAssertGreaterThan(noBody, 3)
    }

    #if os(iOS)
    private func realRepo() async throws -> GitService {
        _ = try await GitService.runGitOneShot(["init"], in: dir, sshKeyPath: nil)
        let config = dir.appendingPathComponent(".git/config")
        var text = try String(contentsOf: config, encoding: .utf8)
        text += "[user]\n\tname = Log Tester\n\temail = log@example.com\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        let service = GitService(repository: GitRepository(workingDirectory: dir))
        for (i, name) in ["one", "two", "three"].enumerated() {
            try "line \(i)\n".write(to: dir.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
            try await service.commit(message: "Add \(name)\n\nBody for \(name)", paths: ["\(name).txt"])
        }
        await service.refresh()
        return service
    }

    func testListRendersEveryCommitOfARealRepository() async throws {
        let service = try await realRepo()
        XCTAssertEqual(service.commits.count, 3)
        let n = await settled(GitLogView(service: service), rounds: 40)
        XCTAssertGreaterThan(n, 5)
    }

    func testDetailLoadsTheRealDiffForACommit() async throws {
        let service = try await realRepo()
        let head = try XCTUnwrap(service.commits.first)
        let diff = try await service.showCommit(head.hash)
        XCTAssertTrue(diff.contains("three.txt"))
        let n = await settled(GitLogView(service: service, initialSelected: head, showsDetail: true), rounds: 60)
        XCTAssertGreaterThan(n, 5)
    }

    func testDetailShowsTheErrorForAnUnknownCommit() async throws {
        let service = try await realRepo()
        let ghost = commit("ffffffffffffffffffffffffffffffffffffffff")
        let n = await settled(GitLogView(service: service, initialSelected: ghost, showsDetail: true), rounds: 60)
        XCTAssertGreaterThan(n, 5)
    }

    func testDetailForACommitWithAnEmptyBodyAndLoadingState() async throws {
        let service = try await realRepo()
        let c = commit(body: "")
        let n = await settled(GitLogView(service: service, initialSelected: c, initialLoading: true, showsDetail: true), rounds: 4)
        XCTAssertGreaterThan(n, 3)
    }
    #endif
}
