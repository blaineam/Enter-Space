//
//  WatchFavoritesTests.swift
//  EnterSpaceTests
//
//  Pure tests for favoriting INDIVIDUAL items on the watch (Group E):
//    - a watch-local favorite makes an item favorite,
//    - a phone-tagged favorite is favorite regardless of the local set,
//    - toggling adds then removes,
//    - the Favorites filter includes BOTH phone and watch favorites.
//

import XCTest
@testable import EnterSpace

final class WatchFavoritesTests: XCTestCase {

    private func entry(_ id: String, phoneFavorite: Bool = false) -> WatchManifestEntry {
        WatchManifestEntry(
            id: id, remote: "r", path: "F/\(id)", name: id, folder: "F",
            kind: .photo, version: "1", isFavorite: phoneFavorite)
    }

    func testWatchLocalFavoriteMakesItemFavorite() {
        XCTAssertTrue(WatchFavorites.isFavorite(entry: entry("a"), watchFavoriteIDs: ["a"]))
        XCTAssertFalse(WatchFavorites.isFavorite(entry: entry("a"), watchFavoriteIDs: ["b"]))
    }

    func testPhoneFavoriteIsFavoriteRegardlessOfLocalSet() {
        XCTAssertTrue(WatchFavorites.isFavorite(entry: entry("a", phoneFavorite: true), watchFavoriteIDs: []))
    }

    func testToggleAddsThenRemoves() {
        var ids: Set<String> = []
        ids = WatchFavorites.toggled(ids, id: "a")
        XCTAssertEqual(ids, ["a"])
        ids = WatchFavorites.toggled(ids, id: "a")
        XCTAssertTrue(ids.isEmpty)
    }

    func testFilterIncludesPhoneAndWatchFavorites() {
        let entries = [
            entry("phone", phoneFavorite: true),
            entry("watch"),
            entry("none"),
        ]
        let favorites = WatchFavorites.filter(entries, watchFavoriteIDs: ["watch"])
        XCTAssertEqual(Set(favorites.map(\.id)), ["phone", "watch"])
    }
}
