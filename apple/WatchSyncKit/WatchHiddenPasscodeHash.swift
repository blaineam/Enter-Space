//
//  WatchHiddenPasscodeHash.swift
//  WatchSyncKit
//
//  Pure, target-agnostic derivation + verification for the watch's custom
//  hidden-content passcode. Compiled into both the phone and watch targets
//  (and reachable from EnterSpaceTests), so the salted-hash logic can be
//  unit-tested without a watchOS test host. The watch's Keychain-backed
//  WatchHiddenPasscodeStore delegates its crypto here and only owns the
//  at-rest storage.
//
//  AT REST we never keep the passcode — only (salt, iterated-SHA256 hash).
//  A dump of the stored record yields nothing without brute-forcing the
//  short numeric code, and the work factor (`iterations`) is the cost
//  standing in the way of that.
//

import Foundation
import CryptoKit
import Security

public enum WatchHiddenPasscodeHash {

    /// Acceptable code length range (4–6 digits).
    public static let minDigits = 4
    public static let maxDigits = 6

    /// SHA-256 iterations applied during derivation. The numeric code has
    /// low entropy, so the cost factor is the protection against a dump.
    /// Tuned to stay well under ~100 ms on watch hardware (set/verify run
    /// it once) while still imposing a meaningful per-guess cost on an
    /// offline brute-force of a dumped (salt, hash) record.
    public static let iterations = 50_000

    /// One stored credential: random salt + the derived hash. Persisted as
    /// JSON in the watch Keychain by WatchHiddenPasscodeStore.
    public struct Record: Codable, Equatable, Sendable {
        public let salt: Data
        public let hash: Data
        public init(salt: Data, hash: Data) {
            self.salt = salt
            self.hash = hash
        }
    }

    /// True when `code` is 4–6 ASCII digits.
    public static func isValidFormat(_ code: String) -> Bool {
        guard code.count >= minDigits, code.count <= maxDigits else { return false }
        return code.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Build a fresh record for `code` with a new random salt. Returns nil
    /// for an invalidly-formatted code.
    public static func makeRecord(for code: String) -> Record? {
        guard isValidFormat(code) else { return nil }
        let salt = randomSalt()
        return Record(salt: salt, hash: derive(code: code, salt: salt))
    }

    /// True when `code` matches `record` (constant-time compare). A
    /// malformed `code` never matches.
    public static func verify(_ code: String, against record: Record) -> Bool {
        guard isValidFormat(code) else { return false }
        let candidate = derive(code: code, salt: record.salt)
        return constantTimeEqual(candidate, record.hash)
    }

    // MARK: - Internals

    public static func randomSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        }
        return Data(bytes)
    }

    /// Iterated SHA-256 over salt || code (then salt || digest each round).
    /// Pure CryptoKit so it builds on watchOS without CommonCrypto PBKDF2.
    public static func derive(code: String, salt: Data) -> Data {
        var material = salt
        material.append(Data(code.utf8))
        var digest = Data(SHA256.hash(data: material))
        for _ in 1..<iterations {
            var round = salt
            round.append(digest)
            digest = Data(SHA256.hash(data: round))
        }
        return digest
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

// MARK: - Set-passcode flow (pure, testable)

/// The enter → confirm → save decision for the SET-passcode pad (PRIORITY 2).
/// Keeping it pure means the "wrong confirm shows an error, matching confirm
/// saves" contract is unit-testable without a watchOS SwiftUI host. The view
/// owns only the captured strings + the phase; this decides the next step.
public enum WatchPasscodeSetFlow {

    /// What the pad should do after the user taps the action button.
    public enum Step: Equatable, Sendable {
        /// First entry is malformed — show `message`, stay in the ENTER phase.
        case invalidFormat(message: String)
        /// First entry accepted — advance to CONFIRM (re-entry).
        case advanceToConfirm
        /// Confirm didn't match the first entry — show `message`, RESTART at
        /// ENTER (both captured codes cleared).
        case mismatch(message: String)
        /// Confirm matched — COMMIT `code` to the store.
        case commit(code: String)
    }

    /// Decide the next step for the ENTER phase given the first code.
    public static func enterStep(firstCode: String) -> Step {
        guard WatchHiddenPasscodeHash.isValidFormat(firstCode) else {
            return .invalidFormat(
                message: "Use \(WatchHiddenPasscodeHash.minDigits)–\(WatchHiddenPasscodeHash.maxDigits) digits.")
        }
        return .advanceToConfirm
    }

    /// Decide the next step for the CONFIRM phase given the re-entered code and
    /// the code captured in the ENTER phase.
    public static func confirmStep(firstCode: String, confirmCode: String) -> Step {
        guard confirmCode == firstCode else {
            return .mismatch(message: "Passcodes don't match. Try again.")
        }
        return .commit(code: confirmCode)
    }
}

// MARK: - Change / remove flow (pure, testable)

/// PURE policy for the security-sensitive CHANGE and REMOVE flows (C2): both
/// REQUIRE proving knowledge of the CURRENT passcode before they take effect.
/// The decision is modelled here against an injected `verifyCurrent` closure so
/// the "wrong current code blocks the change/remove" contract is unit-testable
/// without the Keychain. The watch store performs the actual write/delete only
/// for a `.proceed` outcome.
public enum WatchPasscodeChangeFlow {

    /// Outcome of the current-code gate that fronts both change and remove.
    public enum Gate: Equatable, Sendable {
        /// Current code verified — the caller may write the new code / delete.
        case proceed
        /// Current code was wrong — do nothing, show `message`.
        case wrongCurrent(message: String)
        /// New code is malformed (change only) — do nothing, show `message`.
        case invalidNew(message: String)
    }

    private static func lengthHint() -> String {
        "Use \(WatchHiddenPasscodeHash.minDigits)–\(WatchHiddenPasscodeHash.maxDigits) digits."
    }

    /// CHANGE gate: the current code must verify AND the new code must be
    /// well-formed before the change proceeds (C2).
    public static func changeGate(
        currentCode: String,
        newCode: String,
        verifyCurrent: (String) -> Bool
    ) -> Gate {
        guard verifyCurrent(currentCode) else {
            return .wrongCurrent(message: "Incorrect current passcode.")
        }
        guard WatchHiddenPasscodeHash.isValidFormat(newCode) else {
            return .invalidNew(message: lengthHint())
        }
        return .proceed
    }

    /// REMOVE gate: the current code must verify before removal proceeds (C2).
    public static func removeGate(
        currentCode: String,
        verifyCurrent: (String) -> Bool
    ) -> Gate {
        verifyCurrent(currentCode)
            ? .proceed
            : .wrongCurrent(message: "Incorrect current passcode.")
    }
}
