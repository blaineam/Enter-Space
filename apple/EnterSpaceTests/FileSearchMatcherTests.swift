import XCTest
@testable import EnterSpace

final class FileSearchMatcherTests: XCTestCase {

    private func m(_ q: String, _ level: WildcardLevel = .any, custom: String = "") -> FileSearchMatcher {
        FileSearchMatcher(query: q, level: level, customPattern: custom)
    }

    func testPlainQueryIsTheOldCaseInsensitiveContains() {
        XCTAssertTrue(m("report").matches("Q3 Report final.pdf"))
        XCTAssertFalse(m("report").matches("invoice.pdf"))
        XCTAssertFalse(m("report").usesWildcard)
    }

    func testAnyCharactersWildcard() {
        XCTAssertTrue(m("report_*_final").matches("report_Q3_final.pdf"))
        XCTAssertTrue(m("report_*_final").matches("report__final"))   // * can be empty
        XCTAssertFalse(m("report_*_final").matches("report_final"))
        XCTAssertTrue(m("report_*_final").usesWildcard)
    }

    func testLettersOnly() {
        XCTAssertTrue(m("IMG_*.jpg", .letters).matches("IMG_abc.jpg"))
        XCTAssertTrue(m("IMG_*.jpg", .letters).matches("img_ABC.JPG"))   // case-insensitive
        XCTAssertFalse(m("IMG_*.jpg", .letters).matches("IMG_0412.jpg"))
    }

    func testDigitsOnly() {
        XCTAssertTrue(m("IMG_*.jpg", .digits).matches("IMG_0412.jpg"))
        XCTAssertFalse(m("IMG_*.jpg", .digits).matches("IMG_old.jpg"))
        XCTAssertFalse(m("IMG_*.jpg", .digits).matches("IMG_04a2.jpg"))
    }

    func testLettersAndDigits() {
        XCTAssertTrue(m("v*.zip", .lettersAndDigits).matches("v2b.zip"))
        XCTAssertFalse(m("v*.zip", .lettersAndDigits).matches("v2-b.zip"))
    }

    func testLiteralTextIsEscapedNotTreatedAsRegex() {
        XCTAssertTrue(m("a.b*").matches("a.bcd"))
        XCTAssertFalse(m("a.b*").matches("axb"))       // the dot is literal
        XCTAssertTrue(m("(1)*").matches("(1) copy"))
    }

    func testCustomPatternStandsInForEachWildcard() {
        XCTAssertTrue(m("IMG_*.jpg", .custom, custom: "[0-9]{4}").matches("IMG_0412.jpg"))
        XCTAssertFalse(m("IMG_*.jpg", .custom, custom: "[0-9]{4}").matches("IMG_412.jpg"))
        XCTAssertTrue(m("*.png", .custom, custom: "cat|dog").matches("dog.png"))
        XCTAssertFalse(m("*.png", .custom, custom: "cat|dog").matches("cow.png"))
    }

    func testInvalidOrEmptyCustomPatternFallsBackInsteadOfHidingEverything() {
        let bad = m("IMG_*", .custom, custom: "[")
        XCTAssertFalse(bad.isCustomPatternValid)
        XCTAssertTrue(bad.matches("IMG_0412.jpg"))          // plain search for "IMG_"
        XCTAssertFalse(m("IMG_*", .custom, custom: "").isCustomPatternValid)
    }

    func testLeadingAndTrailingWildcardsAreHarmlessBecauseSearchIsUnanchored() {
        XCTAssertTrue(m("*draft*").matches("my draft v2.txt"))
        XCTAssertTrue(m("*").matches("anything"))
    }

    func testInvertedSelectionDropsHiddenAndFlipsShown() {
        let shown = ["a", "b", "c"]
        XCTAssertEqual(RemoteFilesLogic.inverted(selected: ["a", "z"], among: shown), ["b", "c"])
        XCTAssertEqual(RemoteFilesLogic.inverted(selected: [], among: shown), Set(shown))
        XCTAssertEqual(RemoteFilesLogic.inverted(selected: Set(shown), among: shown), [])
    }

