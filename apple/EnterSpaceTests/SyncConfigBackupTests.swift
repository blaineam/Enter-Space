//
//  SyncConfigBackupTests.swift
//  EnterSpaceTests
//
//  Sync configuration export/import. The file format is what lets a user
//  move every scheduled sync to a new device, so a round trip must preserve
//  each sync (id, endpoints, type, triggers) and a corrupt or foreign file
//  must be rejected BEFORE anything touches the live sync list.
//
//  Only the codec and the reject path are exercised: importing valid data
//  mutates ScheduledSyncManager.shared, whose store is the app group shared
//  with an installed Enter Space.
//

import XCTest
@testable import EnterSpace

final class SyncConfigBackupTests: XCTestCase {

    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func testBackupFileRoundTripsEverySync() throws {
        let a = PhotosBackupTemplate.make(destinationRemote: "vault", destinationPath: "Backup/Photos")
        var b = PhotosBackupTemplate.make(destinationRemote: "nas", destinationPath: "Photos", name: "Second")
        b.isEnabled = false
        let backup = SyncConfigBackupData(version: 1, exportDate: Date(timeIntervalSince1970: 1_700_000_000),
                                          deviceId: "dev-1", deviceName: "Mac", syncs: [a, b])

        let data = try encoder().encode(backup)
        let back = try decoder().decode(SyncConfigBackupData.self, from: data)

        XCTAssertEqual(back.version, 1)
        XCTAssertEqual(back.deviceName, "Mac")
        XCTAssertEqual(back.exportDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(back.syncs.map(\.id), [a.id, b.id])
        XCTAssertEqual(back.syncs.map(\.name), ["Photos — vault", "Second"])
        XCTAssertEqual(back.syncs[0].destinationRemote, "vault")
        XCTAssertEqual(back.syncs[0].syncType, .photosBackup)
        XCTAssertEqual(back.syncs[1].isEnabled, false)
        XCTAssertEqual(back.syncs[0].triggers.count, a.triggers.count)
    }

    func testDecodesFileWithoutOptionalDeviceFields() throws {
        let sync = PhotosBackupTemplate.make(destinationRemote: nil, destinationPath: "/p")
        var json = try JSONSerialization.jsonObject(with: encoder().encode(
            SyncConfigBackupData(version: 1, exportDate: Date(), syncs: [sync]))) as! [String: Any]
        json.removeValue(forKey: "deviceId")
        json.removeValue(forKey: "deviceName")
        let back = try decoder().decode(SyncConfigBackupData.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(back.deviceId)
        XCTAssertEqual(back.syncs.count, 1)
    }

    @MainActor
    func testCorruptOrForeignFilesAreRejectedBeforeImport() {
        for bad in ["", "{", "[]", #"{"version":1}"#, #"{"version":1,"exportDate":"nope","syncs":[]}"#,
                    #"{"syncs":[{"name":"x"}],"version":1,"exportDate":"2026-01-01T00:00:00Z"}"#] {
            XCTAssertThrowsError(try SyncConfigBackup.shared.importSyncs(from: Data(bad.utf8)), bad)
        }
    }

    func testImportResultSummary() {
        let r = SyncConfigBackup.ImportResult(totalInBackup: 5, imported: 2, skipped: 3, replaced: 0,
                                              backupDate: Date(), sourceDeviceId: nil, sourceDeviceName: nil)
        XCTAssertEqual(r.summary, "2 imported, 3 skipped")
        let none = SyncConfigBackup.ImportResult(totalInBackup: 0, imported: 0, skipped: 0, replaced: 0,
                                                 backupDate: Date(), sourceDeviceId: nil, sourceDeviceName: nil)
        XCTAssertEqual(none.summary, "")
    }
}
