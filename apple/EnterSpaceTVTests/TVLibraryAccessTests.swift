//
//  TVLibraryAccessTests.swift
//  EnterSpaceTVTests
//
//  Which libraries an Apple TV shows: the Shown / Locked / Hidden rules,
//  their stored form, and the TV-side gate (driven with injected readers,
//  so nothing here touches iCloud).
//

import Testing
@testable import EnterSpaceTV

@MainActor
struct TVLibraryAccessTests {
    private typealias A = TVLibraryAccess

    @Test func aLockedLibraryOpensOnlyWhileTheTVIsUnlocked() {
        #expect(A.presentation(mode: .shown, deviceUnlocked: false) == .open)
        #expect(A.presentation(mode: .shown, deviceUnlocked: true) == .open)
        #expect(A.presentation(mode: .locked, deviceUnlocked: false) == .locked)
        #expect(A.presentation(mode: .locked, deviceUnlocked: true) == .open)
        #expect(A.presentation(mode: .hidden, deviceUnlocked: false) == .absent)
        #expect(A.presentation(mode: .hidden, deviceUnlocked: true) == .absent,
                "unlocking the TV does not bring back a hidden library")
    }

    @Test func onlyOpeningALibraryUpNeedsTheOwner() {
        #expect(A.changeNeedsOwnerAuthentication(from: .hidden, to: .shown))
        #expect(A.changeNeedsOwnerAuthentication(from: .locked, to: .shown))
        #expect(A.changeNeedsOwnerAuthentication(from: .hidden, to: .locked))
        #expect(!A.changeNeedsOwnerAuthentication(from: .shown, to: .locked))
        #expect(!A.changeNeedsOwnerAuthentication(from: .shown, to: .hidden))
        #expect(!A.changeNeedsOwnerAuthentication(from: .locked, to: .hidden))
        #expect(!A.changeNeedsOwnerAuthentication(from: .locked, to: .locked))
    }

    @Test func everyLibraryStartsShownAndStoredModesRoundTrip() {
        let fresh = A.decode(nil)
        #expect(fresh.count == A.Library.allCases.count)
        #expect(fresh.values.allSatisfy { $0 == .shown })

        let stored = A.encode([.theater: .locked, .photos: .hidden, .music: .shown])
        #expect(stored == ["theater": "locked", "photos": "hidden"], "Shown is the default and is not stored")
        #expect(A.decode(stored) == [.theater: .locked, .photos: .hidden, .music: .shown])
        #expect(A.decode(["photos": "nonsense", "unknown": "hidden"])[.photos] == .shown,
                "an unreadable value falls back to Shown")
        #expect(A.storageKey(for: "TV-1") != A.storageKey(for: "TV-2"), "each Apple TV has its own settings")
    }

    @Test func theGateFollowsModesAndTheUnlock() {
        var modes: [A.Library: A.Mode] = [.theater: .shown, .photos: .locked, .music: .hidden]
        var unlocked = false
        let gate = TVLibraryGate(readModes: { modes }, readUnlocked: { unlocked }, observe: false)

        #expect(gate.isOpen(.theater))
        #expect(gate.presentation(.photos) == .locked && !gate.isOpen(.photos))
        #expect(gate.presentation(.music) == .absent)

        unlocked = true
        gate.refresh()
        #expect(gate.isOpen(.photos), "unlocking the TV opens a locked library")
        #expect(gate.presentation(.music) == .absent)

        modes[.theater] = .hidden
        unlocked = false
        gate.refresh()
        #expect(gate.presentation(.theater) == .absent)
        #expect(gate.presentation(.photos) == .locked, "the unlock running out closes it again")
    }

    @Test func theTVCannotChangeItsOwnSettingsWhileLocked() {
        let gate = TVLibraryGate(readModes: { [.photos: .locked] }, readUnlocked: { false }, observe: false)
        #expect(gate.setMode(.shown, for: .photos) == false)
        #expect(gate.mode(.photos) == .locked)
        #expect(gate.mode(.theater) == .shown, "a library with no stored mode is Shown")
    }

    @Test func settingsOfferOnlyLibrariesThatHaveATab() {
        #expect(Set(A.librariesOnAppleTV) == [.theater, .photos, .music])
        #expect(Set(A.Library.allCases.map(\.title)).count == A.Library.allCases.count)
        #expect(Set(A.Mode.allCases.map(\.title)).count == A.Mode.allCases.count)
    }
}
