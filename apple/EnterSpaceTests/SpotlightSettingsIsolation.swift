//
//  SpotlightSettingsIsolation.swift
//  EnterSpaceTests
//
//  Per-test isolation for SpotlightSettings.
//
//  The EnterSpaceTests target is `parallelizable = "YES"`, so XCTest fans
//  the test CLASSES out across several EnterSpace.app host PROCESSES that
//  run at the same time. Those processes all share one backing store: the
//  App Group UserDefaults suite. SpotlightPrivacyGateTests writes
//  `indexingEnabled` (false in testMasterToggleOffBlocksEverything, true in
//  its setUp); SpotlightIndexingTests reads it through
//  SpotlightIndexPolicy.shouldIndexSource on every crawl. When the two
//  classes landed in different processes at the same moment, the reader's
//  crawls returned early and emitted zero items — the whole
//  "a different test fails every run" flake.
//
//  Snapshot-and-restore in setUp/tearDown cannot fix a cross-process race:
//  the restore lands in the wrong process's store, and UserDefaults caches
//  per process, so the stale value can be served for whole seconds after.
//  The fix is to stop sharing the store at all — each test case gets its
//  own private suite, so nothing another process does can be observed.
//
//  Bonus: the suite starts EMPTY, which is exactly the shipped default
//  state (indexing on, names-only off, no disabled or opted-in sources),
//  and running the tests no longer mutates the developer's real
//  preferences — nor leaves them wrong when a test crashes mid-run.
//

import Foundation
@testable import EnterSpace

/// Points `SpotlightSettings` at a private UserDefaults suite for the
/// lifetime of one test case. Create in `setUpWithError`, call
/// `tearDown()` in `tearDownWithError`.
final class SpotlightSettingsIsolation {

    private let suiteName: String

    init() {
        suiteName = "com.blainemiller.ReSpace.spotlight-tests.\(UUID().uuidString)"
        // Force-unwrap is safe: the name is neither a global domain nor the
        // host's own bundle identifier, the two cases that return nil.
        SpotlightSettings.defaults = UserDefaults(suiteName: suiteName)!
    }

    /// Restore the production store and drop the private suite from disk.
    func tearDown() {
        let suite = SpotlightSettings.defaults
        SpotlightSettings.defaults = .appGroup
        suite.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeSuite(named: suiteName)
    }
}
