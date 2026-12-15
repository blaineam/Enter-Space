//
//  GitPanelLogicTests.swift
//  EnterSpaceTests
//
//  The Git panel's pure helpers: error-message sniffing that drives the
//  "Add Token" / "Set Git Identity" alert actions, the detached-HEAD escape
//  target, the status-row badge classification and the per-host token-creation
//  links. No repository, keychain or defaults are touched.
//

import XCTest
@testable import EnterSpace

@MainActor
final class GitPanelLogicTests: XCTestCase {

    func testMissingPATHostIsExtractedFromTheServiceMessage() {
        XCTAssertEqual(GitPanelContent.extractMissingPATHost(
            from: "No Personal Access Token stored for github.com. Add one in Tokens."), "github.com")
        XCTAssertEqual(GitPanelContent.extractMissingPATHost(
            from: "No Personal Access Token stored for gitlab.example.org, then retry"), "gitlab.example.org")
        XCTAssertEqual(GitPanelContent.extractMissingPATHost(
            from: "No Personal Access Token stored for host!"), "host", "trailing punctuation is trimmed")
        XCTAssertNil(GitPanelContent.extractMissingPATHost(from: "No Personal Access Token stored for "))
        XCTAssertNil(GitPanelContent.extractMissingPATHost(from: "No Personal Access Token stored for ..."))
        XCTAssertNil(GitPanelContent.extractMissingPATHost(from: "something else"))
        XCTAssertNil(GitPanelContent.extractMissingPATHost(from: nil))
    }

    func testMissingIdentityDetectionCoversBothPhrasings() {
        XCTAssertTrue(GitPanelContent.isMissingIdentityError("Git author identity not set. Open Identity."))
        XCTAssertTrue(GitPanelContent.isMissingIdentityError("config value 'user.name' was not found"))
        XCTAssertTrue(GitPanelContent.isMissingIdentityError("Config Value 'user.email' was not found"))
        XCTAssertFalse(GitPanelContent.isMissingIdentityError("network down"))
        XCTAssertFalse(GitPanelContent.isMissingIdentityError(nil))
    }

    func testEscapeTargetPrefersMainThenMasterThenDevelop() {
        func b(_ name: String, remote: Bool = false) -> GitBranch { GitBranch(name: name, isRemote: remote, isCurrent: false) }
        XCTAssertEqual(GitPanelContent.escapeTargetBranch(in: [b("develop"), b("master"), b("main")]), "main")
        XCTAssertEqual(GitPanelContent.escapeTargetBranch(in: [b("feature"), b("develop"), b("master")]), "master")
        XCTAssertEqual(GitPanelContent.escapeTargetBranch(in: [b("feature"), b("develop")]), "develop")
        XCTAssertEqual(GitPanelContent.escapeTargetBranch(in: [b("zeta"), b("alpha")]), "zeta", "falls back to the first local branch")
        XCTAssertEqual(GitPanelContent.escapeTargetBranch(in: [b("main", remote: true), b("topic")]), "topic",
                       "remote-only names never count")
        XCTAssertNil(GitPanelContent.escapeTargetBranch(in: []))
        XCTAssertNil(GitPanelContent.escapeTargetBranch(in: [b("main", remote: true)]))
    }

    func testBadgeClassificationFollowsPrecedence() {
        func s(_ i: Character, _ w: Character) -> GitFileStatus { GitFileStatus(path: "f", indexStatus: i, workTreeStatus: w) }
        XCTAssertEqual(GitPanelContent.badge(for: s("?", "?")), .untracked)
        XCTAssertEqual(GitPanelContent.badge(for: s(" ", "D")), .deleted)
        XCTAssertEqual(GitPanelContent.badge(for: s("D", " ")), .deleted)
        XCTAssertEqual(GitPanelContent.badge(for: s("A", " ")), .added)
        XCTAssertEqual(GitPanelContent.badge(for: s(" ", "M")), .modified)
        XCTAssertEqual(GitPanelContent.badge(for: s("A", "M")), .added, "added wins over modified")
        XCTAssertEqual(GitPanelContent.badge(for: s("R", " ")), .other)
    }

