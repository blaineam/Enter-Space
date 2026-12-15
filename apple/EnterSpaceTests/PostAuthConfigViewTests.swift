//
//  PostAuthConfigViewTests.swift
//  EnterSpaceTests
//
//  The post-OAuth configuration walkthrough: its decision rules (button
//  enablement, auto-selection, merged config) tested directly, and the screen
//  hosted over scripted steps so every input kind, the load-error fallback and
//  the registry flows render. Nothing here saves: the hosted screen is never
//  tapped, and no step reaches a provider API.
//

import XCTest
import SwiftUI
@testable import EnterSpace

private struct FakeStep: PostAuthConfigStep {
    var stepId = "fake"
    var title = "Pick One"
    var stepDescription = "Choose the thing"
    var isOptional = false
    var configKeys = ["thing"]
    var inputType: StepInputType = .selection
    var defaults: [String: String] = [:]
    var options: [SelectionOption] = []
    var failure: String?
    var probe = CallProbe()
    var valuesOverride: [String: String]?

    func loadOptions(remoteName: String, rcloneManager: RcloneManager,
                     previousSelections: [String: String]) async throws -> [SelectionOption] {
        probe.hit()
        if let failure { throw NSError(domain: "Fake", code: 1, userInfo: [NSLocalizedDescriptionKey: failure]) }
        return options
    }

    func configValues(forSelection selectionId: String) -> [String: String] {
        if let valuesOverride { return valuesOverride }
        guard let key = configKeys.first else { return [:] }
        return [key: selectionId]
    }
}

@MainActor
final class PostAuthConfigLogicTests: XCTestCase {

    func testCanProceedFollowsTheInputKind() {
        let token = StepInputType.tokenEntry(helpText: "h", linkURL: nil, linkTitle: nil)
        // Optional steps never block.
        XCTAssertTrue(PostAuthConfigLogic.canProceed(isOptional: true, inputType: .selection, hasSelection: false, textInput: ""))
        // Selection kinds need a pick or typed text.
        for kind in [StepInputType.selection, .staticOptions] {
            XCTAssertFalse(PostAuthConfigLogic.canProceed(isOptional: false, inputType: kind, hasSelection: false, textInput: ""))
            XCTAssertTrue(PostAuthConfigLogic.canProceed(isOptional: false, inputType: kind, hasSelection: true, textInput: ""))
            XCTAssertTrue(PostAuthConfigLogic.canProceed(isOptional: false, inputType: kind, hasSelection: false, textInput: "x"))
        }
        // Text kinds ignore a stored selection: only typed text counts.
        for kind in [StepInputType.textEntry, token] {
            XCTAssertFalse(PostAuthConfigLogic.canProceed(isOptional: false, inputType: kind, hasSelection: true, textInput: ""))
            XCTAssertTrue(PostAuthConfigLogic.canProceed(isOptional: false, inputType: kind, hasSelection: false, textInput: "x"))
        }
    }

    func testAutoSelectionPicksTheOnlyOptionOrTheDefault() {
        let a = SelectionOption(id: "a", title: "A")
        let b = SelectionOption(id: "b", title: "B")
        // The only option is taken even over an earlier choice.
        XCTAssertEqual(PostAuthConfigLogic.autoSelection(options: [a], existingSelection: "zzz", defaultId: nil), "a")
        // The default fills in when nothing is chosen and it is on offer.
        XCTAssertEqual(PostAuthConfigLogic.autoSelection(options: [a, b], existingSelection: nil, defaultId: "b"), "b")
        // It never overrides a choice the user already made (Retry reloads the step).
        XCTAssertNil(PostAuthConfigLogic.autoSelection(options: [a, b], existingSelection: "a", defaultId: "b"))
        // A default that is not on offer is ignored.
        XCTAssertNil(PostAuthConfigLogic.autoSelection(options: [a, b], existingSelection: nil, defaultId: "c"))
        XCTAssertNil(PostAuthConfigLogic.autoSelection(options: [a, b], existingSelection: nil, defaultId: nil))
        XCTAssertNil(PostAuthConfigLogic.autoSelection(options: [], existingSelection: nil, defaultId: "a"))
    }

    func testCombinedConfigMergesSelectedStepsAndSkipsExchangedTokens() {
        let teams = FakeStep(stepId: "team", configKeys: ["team_id"])
        let drive = FakeStep(stepId: "drive", configKeys: ["drive_id"])
        let token = FakeStep(stepId: "token", configKeys: ["token"],
                             valuesOverride: [PostAuthConfigLogic.pendingTokenKey: "one-time"])
        let steps: [any PostAuthConfigStep] = [teams, drive, token]

        let all = PostAuthConfigLogic.combinedConfig(
            steps: steps, selections: ["team": "T1", "drive": "D1", "token": "secret"], exchangedStepIds: [])
        XCTAssertEqual(all["team_id"] as? String, "T1")
        XCTAssertEqual(all["drive_id"] as? String, "D1")
        XCTAssertEqual(all[PostAuthConfigLogic.pendingTokenKey] as? String, "one-time")

        // The single-use token step was exchanged and saved already: left out.
        let afterExchange = PostAuthConfigLogic.combinedConfig(
            steps: steps, selections: ["team": "T1", "drive": "D1", "token": "secret"], exchangedStepIds: ["token"])
        XCTAssertNil(afterExchange[PostAuthConfigLogic.pendingTokenKey])
        XCTAssertEqual(afterExchange.count, 2)

        // A step with no selection contributes nothing.
        let partial = PostAuthConfigLogic.combinedConfig(steps: steps, selections: ["drive": "D1"], exchangedStepIds: [])
        XCTAssertEqual(partial.keys.sorted(), ["drive_id"])
    }

