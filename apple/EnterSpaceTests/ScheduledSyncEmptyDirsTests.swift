import XCTest
@testable import EnterSpace

final class ScheduledSyncEmptyDirsTests: XCTestCase {

    private func makeSync(createEmptyDirs: Bool) -> ScheduledSync {
        ScheduledSync(
            name: "t", sourcePath: "/a", sourceRemote: nil,
            destinationPath: "/b", destinationRemote: nil,
            syncType: .copy, triggers: [], createEmptyDirs: createEmptyDirs
        )
    }

    func testCreateEmptyDirsRoundTrips() throws {
        let data = try JSONEncoder().encode(makeSync(createEmptyDirs: true))
        let back = try JSONDecoder().decode(ScheduledSync.self, from: data)
        XCTAssertTrue(back.createEmptyDirs)
    }

    func testLegacyRecordDefaultsToOff() throws {
        let data = try JSONEncoder().encode(makeSync(createEmptyDirs: true))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "createEmptyDirs")
        let legacy = try JSONSerialization.data(withJSONObject: json)
        let back = try JSONDecoder().decode(ScheduledSync.self, from: legacy)
        XCTAssertFalse(back.createEmptyDirs)
    }
}
