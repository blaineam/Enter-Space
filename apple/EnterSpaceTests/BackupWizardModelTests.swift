//
//  BackupWizardModelTests.swift
//  EnterSpaceTests
//
//  The state machine behind the Backup Setup Wizard: step order and the
//  platform skip, when Continue is enabled for each step, which syncs count as
//  "backs up iCloud Drive" (the legacy App Data companion must NOT), and the
//  destination folder suggestions. Then the wizard window itself hosted at
//  every step.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class BackupWizardModelTests: SyncUIHostingCase {

    private typealias S = SyncUIHostingCase

    // MARK: - Steps

    func testStepTitlesAreDistinctAndOrdered() {
        let steps = BackupWizardStep.allCases
        XCTAssertEqual(steps.map(\.rawValue), Array(0..<steps.count))
        XCTAssertEqual(Set(steps.map(\.title)).count, steps.count)
        XCTAssertEqual(BackupWizardStep.welcome.title, "Welcome")
        XCTAssertEqual(BackupWizardStep.done.title, "All set")
        XCTAssertEqual(BackupWizardStep.destination.id, 1)
    }

    func testNextAndPreviousWalkTheFlowAndStopAtTheEnds() {
        let model = BackupWizardModel()
        model.previousStep()
        XCTAssertEqual(model.step, .welcome, "nothing before the first step")
        var seen: [BackupWizardStep] = [model.step]
        for _ in 0..<20 {
            let before = model.step
            model.nextStep()
            if model.step == before { break }
            seen.append(model.step)
        }
        #if os(iOS)
        XCTAssertFalse(seen.contains(.homeFolder), "iOS has no home folder to back up")
        XCTAssertEqual(seen.count, BackupWizardStep.allCases.count - 1)
        #else
        XCTAssertEqual(seen, BackupWizardStep.allCases)
        #endif
        XCTAssertEqual(model.step, .done)
        model.nextStep()
        XCTAssertEqual(model.step, .done, "already at the last step")
        model.previousStep()
        XCTAssertEqual(model.step, .timePortal)
    }

    func testPreviousSkipsTheHomeFolderOnlyWhereItDoesNotApply() {
        let model = BackupWizardModel()
        model.step = .threeTwoOne
        model.previousStep()
        #if os(iOS)
        XCTAssertEqual(model.step, .photos)
        #else
        XCTAssertEqual(model.step, .homeFolder)
        #endif
    }

    func testResetReturnsEveryFieldToItsStart() {
        let model = BackupWizardModel()
        model.step = .photos
        model.chosenDestinationRemote = "s3main"
        model.destinationPathPrefix = "Elsewhere"
        model.completedSteps = [2, 3]
        model.lastError = "boom"
        model.reset()
        XCTAssertEqual(model.step, .welcome)
        XCTAssertNil(model.chosenDestinationRemote)
        XCTAssertEqual(model.destinationPathPrefix, "Backup")
        XCTAssertTrue(model.completedSteps.isEmpty)
        XCTAssertNil(model.lastError)
    }

    // MARK: - Continue gating

    private func photosSync(enabled: Bool) -> ScheduledSync {
        S.sync("Photos", type: .photosBackup, source: "", enabled: enabled)
    }

    private func icloudSync(source: String, filters: [SyncFilter] = [], enabled: Bool = true, remote: String? = nil) -> ScheduledSync {
        var s = S.sync("iCloud", sourceRemote: remote, source: source, enabled: enabled)
        s.filters = filters
        return s
    }

    func testInformationalStepsAlwaysContinue() {
        let model = BackupWizardModel()
        for step in [BackupWizardStep.welcome, .threeTwoOne, .timePortal, .done] {
            XCTAssertTrue(model.canContinue(from: step, syncs: []), "\(step)")
        }
    }

    func testDestinationStepNeedsAChosenRemote() {
        let model = BackupWizardModel()
        XCTAssertFalse(model.canContinue(from: .destination, syncs: []))
        model.chosenDestinationRemote = "s3main"
        XCTAssertTrue(model.canContinue(from: .destination, syncs: []))
    }

    func testPhotosStepNeedsACompletedCTAOrAnEnabledPhotosSync() {
        let model = BackupWizardModel()
        XCTAssertFalse(model.canContinue(from: .photos, syncs: []))
        XCTAssertFalse(model.canContinue(from: .photos, syncs: [photosSync(enabled: false)]), "a disabled sync protects nothing")
        XCTAssertTrue(model.canContinue(from: .photos, syncs: [photosSync(enabled: true)]))
        model.completedSteps.insert(BackupWizardStep.photos.rawValue)
        XCTAssertTrue(model.canContinue(from: .photos, syncs: []))
    }

    func testICloudStepCountsOnlySyncsThatReallyCoverICloudDrive() {
        let model = BackupWizardModel()
        let unified = icloudSync(source: "/Users/qa/Library/Mobile Documents")
        let narrow = icloudSync(source: "/Users/qa/Library/Mobile Documents/com~apple~CloudDocs")
        let appData = icloudSync(source: "/Users/qa/Library/Mobile Documents",
                                 filters: [SyncFilter(type: .exclude, pattern: ICloudDriveBackupTemplate.cloudDocsExcludePattern)])
        let remoteSource = icloudSync(source: "/Library/Mobile Documents", remote: "s3main")
        let unrelated = icloudSync(source: "/Users/qa/Documents")

        XCTAssertTrue(BackupWizardModel.coversICloudDrive(unified))
        XCTAssertTrue(BackupWizardModel.coversICloudDrive(narrow))
        XCTAssertFalse(BackupWizardModel.coversICloudDrive(appData), "the App Data companion holds app containers only")
        XCTAssertFalse(BackupWizardModel.coversICloudDrive(remoteSource))
        XCTAssertFalse(BackupWizardModel.coversICloudDrive(unrelated))

        XCTAssertFalse(model.canContinue(from: .iCloud, syncs: [appData, unrelated]))
        XCTAssertTrue(model.canContinue(from: .iCloud, syncs: [unified]))
        XCTAssertFalse(model.canContinue(from: .iCloud, syncs: [icloudSync(source: "/Users/qa/Library/Mobile Documents", enabled: false)]))
        model.completedSteps.insert(BackupWizardStep.iCloud.rawValue)
        XCTAssertTrue(model.canContinue(from: .iCloud, syncs: []))
    }

    func testHomeFolderStepFollowsTheRealHomeDirectory() throws {
        let model = BackupWizardModel()
        #if os(macOS)
        let home = try XCTUnwrap(BackupHealth.realUserHomeDirectory())
        XCTAssertFalse(model.canContinue(from: .homeFolder, syncs: []))
        XCTAssertTrue(model.canContinue(from: .homeFolder, syncs: [S.sync("Home", source: home, enabled: true)]))
        XCTAssertFalse(model.canContinue(from: .homeFolder, syncs: [S.sync("Home", source: home, enabled: false)]))
        XCTAssertFalse(model.canContinue(from: .homeFolder, syncs: [S.sync("Home", sourceRemote: "s3main", source: home, enabled: true)]),
                       "a remote path that happens to equal the home path is not the home folder")
        model.completedSteps.insert(BackupWizardStep.homeFolder.rawValue)
        XCTAssertTrue(model.canContinue(from: .homeFolder, syncs: []))
        #else
        XCTAssertTrue(model.canContinue(from: .homeFolder, syncs: []))
        #endif
    }

    // MARK: - Suggested destinations

    func testDefaultDestinationPathsUseTheTrimmedPrefix() {
        let model = BackupWizardModel()
        XCTAssertEqual(model.defaultDestinationPath(for: .iCloud), "Backup/iCloud")
        XCTAssertEqual(model.defaultDestinationPath(for: .photos), "Backup/Photos")
        XCTAssertEqual(model.defaultDestinationPath(for: .home), "Backup/Home")
        model.destinationPathPrefix = " /Mac/Studio/ "
        XCTAssertEqual(model.defaultDestinationPath(for: .home), "Mac/Studio/Home")
        model.destinationPathPrefix = " / "
        XCTAssertEqual(model.defaultDestinationPath(for: .photos), "Photos", "an empty prefix adds no leading slash")
    }

    // MARK: - Hosted at every step

    func testWizardRendersEveryStepInEveryProgressState() {
        ScheduledSyncManager.shared.scheduledSyncs = [photosSync(enabled: false)]
        for step in BackupWizardStep.allCases {
            for completed in [Set<Int>(), Set(BackupWizardStep.allCases.map(\.rawValue))] {
                let model = BackupWizardModel()
                model.chosenDestinationRemote = completed.isEmpty ? nil : "s3main"
                model.completedSteps = completed
                model.lastError = completed.isEmpty ? nil : "Could not reach the destination"
                let h = hosted(BackupSetupWizardView(model: model, initialStep: step).environmentObject(rcloneManager),
                               size: CGSize(width: 900, height: 800))
                XCTAssertGreaterThan(h.fittingSize.height, 0, "\(step)")
                XCTAssertEqual(model.step, step, "the host opens on the requested step")
                h.tearDown()
            }
        }
    }
}
