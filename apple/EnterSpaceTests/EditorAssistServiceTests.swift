import XCTest
@testable import EnterSpace
import Keystone

final class EditorAssistServiceTests: XCTestCase {
    func testCleanReplyStripsFencesAndMatchesTrailingNewline() {
        XCTAssertEqual(EditorAssistService.cleanReply("```swift\nlet a = 1\n```\n", original: "let a = 0"), "let a = 1")
        XCTAssertEqual(EditorAssistService.cleanReply("let a = 1", original: "let a = 0\n"), "let a = 1\n")
        XCTAssertEqual(EditorAssistService.cleanReply("x\r\ny\r\n", original: "a\nb\n"), "x\ny\n")
    }

    @MainActor
    func testRemoteFilesAreOptIn() {
        let settings = EditorAssistSettings.shared
        let savedProvider = settings.provider
        let savedRemote = settings.allowRemoteFiles
        defer {
            settings.provider = savedProvider
            settings.allowRemoteFiles = savedRemote
        }
        settings.provider = .automatic
        settings.allowRemoteFiles = false
        XCTAssertTrue(settings.isAvailable(forRemoteFile: false))
        XCTAssertFalse(settings.isAvailable(forRemoteFile: true))
        settings.allowRemoteFiles = true
        XCTAssertTrue(settings.isAvailable(forRemoteFile: true))
        settings.provider = .off
        XCTAssertFalse(settings.isAvailable(forRemoteFile: false))
    }

    func testPromptCarriesInstructionSelectionAndContext() {
        let request = InlineAssistRequest(instruction: "make it const", selectedText: "let a = 1", selectionRange: NSRange(location: 10, length: 9), language: .swift, contextBefore: "// before", contextAfter: "// after", documentLength: 40)
        let prompt = EditorAssistService.prompt(for: request)
        XCTAssertTrue(prompt.user.contains("Instruction: make it const"))
        XCTAssertTrue(prompt.user.contains("let a = 1"))
        XCTAssertTrue(prompt.user.contains("// before") && prompt.user.contains("// after"))
        XCTAssertTrue(prompt.system.contains("no Markdown fences"))
    }
}
