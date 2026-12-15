//
//  ScheduledSyncPendingTemplateTests.swift
//  EnterSpaceTests
//
//  A template (iCloud / Photos / home-folder CTA) handed to the Scheduled
//  Syncs window while it is ALREADY OPEN must open its edit sheet. The view
//  used to read the stash back from inside the `@Published` callback, where
//  the property still held the previous value, so nothing was ever shown.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class ScheduledSyncPendingTemplateTests: SyncUIHostingCase {

    private typealias S = SyncUIHostingCase

    /// Probe, not an assertion about SwiftUI's timing: a template published after
    /// the view is open must end up taken (the stash cleared). `@Published`
    /// delivers in `willSet`, where the property still holds the OLD value, so
    /// this path depends on the view not reading the property inside the
    /// publisher callback.
    func testPendingTemplatePublishedAfterTheViewIsOpenIsAlsoTaken() async {
        let manager = ScheduledSyncManager.shared
        manager.scheduledSyncs = []
        manager.pendingTemplateSync = nil
        let h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        manager.pendingTemplateSync = S.sync("Late template")
        for _ in 0..<500 where manager.pendingTemplateSync != nil {
            h.layout()
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNil(manager.pendingTemplateSync, "a template published while the list is open is never picked up")
        h.tearDown()
    }
}
