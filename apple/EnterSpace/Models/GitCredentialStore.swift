//
//  GitCredentialStore.swift
//  EnterSpace
//
//  Per-host PAT storage for github / gitlab / bitbucket / gitea, plus a
//  per-repository SSH-key-id pin in UserDefaults so the editor doesn't
//  re-prompt every push. PATs live in the device-local Keychain (NOT
//  iCloud-synced) — these tokens are environment-bound credentials and
//  should not roam.
//

import Foundation
import Security
import os.log

private let credLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "GitCreds")

public enum GitHostKind: String, CaseIterable, Identifiable, Codable {
    case github
    case gitlab
    case bitbucket
    case gitea
    case other

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .github: return "GitHub"
        case .gitlab: return "GitLab"
        case .bitbucket: return "Bitbucket"
        case .gitea: return "Gitea"
        case .other: return "Other"
        }
    }

    /// Username portion to embed in HTTPS URLs alongside the token. Most hosts
    /// accept a generic placeholder; bitbucket needs `x-token-auth`.
    public var tokenUsername: String {
        switch self {
        case .github: return "oauth2"
        case .gitlab: return "oauth2"
        case .bitbucket: return "x-token-auth"
        case .gitea: return "oauth2"
        case .other: return "oauth2"
        }
    }

    public static func detect(host: String) -> GitHostKind {
        let h = host.lowercased()
        if h.contains("github") { return .github }
        if h.contains("gitlab") { return .gitlab }
        if h.contains("bitbucket") { return .bitbucket }
        if h.contains("gitea") || h.contains("codeberg") { return .gitea }
        return .other
    }
}

@MainActor
public final class GitCredentialStore: ObservableObject {

    public static let shared = GitCredentialStore()

    private let service = "com.blainemiller.ReSpace.git-pat"
    private let sshPrefDefaultsKey = "git-ui.ssh-key-id-by-repo"

    private init() {}

    // MARK: - PATs (per host)

    public func setToken(_ token: String, host: String) throws {
        guard !token.isEmpty else {
            try deleteToken(host: host)
            return
        }
        let data = Data(token.utf8)
        try store(data: data, account: host)
    }

    public func token(host: String) -> String? {
        guard let data = read(account: host) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func deleteToken(host: String) throws {
        try delete(account: host)
    }

    public func storedHosts() -> [String] {
        // Enumerate all PAT items for our service.
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
        #if !os(tvOS)
        query[kSecAttrAccessGroup as String] = ESAppGroup.id
        #endif
        var result: AnyObject?
        let status = ESKeychain.copyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    // MARK: - SSH key pin per repo

    public func sshKeyId(forRepoPath repoPath: String) -> UUID? {
        guard let dict = UserDefaults.standard.dictionary(forKey: sshPrefDefaultsKey) as? [String: String] else {
            return nil
        }
        guard let raw = dict[repoPath] else { return nil }
        return UUID(uuidString: raw)
    }

    public func setSSHKeyId(_ id: UUID?, forRepoPath repoPath: String) {
        var dict = (UserDefaults.standard.dictionary(forKey: sshPrefDefaultsKey) as? [String: String]) ?? [:]
        if let id {
            dict[repoPath] = id.uuidString
        } else {
            dict.removeValue(forKey: repoPath)
        }
        UserDefaults.standard.set(dict, forKey: sshPrefDefaultsKey)
    }

    // MARK: - URL rewriting

    /// If `originalURL` is an HTTPS URL whose host has a stored PAT, returns a
    /// URL with the token embedded. Otherwise returns nil.
    public func httpsURLWithToken(for originalURL: String) -> String? {
        guard let parsed = URL(string: originalURL),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parsed.host,
              let token = token(host: host) else {
            return nil
        }
        let kind = GitHostKind.detect(host: host)
        let user = kind.tokenUsername
        var components = URLComponents(url: parsed, resolvingAgainstBaseURL: false)
        components?.user = user
        // URLComponents percent-encodes the password itself; pre-escaping it
        // double-encoded tokens containing "/", "@" or "%" (the host then saw
        // a different secret than the one stored).
        components?.password = token
        return components?.url?.absoluteString
    }

    public nonisolated static func isSSHRemote(_ urlString: String) -> Bool {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("git@") { return true }
        if s.hasPrefix("ssh://") { return true }
        return false
    }

    public nonisolated static func host(for urlString: String) -> String? {
        let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Handle scp-style git@host:owner/repo.git — slice between "git@" and ":".
        if s.hasPrefix("git@"), let colonIdx = s.firstIndex(of: ":") {
            let hostStart = s.index(s.startIndex, offsetBy: "git@".count)
            guard hostStart < colonIdx else { return nil }
            let hostPart = String(s[hostStart..<colonIdx])
            return hostPart.isEmpty ? nil : hostPart
        }
        if let scheme = URL(string: s)?.scheme, scheme.lowercased() == "ssh" {
            return URL(string: s)?.host
        }
        return URL(string: s)?.host
    }

    // MARK: - Keychain helpers

    private func store(data: Data, account: String) throws {
        try? delete(account: account)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            // Route through the macOS data-protection keychain so access is
            // governed by our keychain-access-groups entitlement, not a
            // per-app ACL that prompts on every new build signature.
            kSecUseDataProtectionKeychain as String: true
        ]
        #if !os(tvOS)
        query[kSecAttrAccessGroup as String] = ESAppGroup.id
        #endif
        let status = ESKeychain.add(query as CFDictionary, nil)
        if status != errSecSuccess {
            credLogger.error("store failed status=\(LogRedaction.text(status), privacy: .public)")
            throw NSError(domain: "GitCredentialStore", code: Int(status))
        }
    }

    private func read(account: String) -> Data? {
        func copy(dataProtection: Bool) -> (data: Data?, status: OSStatus) {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrSynchronizable as String: false
            ]
            #if !os(tvOS)
            query[kSecAttrAccessGroup as String] = ESAppGroup.id
            #endif
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            var result: AnyObject?
            let status = ESKeychain.copyMatching(query as CFDictionary, &result)
            return (result as? Data, status)
        }

        // Canonical location: data-protection keychain.
        let primary = copy(dataProtection: true)
        if let data = primary.data { return data }

        #if os(macOS)
        // Self-heal any PAT still in the legacy login keychain (reading it may
        // trigger the one-time ACL prompt; we then re-store so it's the last).
        if primary.status == errSecItemNotFound {
            let legacy = copy(dataProtection: false)
            if let data = legacy.data {
                try? store(data: data, account: account)   // re-store into data-protection keychain
                return data
            }
            return nil
        }
        #endif

        if primary.status != errSecSuccess && primary.status != errSecItemNotFound {
            credLogger.error("read failed status=\(LogRedaction.text(primary.status), privacy: .public)")
        }
        return nil
    }

