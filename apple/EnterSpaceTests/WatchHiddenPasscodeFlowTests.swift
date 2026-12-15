//
//  WatchHiddenPasscodeFlowTests.swift
//  EnterSpaceTests
//
//  Pure tests for the security-sensitive passcode flows (Group C2/D):
//    - CHANGING the passcode REQUIRES the current code first,
//    - REMOVING the passcode REQUIRES the current code first,
//    - a malformed new code is rejected on change,
//    - the set-flow (enter → confirm → commit) still holds.
//
//  Logic lives in WatchSyncKit (compiled into the EnterSpace app target) and
//  is reached here via @testable import — no Keychain / watchOS host needed.
//

import XCTest
@testable import EnterSpace

final class WatchHiddenPasscodeFlowTests: XCTestCase {

    // A verifier that treats "1234" as the configured current code.
    private func verifier(current: String) -> (String) -> Bool {
        { $0 == current }
    }

    // MARK: Change gate (C2)

    func testChangeRequiresCorrectCurrentCode() {
        let gate = WatchPasscodeChangeFlow.changeGate(
            currentCode: "0000", newCode: "5678", verifyCurrent: verifier(current: "1234"))
        guard case .wrongCurrent = gate else {
            return XCTFail("Wrong current code must block the change, got \(gate)")
        }
    }

    func testChangeProceedsWithCorrectCurrentAndValidNew() {
        let gate = WatchPasscodeChangeFlow.changeGate(
            currentCode: "1234", newCode: "5678", verifyCurrent: verifier(current: "1234"))
        XCTAssertEqual(gate, .proceed)
    }

    func testChangeRejectsMalformedNewCodeEvenWithCorrectCurrent() {
        let gate = WatchPasscodeChangeFlow.changeGate(
            currentCode: "1234", newCode: "12", verifyCurrent: verifier(current: "1234"))
        guard case .invalidNew = gate else {
            return XCTFail("A too-short new code must be rejected, got \(gate)")
        }
    }

    // MARK: Remove gate (C2)

    func testRemoveRequiresCorrectCurrentCode() {
        let gate = WatchPasscodeChangeFlow.removeGate(
            currentCode: "9999", verifyCurrent: verifier(current: "1234"))
        guard case .wrongCurrent = gate else {
            return XCTFail("Wrong current code must block removal, got \(gate)")
        }
    }

    func testRemoveProceedsWithCorrectCurrentCode() {
        let gate = WatchPasscodeChangeFlow.removeGate(
            currentCode: "1234", verifyCurrent: verifier(current: "1234"))
        XCTAssertEqual(gate, .proceed)
    }

    // MARK: Set flow (D) — unchanged contract still holds

    func testSetFlowEnterRejectsShortCode() {
        guard case .invalidFormat = WatchPasscodeSetFlow.enterStep(firstCode: "12") else {
            return XCTFail("Short first code must be rejected")
        }
    }

    func testSetFlowConfirmMismatchRestarts() {
        guard case .mismatch = WatchPasscodeSetFlow.confirmStep(firstCode: "1234", confirmCode: "5678") else {
            return XCTFail("A mismatched confirm must restart")
        }
    }

    func testSetFlowConfirmMatchCommits() {
        guard case .commit(let code) = WatchPasscodeSetFlow.confirmStep(firstCode: "1234", confirmCode: "1234") else {
            return XCTFail("A matching confirm must commit")
        }
        XCTAssertEqual(code, "1234")
    }

    // MARK: Hash verify is the backbone of the gates

    func testHashVerifyMatchesOnlyCorrectCode() {
        guard let record = WatchHiddenPasscodeHash.makeRecord(for: "4321") else {
            return XCTFail("Record creation failed for a valid code")
        }
        XCTAssertTrue(WatchHiddenPasscodeHash.verify("4321", against: record))
        XCTAssertFalse(WatchHiddenPasscodeHash.verify("1234", against: record))
        XCTAssertFalse(WatchHiddenPasscodeHash.verify("99", against: record), "malformed never matches")
    }
}
