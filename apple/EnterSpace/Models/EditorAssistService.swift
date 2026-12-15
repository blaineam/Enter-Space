//
//  EditorAssistService.swift
//  EnterSpace
//
//  The model behind the code editor's Inline Assist (⌘I). Keystone owns the UI
//  and the undo story; this picks a provider and returns the rewritten text.
//
//  Providers:
//    • Ari's Local Inference API (macOS): a loopback OpenAI-compatible server
//      Ari runs when the user enables it. Ari holds the provider keys; we hold
//      only Ari's bearer token, which the user pastes once (a sandboxed app
//      can't read Ari's keychain item).
//    • Apple's on-device model (FoundationModels), when available.
//

import Foundation
import Keystone
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

enum EditorAssistProvider: String, CaseIterable, Identifiable {
    case automatic, ari, apple, off
    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return String(localized: "Automatic")
        case .ari: return String(localized: "Ari (local API)")
        case .apple: return String(localized: "Apple Intelligence (on device)")
        case .off: return String(localized: "Off")
        }
    }
}

/// User choices for Inline Assist. Stored in UserDefaults; the Ari token in the keychain.
@MainActor
final class EditorAssistSettings: ObservableObject {
    static let shared = EditorAssistSettings()

    private enum Keys {
        static let provider = "editorAssist.provider"
        static let allowRemoteFiles = "editorAssist.allowRemoteFiles"
        static let ariEndpoint = "editorAssist.ariEndpoint"
        static let ariModel = "editorAssist.ariModel"
        static let keychainService = "com.blainemiller.ReSpace.editor-assist"
        static let keychainAccount = "ari-local-api"
    }

    static let defaultAriEndpoint = "http://127.0.0.1:8765"

    @Published var provider: EditorAssistProvider {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: Keys.provider) }
    }
    /// Remote files leave the device when a cloud model answers, so this is opt-in.
    @Published var allowRemoteFiles: Bool {
        didSet { UserDefaults.standard.set(allowRemoteFiles, forKey: Keys.allowRemoteFiles) }
    }
    @Published var ariEndpoint: String {
        didSet { UserDefaults.standard.set(ariEndpoint, forKey: Keys.ariEndpoint) }
    }
    @Published var ariModel: String {
        didSet { UserDefaults.standard.set(ariModel, forKey: Keys.ariModel) }
    }
    @Published private(set) var hasAriToken: Bool

    private init() {
        let defaults = UserDefaults.standard
        provider = EditorAssistProvider(rawValue: defaults.string(forKey: Keys.provider) ?? "") ?? .automatic
        allowRemoteFiles = defaults.bool(forKey: Keys.allowRemoteFiles)
        ariEndpoint = defaults.string(forKey: Keys.ariEndpoint) ?? Self.defaultAriEndpoint
        ariModel = defaults.string(forKey: Keys.ariModel) ?? ""
        hasAriToken = Self.readToken() != nil
    }

    /// Whether the editor should offer Inline Assist for this file at all.
    func isAvailable(forRemoteFile isRemote: Bool) -> Bool {
        // Never offered in mainland China (see EditorAssistRegion).
        guard !EditorAssistRegion.isRestricted else { return false }
        guard provider != .off else { return false }
        if isRemote && !allowRemoteFiles { return false }
        return true
    }

    // MARK: Token

    var ariToken: String? { Self.readToken() }

    func setAriToken(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Keys.keychainService,
            kSecAttrAccount as String: Keys.keychainAccount,
        ]
        _ = ESKeychain.delete(base as CFDictionary)
        if !trimmed.isEmpty, let data = trimmed.data(using: .utf8) {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = ESKeychain.add(add as CFDictionary, nil)
        }
        hasAriToken = !trimmed.isEmpty
    }

    private static func readToken() -> String? {
        #if DEBUG
        // UI-test seam (DEBUG, -UITestMode only): the Mac UI suite hands Ari's
        // token through the launch environment instead of the keychain. The
        // ad-hoc-signed .uitest build has no stable code identity, so a keychain
        // item it wrote would raise a SecurityAgent prompt on the next rebuild.
        // See Scripts/soren/ari-assist and Documentation/AriAssistQA.md.
        if ESUITestMode.isActive,
           let seeded = ProcessInfo.processInfo.environment["ES_UITEST_ARI_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !seeded.isEmpty {
            return seeded
        }
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Keys.keychainService,
            kSecAttrAccount as String: Keys.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard ESKeychain.copyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            return nil
        }
        return token
    }
}