    private func delete(account: String) throws {
        // Delete from BOTH the data-protection and legacy login keychains so a
        // stale legacy copy can't be promoted back by read's self-healing path.
        for dataProtection in [true, false] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: false
            ]
            #if !os(tvOS)
            query[kSecAttrAccessGroup as String] = ESAppGroup.id
            #endif
            if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
            let status = ESKeychain.delete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                credLogger.error("delete failed status=\(LogRedaction.text(status), privacy: .public)")
                throw NSError(domain: "GitCredentialStore", code: Int(status))
            }
        }
    }
}

// MARK: - Git Author Identity

/// Sendable value snapshot of the git author identity. Declared at the
/// top level (NOT nested inside `GitIdentityStore`) so it doesn't inherit
/// the store's `@MainActor` isolation — that would block passing it
/// through the `nonisolated` `runOnRepo` closure inside `GitService`.
public struct GitIdentitySnapshot: Sendable {
    public let name: String
    public let email: String
    public var isComplete: Bool { !name.isEmpty && !email.isEmpty }
}

/// Global git author identity (name + email) shared across every repo the
/// editor touches. libgit2's `git_commit_create_from_stage` resolves the
/// committer from `user.name` / `user.email` on the repo's config — neither
/// of which exist on a fresh iOS repo. We materialise this identity into the
/// repo's local `.git/config` immediately before each commit so SwiftGitX's
/// commit path succeeds without forcing the user to drop into a terminal.
///
/// Stored in UserDefaults (NOT keychain) — name + email are display-level
/// metadata, not credentials, and end up baked into every commit anyway.
@MainActor
public final class GitIdentityStore: ObservableObject {
    public static let shared = GitIdentityStore()

    private let nameKey = "git-ui.identity.name"
    private let emailKey = "git-ui.identity.email"

    @Published public var name: String {
        didSet { UserDefaults.standard.set(name, forKey: nameKey) }
    }
    @Published public var email: String {
        didSet { UserDefaults.standard.set(email, forKey: emailKey) }
    }

    private init() {
        self.name = UserDefaults.standard.string(forKey: nameKey) ?? ""
        self.email = UserDefaults.standard.string(forKey: emailKey) ?? ""
    }

    /// True only when both fields look minimally usable. Empty / whitespace
    /// strings count as missing; we don't bother validating email format
    /// (libgit2 accepts whatever, and over-validation just frustrates users
    /// with non-standard work addresses).
    public var isComplete: Bool {
        !trimmedName.isEmpty && !trimmedEmail.isEmpty
    }

    public var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var trimmedEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var snapshot: GitIdentitySnapshot {
        GitIdentitySnapshot(name: trimmedName, email: trimmedEmail)
    }
}
