//
//  EditorAssistAriRoundTripTests.swift
//  EnterSpaceTests
//
//  The Inline Assist (⌘I) round trip through a REAL Ari: EditorAssistService
//  posts the selection + instruction to Ari's Local Inference API on loopback,
//  Ari forwards it to its "OpenAI-compatible server" provider — in QA a tiny
//  deterministic stub that uppercases the selection — and the rewritten text
//  comes back through Ari and the service's reply cleaning.
//
//  Runs only where the Soren `ari-assist` suite has started Ari and the stub
//  (the macOS QA VM) and says so through the environment; skips everywhere
//  else, so macos-unit / ios-unit never need an Ari.
//
//    ES_ARI_QA_ENDPOINT  Ari's API base, e.g. http://127.0.0.1:8765
//    ES_ARI_QA_TOKEN     the bearer token Ari was launched with (ARI_LOCAL_API_TOKEN)
//    ES_ARI_QA_MODEL     the catalog id of the stub model (optional; empty = Ari's default)
//
//  Scripts/soren/ari-assist/run.mjs, Documentation/AriAssistQA.md.
//

import XCTest
@testable import EnterSpace
import Keystone

final class EditorAssistAriRoundTripTests: XCTestCase {

    private struct QA {
        let endpoint: String
        let token: String
        let model: String
    }

    private static func qa() throws -> QA {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["ES_ARI_QA_ENDPOINT"], !endpoint.isEmpty,
              let token = env["ES_ARI_QA_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Ari QA endpoint not configured (ES_ARI_QA_ENDPOINT / ES_ARI_QA_TOKEN) — run the Soren ari-assist suite")
        }
        return QA(endpoint: endpoint, token: token, model: env["ES_ARI_QA_MODEL"] ?? "")
    }

    /// Points the shared settings at the QA Ari for one test and restores them after.
    @MainActor
    private func withAriSettings(_ qa: QA, _ body: () async throws -> Void) async throws {
        let settings = EditorAssistSettings.shared
        let saved = (settings.provider, settings.ariEndpoint, settings.ariModel, settings.ariToken, settings.allowRemoteFiles)
        defer {
            settings.provider = saved.0
            settings.ariEndpoint = saved.1
            settings.ariModel = saved.2
            settings.setAriToken(saved.3)
            settings.allowRemoteFiles = saved.4
        }
        settings.provider = .ari
        settings.ariEndpoint = qa.endpoint
        settings.ariModel = qa.model
        settings.setAriToken(qa.token)   // ESKeychain's in-memory store under XCTest
        settings.allowRemoteFiles = true
        try await body()
    }

    private func request(_ selection: String, instruction: String) -> InlineAssistRequest {
        InlineAssistRequest(
            instruction: instruction,
            selectedText: selection,
            selectionRange: NSRange(location: 12, length: (selection as NSString).length),
            language: .swift,
            contextBefore: "struct UsageBar: View {\n    ",
            contextAfter: "\n    let total: Int64\n}",
            documentLength: 80)
    }

    func testAriAnswersHealthAndListsTheQAModel() async throws {
        let qa = try Self.qa()
        let healthy = await EditorAssistService.shared.ariHealth(endpoint: qa.endpoint, token: qa.token)
        XCTAssertTrue(healthy, "GET /v1/health with the bearer token should be 200 at \(qa.endpoint)")
        let models = try await EditorAssistService.shared.ariModels(endpoint: qa.endpoint, token: qa.token)
        XCTAssertFalse(models.isEmpty, "Ari's catalog is empty")
        if !qa.model.isEmpty {
            XCTAssertTrue(models.contains { $0.id == qa.model }, "catalog \(models.map(\.id)) lacks the QA model \(qa.model)")
        }
    }

    func testRewriteGoesThroughAriAndAppliesTheStubTransform() async throws {
        let qa = try Self.qa()
        try await withAriSettings(qa) {
            let selection = "let used: Int64"
            let result = try await EditorAssistService.shared.rewrite(request(selection, instruction: "shout it"), isRemoteFile: true)
            XCTAssertEqual(result, "LET USED: INT64")
        }
    }

    /// The stub wraps its answer in Markdown fences when the instruction says
    /// "fenced": the fences must be gone and the selection's no-trailing-newline
    /// convention kept, exactly as with a chatty real model.
    func testFencedReplyIsCleanedOnTheWayBack() async throws {
        let qa = try Self.qa()
        try await withAriSettings(qa) {
            let selection = "guard total > 0 else { return 0 }"
            let result = try await EditorAssistService.shared.rewrite(request(selection, instruction: "fenced please"), isRemoteFile: true)
            XCTAssertEqual(result, selection.uppercased())
            XCTAssertFalse(result.contains("```"))
        }
    }

    func testWrongTokenIsRefusedByAri() async throws {
        let qa = try Self.qa()
        try await withAriSettings(QA(endpoint: qa.endpoint, token: "ari-not-the-token", model: qa.model)) {
            do {
                _ = try await EditorAssistService.shared.rewrite(request("let a = 1", instruction: "shout"), isRemoteFile: true)
                XCTFail("Ari accepted a wrong bearer token")
            } catch EditorAssistError.ariUnavailable(let detail) {
                XCTAssertTrue(detail.hasPrefix("HTTP 401"), "expected HTTP 401, got: \(detail)")
            }
        }
    }
}
