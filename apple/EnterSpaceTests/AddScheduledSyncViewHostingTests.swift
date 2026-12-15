//
//  AddScheduledSyncViewHostingTests.swift
//  EnterSpaceTests
//
//  The scheduled-sync editor (AddScheduledSyncView) and its trigger picker
//  hosted with: a blank "new" form, and an "edit" form seeded from syncs of
//  every type and shape (local / remote / external drive sources, filters,
//  age and size limits, versions folder, delete guard, bisync backup dirs,
//  Photos options, single-file source, every trigger, advanced tuning).
//  Forms are tall so list-backed platforms materialise every section.
//  Nothing is saved: the shared manager is only ever read.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class AddScheduledSyncViewHostingTests: SyncUIHostingCase {

    private typealias S = SyncUIHostingCase
    private let formSize = CGSize(width: 760, height: 6_000)

    private func render<V: View>(_ view: V, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let h = hosted(view.environmentObject(rcloneManager), size: formSize)
        h.layout()      // second pass: lets `.onAppear` state (the edit seed) re-render
        XCTAssertGreaterThan(h.fittingSize.height, 0, message, file: file, line: line)
        h.tearDown()
    }

    private func edit(_ sync: ScheduledSync, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        render(AddScheduledSyncView(editingSync: sync), message, file: file, line: line)
    }

    // MARK: - New

    func testBlankFormRenders() {
        render(AddScheduledSyncView(editingSync: nil), "new")
    }

    // MARK: - Edit, per sync type

    func testEditFormForEverySyncTypeAndLocationKind() {
        for type in ScheduledSync.SyncType.allCases {
            let locations: [(String?, String, String?, String)] = [
                (nil, "/Users/qa/Documents", "s3main", "backups/docs"),
                ("pcloud", "photos", "s3main", "backups/photos"),
                (nil, "/Users/qa/Documents", nil, "/Users/qa/Backup"),
                (nil, "/Volumes/Ark/Source", nil, "/Volumes/Ark/Dest"),
                ("gone-remote", "x", "also-gone", "y"),
            ]
            for (sRemote, source, dRemote, dest) in locations {
                let sync = S.sync("Edit \(type.rawValue)", type: type, sourceRemote: sRemote, source: source,
                                  destinationRemote: dRemote, destination: dest)
                edit(sync, "\(type) \(sRemote ?? "local") -> \(dRemote ?? "local")")
            }
        }
    }

    func testEditFormWithVersionsFolderAndDeleteGuardVariants() {
        var base = S.sync("Versions")
        base.backupDirEnabled = true
        base.backupDirPath = "previous-versions"
        base.backupDirUseDateSuffix = true
        base.backupDirSizeLimit = "10G"
        base.backupDirRetentionDays = 30
        for fraction in [0.10, 0.25, 0.5, 0.33] {
            var s = base
            s.deleteGuardPolicy = BackupDeleteGuardPolicy.default
            s.deleteGuardPolicy.maxDeleteFraction = fraction
            edit(s, "guard \(fraction)")
        }
        var noGuard = base
        noGuard.deleteGuardPolicy.maxDeleteFraction = 1.0
        noGuard.deleteGuardPolicy.abortOnEmptySource = false
        edit(noGuard, "guard off")
        for format in ["yyyy-MM-dd_HH-mm-ss", "yyyyMMdd", "custom-HH"] {
            var s = base
            s.backupDirDateFormat = format
            s.backupDirUseDateSuffix = format != "yyyyMMdd"
            edit(s, "format \(format)")
        }
        var inside = base
        inside.backupDirPath = "backups/docs/.versions"   // inside the destination: invalid, still renders
        edit(inside, "versions inside destination")
    }

    func testEditFormWithFiltersLimitsAndFlags() {
        var s = S.sync("Filters")
        s.filters = [SyncFilter(type: .include, pattern: "Documents/**"), SyncFilter(type: .exclude, pattern: "*.tmp")]
        s.defaultFilterAction = .excludeAll
        s.maxAge = "30d"; s.minAge = "1h"; s.maxSize = "1G"; s.minSize = "1K"
        s.applyDefaultExcludes = false
        s.skipSparseFiles = false
        s.autoVerifyRestores = true
        s.useFastList = true; s.deleteExcluded = true; s.useSizeOnly = true; s.ignoreChecksum = true
        s.modifyWindow = ""; s.tpsLimit = 8; s.lowLevelRetries = 3; s.rateLimitAbortStrikes = 5
        s.oneFileSystem = true; s.linksMode = .follow; s.honorExcludeFromBackupAttr = true
        s.followExternalSymlinks = true; s.evictMaterializedICloudFiles = true
        edit(s, "all flags on")
        for mode in ScheduledSync.LinksMode.allCases {
            var m = s; m.linksMode = mode
            edit(m, "links \(mode)")
        }
        for verify in [nil, true, false] as [Bool?] {
            var m = S.sync("Verify"); m.autoVerifyRestores = verify
            edit(m, "verify \(String(describing: verify))")
        }
        var invalid = s
        invalid.maxAge = "soon"; invalid.maxSize = "lots"
        edit(invalid, "invalid limits")
    }

    func testEditFormForBisyncPhotosAndSingleFile() {
        var bi = S.sync("Bi", type: .bisync, sourceRemote: "pcloud", source: "docs")
        bi.bisyncMaxDelete = 50; bi.bisyncCheckSync = false; bi.bisyncResilient = true
        bi.bisyncBackupDir1Enabled = true; bi.bisyncBackupDir1Path = "bk1"
        bi.bisyncBackupDir2Enabled = true; bi.bisyncBackupDir2Path = "bk2"
        for resolve in ScheduledSync.BiSyncConflictResolve.allCases {
            var b = bi; b.bisyncConflictResolve = resolve
            edit(b, "bisync \(resolve)")
        }

        var photos = S.sync("Photos", type: .photosBackup, source: "")
        photos.photosIncludePhotos = false; photos.photosIncludeVideos = true
        photos.photosBackupOriginals = false; photos.photosBackupEdited = false
        photos.photosExportMetadata = false; photos.photosSkipSizeCheck = true; photos.photosSyncDeletions = true
        edit(photos, "photos all off")
        edit(S.sync("Photos default", type: .photosBackup, source: "", destinationRemote: nil, destination: "/Volumes/Ark/Photos"), "photos local")

        var single = S.sync("One file", type: .copy, source: "/Users/qa/report.pdf")
        single.sourceIsFile = true
        single.singleFileDestinationName = "report-2026.pdf"
        edit(single, "single file named")
        single.singleFileDestinationName = nil
        edit(single, "single file unnamed")
        var remoteSingle = S.sync("Remote file", type: .copy, sourceRemote: "pcloud", source: "docs/report.pdf")
        remoteSingle.sourceIsFile = true
        edit(remoteSingle, "single remote file")
    }

    func testEditFormForEveryTriggerKind() {
        let triggerSets: [[SyncTrigger]] = [
            [], [.manual], [.appIntent], [.volumeMount], [.fileChange],
            [.timeInterval(hours: 0, minutes: 30, name: "Half hour")],
            [.timeInterval(hours: 24, minutes: 0, name: "Daily"), .manual, .fileChange, .volumeMount],
        ]
        for triggers in triggerSets {
            var s = S.sync("Triggers", triggers: triggers)
            s.fileChangeDebounceSeconds = 600
            edit(s, "\(triggers)")
        }
        var slow = S.sync("Debounce", triggers: [.fileChange])
        for seconds in [5.0, 90, 3_600, 86_400] {
            slow.fileChangeDebounceSeconds = seconds
            edit(slow, "debounce \(seconds)")
        }
    }

    func testEditFormForADuplicateNotYetInTheManager() {
        // An editing sync the manager does not list takes the "add" branch on save; rendering is the same.
        ScheduledSyncManager.shared.scheduledSyncs = [S.sync("Other")]
        edit(S.sync("Not listed"), "not in manager")
        let listed = S.sync("Listed")
        ScheduledSyncManager.shared.scheduledSyncs = [listed]
        edit(listed, "in manager")
    }

    // MARK: - Trigger picker

    private func picker(_ triggers: [SyncTrigger], type: ScheduledSync.SyncType = .sync, sourceRemote: String? = nil,
                        editing: Int? = nil, debounce: String = "5m") {
        var bound = triggers
        var bounceBound = debounce
        let view = TriggerPickerView(
            triggers: Binding(get: { bound }, set: { bound = $0 }),
            syncType: type, sourceRemote: sourceRemote,
            fileChangeDebounce: Binding(get: { bounceBound }, set: { bounceBound = $0 }),
            editingIndex: editing)
        let h = hosted(view, size: CGSize(width: 600, height: 700))
        h.layout()
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    func testTriggerPickerRendersNewAndEveryEditedTrigger() {
        picker([])
        let existing: [SyncTrigger] = [
            .timeInterval(hours: 0, minutes: 45, name: "i"), .timeInterval(hours: 1, minutes: 0, name: "i"),
            .timeInterval(hours: 48, minutes: 0, name: "i"), .timeInterval(hours: 168, minutes: 0, name: "i"),
            .timeInterval(hours: 1, minutes: 30, name: "i"), .manual, .appIntent, .volumeMount, .fileChange,
        ]
        for (index, _) in existing.enumerated() { picker(existing, editing: index) }
        picker(existing, editing: 99)   // out-of-range index is treated as "new"
    }

    func testTriggerPickerFileChangeAvailabilityFollowsTheSource() {
        picker([], type: .photosBackup)
        picker([], type: .sync, sourceRemote: nil)
        picker([], type: .sync, sourceRemote: "pcloud")
        picker([.fileChange], type: .sync, sourceRemote: "pcloud", editing: 0)
    }
}
