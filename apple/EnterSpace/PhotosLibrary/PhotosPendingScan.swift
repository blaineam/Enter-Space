//
//  PhotosPendingScan.swift
//  Enter Space
//
//  Durable "a sync just wrote here" hints for the photos index.
//
//  WHY THIS EXISTS: `PhotosLibraryCoordinator` is a `@StateObject` owned by
//  `PhotosLibraryHostView`, so it does not exist while the Photos window is
//  closed — which is exactly when most background/scheduled syncs run. An
//  in-memory observer would miss every one of them. These hints live in
//  app-group defaults so a sync that lands with the window shut (or across an
//  app restart) still gets its source rescanned at next open.
//
//  A hint is only ever a HINT: dropping one costs a delayed rescan, never
//  correctness. The on-open staleness cooldown is the backstop.
//

import Foundation

enum PhotosPendingScan {

    /// One recorded write. `remote == nil` means a local destination — kept
    /// rather than dropped at record time so the matching rule lives in exactly
    /// one place (`PhotosPathMatch.overlaps`).
    struct Hint: Codable, Equatable {
        var remote: String?
        var path: String
    }

    private static let key = "photosPendingScanHints"
    /// Bound the list. Hints dedupe, but a pathological sync schedule shouldn't
    /// be able to grow an unbounded blob in app-group defaults.
    private static let maxHints = 64

    /// Record a write. Deduped — N syncs into the same folder are one hint.
    static func record(remote: String?, path: String) {
        var hints = load()
        let hint = Hint(remote: remote, path: PhotosPathMatch.normalizedPath(path))
        guard !hints.contains(hint) else { return }
        hints.append(hint)
        if hints.count > maxHints { hints.removeFirst(hints.count - maxHints) }
        save(hints)
    }

    /// Read and clear. Called by the coordinator on load; clearing here is what
    /// makes the window-open and window-closed arms idempotent when both fire.
    static func drain() -> [Hint] {
        let hints = load()
        guard !hints.isEmpty else { return [] }
        save([])
        return hints
    }

    private static func load() -> [Hint] {
        guard let data = SharedData.defaultsGroup?.data(forKey: key),
              let hints = try? JSONDecoder().decode([Hint].self, from: data) else { return [] }
        return hints
    }

    private static func save(_ hints: [Hint]) {
        guard let data = try? JSONEncoder().encode(hints) else { return }
        SharedData.defaultsGroup?.set(data, forKey: key)
    }
}