    func testStatusLabelsAndFlags() {
        func s(_ i: Character, _ w: Character) -> GitFileStatus { GitFileStatus(path: "f", indexStatus: i, workTreeStatus: w) }
        XCTAssertEqual(s("?", "?").displayLabel, "Untracked")
        XCTAssertEqual(s("A", " ").displayLabel, "Added")
        XCTAssertEqual(s(" ", "D").displayLabel, "Deleted")
        XCTAssertEqual(s(" ", "M").displayLabel, "Modified")
        XCTAssertEqual(s("R", " ").displayLabel, "Staged")
        XCTAssertEqual(s(" ", "T").displayLabel, "Changed")
        XCTAssertTrue(s("M", " ").isStaged)
        XCTAssertFalse(s(" ", "M").isStaged)
        XCTAssertFalse(s("?", "?").isStaged)
    }

    func testTokenCreationLinksPerHostKind() {
        XCTAssertEqual(TokenManagerSheet.tokenCreationURL(for: "github.com")?.absoluteString,
                       "https://github.com/settings/tokens/new?description=Enter%20Space&scopes=repo")
        XCTAssertEqual(TokenManagerSheet.tokenCreationURL(for: " GitLab.example.org ")?.absoluteString,
                       "https://gitlab.example.org/-/user_settings/personal_access_tokens")
        XCTAssertEqual(TokenManagerSheet.tokenCreationURL(for: "bitbucket.org")?.absoluteString,
                       "https://bitbucket.org/account/settings/app-passwords/new")
        XCTAssertEqual(TokenManagerSheet.tokenCreationURL(for: "gitea.home")?.absoluteString,
                       "https://gitea.home/user/settings/applications")
        XCTAssertEqual(TokenManagerSheet.tokenCreationURL(for: "git.sr.ht")?.absoluteString, "https://git.sr.ht")
        XCTAssertNil(TokenManagerSheet.tokenCreationURL(for: "   "))
    }

    func testGitErrorDescriptionsAndInformationalFlag() {
        XCTAssertTrue(GitError.alreadyUpToDate.isInformational)
        XCTAssertFalse(GitError.notARepository.isInformational)
        XCTAssertFalse(GitError.operationFailed("x").isInformational)
        XCTAssertEqual(GitError.operationFailed("boom").errorDescription, "boom")
        XCTAssertEqual(GitError.missingCredential("tok").errorDescription, "Missing credential: tok")
        XCTAssertTrue(GitError.unsupportedOperation("rebase").errorDescription?.contains("rebase") ?? false)
        XCTAssertTrue(GitError.invalidOutput("junk").errorDescription?.contains("junk") ?? false)
        XCTAssertNotNil(GitError.notARepository.errorDescription)
        XCTAssertEqual(GitError.alreadyUpToDate.errorDescription, "Already up to date.")
    }

    func testLegacyPorcelainAndLogParsers() {
        let porcelain = " M a.txt\0A  b.txt\0R  new.txt\0old.txt\0?? c.txt\0xx\0"
        let rows = GitService.parsePorcelainZ(porcelain)
        XCTAssertEqual(rows.map(\.path), ["a.txt", "b.txt", "new.txt", "c.txt"], "a rename consumes its source path")
        XCTAssertEqual(rows[0].workTreeStatus, "M")
        XCTAssertEqual(rows[1].indexStatus, "A")

        let record = ["abc123def", "abc123d", "Ada", "ada@example.com", "2024-05-01T10:00:00Z", "Subject line", "Body\twith tab"]
            .joined(separator: "\t")
        let commits = GitService.parseLog(record + "\0\0bad\trecord\0")
        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].shortHash, "abc123d")
        XCTAssertEqual(commits[0].subject, "Subject line")
        XCTAssertEqual(commits[0].body, "Body\twith tab")
        XCTAssertEqual(commits[0].date, Date(timeIntervalSince1970: 1_714_557_600))
    }
}