    // MARK: - Per-wildcard settings

    func testEachWildcardHasItsOwnLevel() {
        // IMG_<numbers>_<letters>.jpg
        let q = FileSearchMatcher(query: "IMG_*_*.jpg", specs: [WildcardSpec(level: .digits), WildcardSpec(level: .letters)])
        XCTAssertTrue(q.matches("IMG_0412_abc.jpg"))
        XCTAssertFalse(q.matches("IMG_abc_0412.jpg"))
        XCTAssertFalse(q.matches("IMG_0412_123.jpg"))
    }

    func testWildcardsPastTheSpecsDefaultToAny() {
        let q = FileSearchMatcher(query: "a*b*c", specs: [WildcardSpec(level: .digits)])
        XCTAssertTrue(q.matches("a12b-anything-c"))
        XCTAssertFalse(q.matches("axb-anything-c"))
    }

    func testOnlyTheBadCustomWildcardIsReported() {
        let q = FileSearchMatcher(query: "*_*", specs: [WildcardSpec(), WildcardSpec(level: .custom, custom: "[")])
        XCTAssertEqual(q.invalidWildcardIndexes, [1])
        XCTAssertFalse(q.isCustomPatternValid)
        XCTAssertTrue(q.matches("x_y"))   // falls back to plain "x_y" text search
    }

    func testSpecsRoundTripAndDropTrailingDefaults() {
        let specs = [WildcardSpec(level: .digits), WildcardSpec(), WildcardSpec(level: .custom, custom: "a|b"), WildcardSpec()]
        let decoded = FileSearchWildcardSettings.decode(FileSearchWildcardSettings.encode(specs))
        XCTAssertEqual(decoded, Array(specs.prefix(3)))
        XCTAssertEqual(FileSearchWildcardSettings.decode("any"), [])   // the old single-level value
        XCTAssertEqual(FileSearchWildcardSettings.encode([WildcardSpec()]), "[]")
    }

    func testBarTokensNumberTheWildcardsInOrder() {
        let t = WildcardSearchBar.tokens(for: "IMG_*_*.jpg")
        XCTAssertEqual(t, [.text("IMG_", 0), .wildcard(0), .text("_", 2), .wildcard(1), .text(".jpg", 4)])
        XCTAssertEqual(WildcardSearchBar.tokens(for: "**"), [.wildcard(0), .wildcard(1)])
        XCTAssertEqual(WildcardSearchBar.tokens(for: "plain"), [.text("plain", 0)])
    }
}

/// The wildcard bar's `@AppStorage` and the search must use the SAME defaults store, or a chosen level
/// is silently ignored (it was: the bar wrote the app group, the search read `.standard`).
final class SearchSelectionTests: XCTestCase {
    private func file(_ path: String) -> RemoteFile {
        RemoteFile(path: path, name: (path as NSString).lastPathComponent, size: 1, mimeType: "text/plain",
                   modTime: "2025-01-01T12:00:00Z", isDir: false)
    }

    func testSelectedSearchResultsFromSubfoldersAreResolvedEvenThoughTheyAreNotInTheListing() {
        let listing = [file("top.txt")]
        let results = [file("sub/deep/a.pdf"), file("sub/b.pdf"), file("top.txt")]   // what the search shows
        let picked = RemoteFilesLogic.resolveSelection(selected: ["sub/deep/a.pdf", "top.txt"], shown: results, listing: listing)
        XCTAssertEqual(picked.map(\.path), ["sub/deep/a.pdf", "top.txt"], "the deep result must not be dropped, nor duplicated")
        XCTAssertTrue(RemoteFilesLogic.resolveSelection(selected: ["nope"], shown: results, listing: listing).isEmpty)
    }

    func testAnItemOnlyInTheListingIsStillResolved() {
        let picked = RemoteFilesLogic.resolveSelection(selected: ["only-listed.txt"], shown: [], listing: [file("only-listed.txt")])
        XCTAssertEqual(picked.map(\.path), ["only-listed.txt"])
    }
}