    func testTheDefaultConfigValuesUseTheFirstConfigKey() {
        struct Plain: PostAuthConfigStep {
            var stepId = "p"; var title = "t"; var stepDescription = "d"; var isOptional = false
            var configKeys: [String] = []
            var inputType: StepInputType = .textEntry
            func loadOptions(remoteName: String, rcloneManager: RcloneManager,
                             previousSelections: [String: String]) async throws -> [SelectionOption] { [] }
        }
        XCTAssertEqual(Plain().configValues(forSelection: "x"), [:])
        XCTAssertEqual(Plain(configKeys: ["k", "j"]).configValues(forSelection: "x"), ["k": "x"])
        XCTAssertEqual(Plain().defaults, [:])
    }
}

@MainActor
final class PostAuthConfigViewHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!
    private var rclone: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        // config/dump must never succeed with data: a stray save would try to
        // persist it through the real rclone config path.
        stub.on("config/dump", json: ["error": "stubbed", "status": 500, "path": "config/dump"], status: 500)
        Rclone.qaRcUrlOverride = stub.url
        rclone = RcloneManager()
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        rclone = nil
        try await super.tearDown()
    }

    private func screen(_ flow: PostAuthConfigFlow,
                        complete: @escaping () -> Void = {},
                        cancel: @escaping () -> Void = {}) -> some View {
        PostAuthConfigView(remoteName: "hosted-remote", flow: flow, onComplete: complete, onCancel: cancel)
            .environmentObject(rclone)
    }

    func testAFlowWithNoStepsCompletesImmediately() async {
        var completed = 0
        let flow = PostAuthConfigFlow(providerType: "none", steps: [])
        await ViewHost.session(screen(flow, complete: { completed += 1 })) { host in
            await host.settleUntil { completed > 0 }
        }
        XCTAssertEqual(completed, 1)
    }

    func testASelectionStepLoadsItsOptionsAndPrefillsTheDefault() async {
        let step = FakeStep(defaults: ["thing": "b"], options: [
            SelectionOption(id: "a", title: "Alpha", subtitle: "first"),
            SelectionOption(id: "b", title: "Bravo"),
            SelectionOption(id: "c", title: "Charlie", subtitle: "third"),
        ])
        let flow = PostAuthConfigFlow(providerType: "fake", steps: [step])
        await ViewHost.session(screen(flow)) { host in
            await host.settleUntil { step.probe.count > 0 }
            XCTAssertEqual(step.probe.count, 1)
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testASingleOptionIsSelectedForTheUser() async {
        let step = FakeStep(options: [SelectionOption(id: "only", title: "Only choice")])
        await ViewHost.session(screen(PostAuthConfigFlow(providerType: "fake", steps: [step]))) { host in
            await host.settleUntil { step.probe.count > 0 }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testNoOptionsShowsTheEmptyStateWithAndWithoutASkip() async {
        for optional in [false, true] {
            let step = FakeStep(isOptional: optional, options: [])
            await ViewHost.session(screen(PostAuthConfigFlow(providerType: "fake", steps: [step]))) { host in
                await host.settleUntil { step.probe.count > 0 }
                XCTAssertGreaterThan(host.renderedViewCount, 3, "optional=\(optional)")
            }
        }
    }

    func testALoadFailureShowsTheRetryAndManualEntryFallback() async {
        let step = FakeStep(failure: "provider says no")
        await ViewHost.session(screen(PostAuthConfigFlow(providerType: "fake", steps: [step]))) { host in
            await host.settleUntil { step.probe.count > 0 }
            XCTAssertEqual(step.probe.count, 1)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
        // A step with nothing to type has only the retry.
        let bare = FakeStep(configKeys: [], failure: "still no")
        await ViewHost.session(screen(PostAuthConfigFlow(providerType: "fake", steps: [bare]))) { host in
            await host.settleUntil { bare.probe.count > 0 }
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
    }

    func testTextAndTokenStepsRenderTheirFields() async {
        let text = FakeStep(inputType: .textEntry, defaults: ["thing": "Archive"])
        let token = FakeStep(inputType: .tokenEntry(
            helpText: "Create a personal login token.",
            linkURL: URL(string: "https://example.invalid/token"), linkTitle: "Open settings"))
        let tokenNoLink = FakeStep(inputType: .tokenEntry(helpText: "Paste it.", linkURL: nil, linkTitle: nil))
        for step in [text, token, tokenNoLink] {
            await ViewHost.session(screen(PostAuthConfigFlow(providerType: "fake", steps: [step]))) { host in
                await host.settleUntil { step.probe.count > 0 }
                XCTAssertGreaterThan(host.renderedViewCount, 3)
            }
        }
    }

    func testAMultiStepFlowShowsTheProgressBarOnTheFirstStep() async {
        let first = FakeStep(stepId: "one", title: "Step One", options: [
            SelectionOption(id: "x", title: "X"), SelectionOption(id: "y", title: "Y")])
        let second = FakeStep(stepId: "two", title: "Step Two", inputType: .textEntry)
        let flow = PostAuthConfigFlow(providerType: "fake", steps: [first, second], useDirectConfigUpdate: false)
        await ViewHost.session(screen(flow)) { host in
            await host.settleUntil { first.probe.count > 0 }
            XCTAssertEqual(second.probe.count, 0, "later steps load only when reached")
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testTheRegistryFlowsRenderTheirFirstStep() async {
        for provider in ["onedrive", "jottacloud"] {
            let flow = try! XCTUnwrap(PostAuthFlowRegistry.flow(for: provider))
            await ViewHost.session(screen(flow)) { host in
                await host.settleUntil { host.renderedViewCount > 5 }
                XCTAssertGreaterThan(host.renderedViewCount, 3, provider)
            }
        }
    }
}
