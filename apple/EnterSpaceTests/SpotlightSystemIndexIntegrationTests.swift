//
//  SpotlightSystemIndexIntegrationTests.swift
//  EnterSpaceTests
//
//  ON-DEVICE/SIM INTEGRATION: proves CSSearchableItems emitted by the
//  REAL crawl pipeline actually land in the SYSTEM Spotlight index and
//  can be queried back (CSSearchQuery). This is the check the
//  es.spotlight QA section was missing — unit tests against a mock index
//  can't catch "the items never reach the system index at all".
//
//  Hygiene: a uniquely named index client + domain is used and torn down
//  (deleteSearchableItems(withDomainIdentifiers:)), so nothing leaks into
//  the host's real "enter-space-files" index. Skips cleanly where system
//  indexing is unavailable.
//

import XCTest
import CoreSpotlight
@testable import EnterSpace

final class SpotlightSystemIndexIntegrationTests: XCTestCase {

    private var tempDir: URL!

    // Private settings store — see SpotlightSettingsIsolation. Without it a
    // parallel test process flipping the master toggle made this crawl emit
    // nothing, and the system-index query below found an empty result set.
    private var settings: SpotlightSettingsIsolation!

    override func setUpWithError() throws {
        try super.setUpWithError()
        settings = SpotlightSettingsIsolation()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotlightSystemTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        settings.tearDown()
        settings = nil
        try super.tearDownWithError()
    }

    func testCrawledItemsReachTheSystemIndexAndAreQueryable() async throws {
        do {
            try await crawledItemsReachTheSystemIndex()
        } catch let e as NSError where e.domain == CSIndexErrorDomain && e.code == -1000 {
            // The QA guest runs with Spotlight indexing switched off: CSIndexErrorDomain -1000.
            throw XCTSkip("System Spotlight index unavailable here (\(e.domain) \(e.code))")
        }
    }

    private func crawledItemsReachTheSystemIndex() async throws {
        try XCTSkipUnless(
            CSSearchableIndex.isIndexingAvailable(),
            "System Spotlight indexing unavailable on this destination"
        )
        SpotlightSettings.namesOnly = false

        // Unique token in both the file NAME and its CONTENT.
        let token = "esq" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let fileName = "probe-\(token).md"
        try "System index probe body \(token) end.".write(
            to: tempDir.appendingPathComponent(fileName), atomically: true, encoding: .utf8)

        // REAL CSSearchableIndex client (uniquely named), real crawl path.
        let indexName = "es-int-test-\(UUID().uuidString.prefix(8))"
        let catalogDir = tempDir.appendingPathComponent("catalog", isDirectory: true)
        let manager = SpotlightIndexManager(indexName: indexName, catalogDirectory: catalogDir)
        let sourceName = "IntTest-\(token)"
        let source = SpotlightSource(
            name: sourceName, displayName: sourceName,
            type: "alias", localPath: tempDir.path
        )
        defer {
            // Tear the probe items back out of the system index.
            manager.index.deleteSearchableItems(
                withDomainIdentifiers: [SpotlightIndexManager.domainIdentifier(for: sourceName)],
                completionHandler: nil
            )
        }

        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        // Query the SYSTEM index back. Indexing is asynchronous on the
        // system side — poll briefly (bounded) before failing.
        var foundIDs: [String] = []
        for _ in 0..<20 {
            foundIDs = await Self.queryIdentifiers(matching: token)
            if !foundIDs.isEmpty { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }

        let expectedID = SpotlightIndexManager.identifier(remote: sourceName, path: fileName)
        XCTAssertTrue(
            foundIDs.contains(expectedID),
            "Crawled item must be findable in the REAL system Spotlight index (got: \(foundIDs))"
        )
    }

    /// CSSearchQuery for items whose display name or content carries the
    /// token. Only returns items owned by this app — exactly the contract
    /// the QA item cares about.
    private static func queryIdentifiers(matching token: String) async -> [String] {
        let queryContext = CSSearchQueryContext()
        queryContext.fetchAttributes = ["displayName"]
        let queryString = "displayName == \"*\(token)*\"cd || textContent == \"*\(token)*\"cd"
        let query = CSSearchQuery(queryString: queryString, queryContext: queryContext)
        var ids: [String] = []
        do {
            for try await result in query.results {
                ids.append(result.item.uniqueIdentifier)
            }
        } catch {
            // Treat query errors as "not found yet" — the caller polls.
        }
        return ids
    }
}