final class WildcardSettingsStoreTests: XCTestCase {
    func testASpecSavedThroughTheSettingsIsWhatTheSearchMatcherUses() throws {
        let suite = UserDefaults(suiteName: "es.wildcard.test.\(UUID().uuidString)")!
        let saved = FileSearchWildcardSettings.store
        FileSearchWildcardSettings.store = suite
        defer { FileSearchWildcardSettings.store = saved }

        FileSearchWildcardSettings.specs = [WildcardSpec(level: .custom, custom: "[oO]{1}")]
        // The bar's @AppStorage reads/writes this same key in the same store.
        XCTAssertNotNil(suite.string(forKey: FileSearchWildcardSettings.levelKey))

        let m = FileSearchWildcardSettings.matcher(for: "L*r")
        XCTAssertTrue(m.matches("B.Miller_LoR.pdf"))                 // L + o + r
        XCTAssertTrue(m.matches("Blaine_Miller_LOR.pdf"))
        XCTAssertFalse(m.matches("AutofillStrikeDatabase"))          // "any characters" would match this
        XCTAssertFalse(m.matches("ClientCertificates"))
        XCTAssertFalse(m.matches("Developer"))
    }
}

final class FileSearchMatcherHostileInputTests: XCTestCase {
    /// Whatever a user types as a custom pattern must never crash and must stay quick.
    func testHostileCustomPatternsNeverCrashOrHang() {
        let patterns = ["[", "(", ")", "\\", "\\1", "(?<n>a)", "(?<n>a)|(?<n>b)", "*", "+", "?", "{", "a{2,1}", "a{99999999}",
                        "(?i)", "(?", "[a-", "\\p{Foo}", "(?=a)", "(?<=a)b", "^", "$", ".", "", " ", "é", "(a+)+$", "(a|aa)+$", "(.*)*"]
        let names = ["a", "aaaaaaaaaaaaaaaaaaaaaaaa!", "IMG_0412.jpg", "é.txt", String(repeating: "a", count: 40) + "!"]
        for p in patterns {
            for q in ["*", "a*b", "**", "x*y*z", "*.jpg"] {
                let m = FileSearchMatcher(query: q, specs: [WildcardSpec(level: .custom, custom: p), WildcardSpec(level: .custom, custom: p)])
                let started = Date()
                for n in names { _ = m.matches(n) }
                XCTAssertLessThan(Date().timeIntervalSince(started), 3.0, "pattern \(p) on query \(q) is too slow")
            }
        }
    }
}

final class EditorAssistRegionTests: XCTestCase {
    func testMainlandChinaByStorefrontOrDeviceRegion() {
        XCTAssertTrue(EditorAssistRegion.isMainlandChina(storefront: "CHN", deviceRegion: "US"))
        XCTAssertTrue(EditorAssistRegion.isMainlandChina(storefront: "chn", deviceRegion: nil))
        XCTAssertTrue(EditorAssistRegion.isMainlandChina(storefront: "USA", deviceRegion: "CN"))
        XCTAssertTrue(EditorAssistRegion.isMainlandChina(storefront: nil, deviceRegion: "cn"))
    }

    func testOtherRegionsAreNotRestricted() {
        XCTAssertFalse(EditorAssistRegion.isMainlandChina(storefront: "USA", deviceRegion: "US"))
        XCTAssertFalse(EditorAssistRegion.isMainlandChina(storefront: nil, deviceRegion: nil))
        // Hong Kong, Macau and Taiwan are separate storefronts/regions.
        XCTAssertFalse(EditorAssistRegion.isMainlandChina(storefront: "HKG", deviceRegion: "HK"))
        XCTAssertFalse(EditorAssistRegion.isMainlandChina(storefront: "MAC", deviceRegion: "MO"))
        XCTAssertFalse(EditorAssistRegion.isMainlandChina(storefront: "TWN", deviceRegion: "TW"))
    }
}
