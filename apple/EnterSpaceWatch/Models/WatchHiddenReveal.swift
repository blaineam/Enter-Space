//
//  WatchHiddenReveal.swift
//  EnterSpaceWatch
//
//  Session-only reveal state for hidden (hidden-remote-sourced) media on
//  the watch. Mirrors the Apple-TV's TIME-LIMITED unlock, but here the
//  reveal lives ONLY in memory for the current foreground session:
//    - set true after a correct custom passcode,
//    - reset to false when the app leaves the foreground (background /
//      inactive) and on every relaunch (a fresh process starts hidden).
//  Nothing about the reveal is persisted, so a relaunched or backgrounded
//  watch app re-hides the items with no further action.
//

import Foundation
import Combine

@MainActor
final class WatchHiddenReveal: ObservableObject {

    static let shared = WatchHiddenReveal()

    /// Pure value modelling the reveal/lock/conceal transitions (tested in
    /// WatchSyncKit). The published `isRevealed` mirrors it for the UI.
    private var state = WatchRevealState()

    /// True only while the current foreground session is revealed. Drives
    /// whether the library shows `hidden == true` entries.
    @Published private(set) var isRevealed = false

    private init() {}

    /// Called from the passcode pad after `WatchHiddenPasscodeStore.verify`
    /// returns `.ok`.
    func reveal() { state.reveal(); isRevealed = state.isRevealed }

    /// Explicit user LOCK — re-conceal hidden items on demand while still in
    /// the foreground (the Storage-screen Lock control, PRIORITY 2).
    func lock() { state.lock(); isRevealed = state.isRevealed }

    /// Re-hide. Invoked when the scene leaves `.active` and on relaunch.
    func conceal() { state.conceal(); isRevealed = state.isRevealed }
}
