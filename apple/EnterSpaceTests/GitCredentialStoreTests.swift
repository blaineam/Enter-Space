//
//  GitCredentialStoreTests.swift
//  EnterSpaceTests
//
//  Per-host Git PATs (in-memory ESKeychain under XCTest), host detection, the
//  SSH/HTTPS URL helpers, and the per-repo SSH-key pin. The pin lives in
//  UserDefaults.standard, so every test uses a unique repo path and removes it.
//

import XCTest
@testable import EnterSpace

@MainActor
final class GitCredentialStoreTests: XCTestCase {

    private let store = GitCredentialStore.shared

    override func setUp() {
        super.setUp()
        ESKeychain.resetInMemoryStore()
    }

    override func tearDown() {
        ESKeychain.resetInMemoryStore()
        super.tearDown()
    }

    // MARK: - Host kinds

    func testHostDetection() {
        XCTAssertEqual(GitHostKind.detect(host: "github.com"), .github)
        XCTAssertEqual(GitHostKind.detect(host: "GitHub.Enterprise.corp"), .github)
        XCTAssertEqual(GitHostKind.detect(host: "gitlab.example.org"), .gitlab)
        XCTAssertEqual(GitHostKind.detect(host: "bitbucket.org"), .bitbucket)
        XCTAssertEqual(GitHostKind.detect(host: "gitea.home"), .gitea)
        XCTAssertEqual(GitHostKind.detect(host: "codeberg.org"), .gitea)
        XCTAssertEqual(GitHostKind.detect(host: "git.sr.ht"), .other)
    }

    func testDisplayNamesAndTokenUsernames() {
        XCTAssertEqual(GitHostKind.allCases.map(\.displayName), ["GitHub", "GitLab", "Bitbucket", "Gitea", "Other"])
        XCTAssertEqual(GitHostKind.bitbucket.tokenUsername, "x-token-auth")
        for kind in GitHostKind.allCases where kind != .bitbucket {
            XCTAssertEqual(kind.tokenUsername, "oauth2")
        }
        XCTAssertEqual(GitHostKind.github.id, "github")
    }

    // MARK: - URL helpers

    func testIsSSHRemote() {
        XCTAssertTrue(GitCredentialStore.isSSHRemote("git@github.com:o/r.git"))
        XCTAssertTrue(GitCredentialStore.isSSHRemote("  ssh://git@host/o/r.git\n"))
        XCTAssertFalse(GitCredentialStore.isSSHRemote("https://github.com/o/r.git"))
        XCTAssertFalse(GitCredentialStore.isSSHRemote("/local/path"))
    }

    func testHostExtraction() {
        XCTAssertEqual(GitCredentialStore.host(for: "git@github.com:o/r.git"), "github.com")
        XCTAssertEqual(GitCredentialStore.host(for: "ssh://git@gitlab.example.org:2222/o/r.git"), "gitlab.example.org")
        XCTAssertEqual(GitCredentialStore.host(for: " https://codeberg.org/o/r.git "), "codeberg.org")
        XCTAssertNil(GitCredentialStore.host(for: "git@:o/r.git"), "empty host")
        XCTAssertNil(GitCredentialStore.host(for: "not a url"))
    }

    // MARK: - Tokens

    func testTokenRoundTripOverwriteAndDelete() throws {
        XCTAssertNil(store.token(host: "github.com"))
        try store.setToken("ghp_one", host: "github.com")
        XCTAssertEqual(store.token(host: "github.com"), "ghp_one")
        try store.setToken("ghp_two", host: "github.com")
        XCTAssertEqual(store.token(host: "github.com"), "ghp_two")
        try store.deleteToken(host: "github.com")
        XCTAssertNil(store.token(host: "github.com"))
        try store.deleteToken(host: "github.com")
    }

    func testEmptyTokenDeletes() throws {
        try store.setToken("secret", host: "gitlab.com")
        try store.setToken("", host: "gitlab.com")
        XCTAssertNil(store.token(host: "gitlab.com"))
    }

    func testStoredHostsAreSorted() throws {
        XCTAssertTrue(store.storedHosts().isEmpty)
        try store.setToken("a", host: "gitlab.com")
        try store.setToken("b", host: "bitbucket.org")
        try store.setToken("c", host: "github.com")
        XCTAssertEqual(store.storedHosts(), ["bitbucket.org", "github.com", "gitlab.com"])
    }

    func testHttpsURLWithTokenEmbedsTheHostSpecificUser() throws {
        try store.setToken("tok/en+1@x", host: "github.com")
        try store.setToken("bbtoken", host: "bitbucket.org")
        let gh = try XCTUnwrap(store.httpsURLWithToken(for: "https://github.com/o/r.git"))
        let ghParts = try XCTUnwrap(URLComponents(string: gh))
        XCTAssertEqual(ghParts.user, "oauth2")
        XCTAssertEqual(ghParts.percentEncodedPassword.flatMap { $0.removingPercentEncoding }, "tok/en+1@x")
        XCTAssertEqual(ghParts.host, "github.com")
        XCTAssertEqual(ghParts.path, "/o/r.git")
        let bb = try XCTUnwrap(store.httpsURLWithToken(for: "https://bitbucket.org/o/r.git"))
        XCTAssertEqual(URLComponents(string: bb)?.user, "x-token-auth")
    }

    func testHttpsURLWithTokenDeclinesWhenNotApplicable() throws {
        try store.setToken("t", host: "github.com")
        XCTAssertNil(store.httpsURLWithToken(for: "git@github.com:o/r.git"), "ssh remotes are not rewritten here")
        XCTAssertNil(store.httpsURLWithToken(for: "https://gitlab.com/o/r.git"), "no token for that host")
        XCTAssertNil(store.httpsURLWithToken(for: "ftp://github.com/o/r.git"))
        XCTAssertNil(store.httpsURLWithToken(for: "garbage"))
    }

    // MARK: - SSH key pin

    func testSSHKeyPinRoundTrip() {
        let repo = "/tmp/GitCredentialStoreTests-\(UUID().uuidString)"
        defer { store.setSSHKeyId(nil, forRepoPath: repo) }
        XCTAssertNil(store.sshKeyId(forRepoPath: repo))
        let id = UUID()
        store.setSSHKeyId(id, forRepoPath: repo)
        XCTAssertEqual(store.sshKeyId(forRepoPath: repo), id)
        let other = UUID()
        store.setSSHKeyId(other, forRepoPath: repo)
        XCTAssertEqual(store.sshKeyId(forRepoPath: repo), other)
        store.setSSHKeyId(nil, forRepoPath: repo)
        XCTAssertNil(store.sshKeyId(forRepoPath: repo))
    }

    // MARK: - Identity snapshot

    func testIdentitySnapshotCompleteness() {
        XCTAssertTrue(GitIdentitySnapshot(name: "A", email: "a@b").isComplete)
        XCTAssertFalse(GitIdentitySnapshot(name: "", email: "a@b").isComplete)
        XCTAssertFalse(GitIdentitySnapshot(name: "A", email: "").isComplete)
    }
}