enum EditorAssistError: LocalizedError {
    case unavailableInRegion
    case turnedOff
    case remoteFilesNotAllowed
    case noProvider
    case ariNotConfigured
    case ariUnavailable(String)
    case appleUnavailable
    case selectionTooLong
    case emptyReply

    var errorDescription: String? {
        switch self {
        case .unavailableInRegion: return String(localized: "Inline Assist is not available in your region.")
        case .turnedOff: return String(localized: "Inline Assist is turned off in Settings › Advanced › Code Editor Assist.")
        case .remoteFilesNotAllowed: return String(localized: "Inline Assist is not allowed on remote files. Turn it on in Settings › Advanced › Code Editor Assist.")
        case .noProvider: return String(localized: "No model is available. Set up Ari's local API or Apple Intelligence in Settings.")
        case .ariNotConfigured: return String(localized: "Paste Ari's local API token in Settings › Advanced › Code Editor Assist.")
        case .ariUnavailable(let detail): return String(localized: "Ari's local API did not answer: \(detail)")
        case .appleUnavailable: return String(localized: "Apple Intelligence is not available on this device.")
        case .selectionTooLong: return String(localized: "The selection is too long for the on-device model. Select less text or use Ari.")
        case .emptyReply: return String(localized: "The model returned nothing.")
        }
    }
}

struct AriModelInfo: Identifiable, Hashable {
    let id: String
    let displayName: String
    let isPrivate: Bool
}

/// Routes an inline-assist request to a provider and returns the replacement text.
actor EditorAssistService {
    static let shared = EditorAssistService()

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 180
        return URLSession(configuration: configuration)
    }()

    func rewrite(_ request: InlineAssistRequest, isRemoteFile: Bool) async throws -> String {
        // Refuse in mainland China regardless of provider or how the request got here.
        if await EditorAssistRegion.resolvedRestricted() { throw EditorAssistError.unavailableInRegion }
        let settings = await MainActor.run { () -> (EditorAssistProvider, Bool, String, String, String?) in
            let s = EditorAssistSettings.shared
            return (s.provider, s.allowRemoteFiles, s.ariEndpoint, s.ariModel, s.ariToken)
        }
        let (provider, allowRemote, endpoint, model, token) = settings
        guard provider != .off else { throw EditorAssistError.turnedOff }
        if isRemoteFile && !allowRemote { throw EditorAssistError.remoteFilesNotAllowed }

        let prompt = Self.prompt(for: request)
        let reply: String
        switch provider {
        case .ari:
            reply = try await viaAri(prompt, endpoint: endpoint, model: model, token: token)
        case .apple:
            reply = try await viaApple(prompt, selectionLength: request.selectedText.utf16.count)
        case .automatic:
            #if os(macOS)
            if token != nil {
                do {
                    reply = try await viaAri(prompt, endpoint: endpoint, model: model, token: token)
                } catch EditorAssistError.ariUnavailable {
                    reply = try await viaApple(prompt, selectionLength: request.selectedText.utf16.count)
                }
            } else {
                reply = try await viaApple(prompt, selectionLength: request.selectedText.utf16.count)
            }
            #else
            reply = try await viaApple(prompt, selectionLength: request.selectedText.utf16.count)
            #endif
        case .off:
            throw EditorAssistError.turnedOff
        }
        let cleaned = Self.cleanReply(reply, original: request.selectedText)
        guard !cleaned.isEmpty || request.selectedText.isEmpty else { throw EditorAssistError.emptyReply }
        return cleaned
    }

    // MARK: Prompt

    static let systemInstructions = """
    You edit code and text inside a code editor. Rewrite only the provided selection according to the instruction. \
    Reply with the replacement text alone: no explanation, no Markdown fences, and none of the surrounding context. \
    Keep the original indentation style and line endings. If no change is needed, return the selection unchanged.
    """

    static func prompt(for request: InlineAssistRequest) -> (system: String, user: String) {
        let user = """
        Language: \(request.language.displayName)
        Instruction: \(request.instruction)

        Context before the selection:
        <<<
        \(request.contextBefore)
        >>>

        Selection to rewrite:
        <<<
        \(request.selectedText)
        >>>

        Context after the selection:
        <<<
        \(request.contextAfter)
        >>>
        """
        return (systemInstructions, user)
    }

    /// Models like to wrap code in fences even when told not to; take them off.
    static func cleanReply(_ reply: String, original: String) -> String {
        var text = reply.replacingOccurrences(of: "\r\n", with: "\n")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            var lines = trimmed.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") { lines.removeLast() }
            text = lines.joined(separator: "\n")
        }
        // Match the selection's trailing-newline convention.
        if !original.hasSuffix("\n") { while text.hasSuffix("\n") { text.removeLast() } }
        else if !text.hasSuffix("\n") { text += "\n" }
        return text
    }

    // MARK: Ari

    private func viaAri(_ prompt: (system: String, user: String), endpoint: String, model: String, token: String?) async throws -> String {
        guard let token, !token.isEmpty else { throw EditorAssistError.ariNotConfigured }
        guard let url = URL(string: endpoint)?.appendingPathComponent("v1/chat/completions") else {
            throw EditorAssistError.ariUnavailable("bad endpoint")
        }
        var body: [String: Any] = [
            "messages": [
                ["role": "system", "content": prompt.system],
                ["role": "user", "content": prompt.user],
            ],
            "stream": false,
            "max_tokens": 8192,
        ]
        if !model.isEmpty { body["model"] = model }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw EditorAssistError.ariUnavailable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw EditorAssistError.ariUnavailable("no response") }
        guard http.statusCode == 200 else {
            let detail = String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? ""
            throw EditorAssistError.ariUnavailable("HTTP \(http.statusCode) \(detail)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw EditorAssistError.ariUnavailable("unexpected reply")
        }
        return content
    }

    func ariHealth(endpoint: String, token: String) async -> Bool {
        guard let url = URL(string: endpoint)?.appendingPathComponent("v1/health") else { return false }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 5
        guard let (_, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }

    func ariModels(endpoint: String, token: String) async throws -> [AriModelInfo] {
        guard let url = URL(string: endpoint)?.appendingPathComponent("v1/models") else { throw EditorAssistError.ariUnavailable("bad endpoint") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw EditorAssistError.ariUnavailable("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else { throw EditorAssistError.ariUnavailable("unexpected reply") }
        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return AriModelInfo(id: id, displayName: item["display_name"] as? String ?? id, isPrivate: item["ari_private"] as? Bool ?? false)
        }
    }

    // MARK: Apple

    static var isAppleModelAvailable: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
        #else
        return false
        #endif
    }

    private func viaApple(_ prompt: (system: String, user: String), selectionLength: Int) async throws -> String {
        #if canImport(FoundationModels)
        guard Self.isAppleModelAvailable else { throw EditorAssistError.appleUnavailable }
        // The on-device context window is small; the prompt carries up to 4,000 characters of context too.
        guard selectionLength <= 6_000 else { throw EditorAssistError.selectionTooLong }
        let session = LanguageModelSession(instructions: prompt.system)
        let response = try await session.respond(to: prompt.user)
        return response.content
        #else
        throw EditorAssistError.appleUnavailable
        #endif
    }
}
