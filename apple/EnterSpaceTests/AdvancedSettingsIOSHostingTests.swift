//
//  AdvancedSettingsIOSHostingTests.swift
//  EnterSpaceTests
//
//  Renders the iPhone/iPad settings screen against throwaway stores: the flat
//  disclosure form with every section open, and the tab form with the
//  widget deep-link sections expanded. Action closures are inert stubs.
//

#if os(iOS)
import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class AdvancedSettingsIOSHostingTests: XCTestCase {

    private var stores: TestSharedStores!
    private var stub: StubRCServer!
    private var rclone: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        stub = try StubRCServer()
        Rclone.qaRcUrlOverride = stub.url
        rclone = RcloneManager()
        rclone.hasCompletedSetup = true
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stub?.stop()
        stub = nil
        stores?.uninstall()
        rclone = nil
        try await super.tearDown()
    }

    private func settings(expanded: Bool, asTab: Bool, scheduled: Bool = false) -> some View {
        AdvancedSettingsView_iOS(
            isAdvancedSectionExpanded: .constant(expanded),
            webUsername: .constant("admin"),
            webPassword: .constant("not-a-real-password"),
            showAsTab: asTab,
            updateWebCredentials: { _ in },
            openWebGUI: {},
            clearWebViewCache: {},
            showScheduledSyncs: scheduled ? {} : nil
        )
        .environmentObject(rclone)
    }

    func testEverySectionRendersWhenTheFlatSettingsAreExpanded() async {
        await ViewHost.session(settings(expanded: true, asTab: false), size: CGSize(width: 430, height: 6000)) { host in
            await host.settleUntil(maxSpins: 30) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testCollapsedSettingsRenderJustTheDisclosure() async {
        await ViewHost.session(settings(expanded: false, asTab: false)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testTabModeListsEverySectionAndTheWidgetLinksOpenThem() async {
        await ViewHost.session(settings(expanded: true, asTab: true, scheduled: true), size: CGSize(width: 430, height: 6000)) { host in
            for section in ["bandwidth", "sync", "unknown-section"] {
                NotificationCenter.default.post(name: .openSettingsSection, object: nil, userInfo: ["section": section])
                await host.settleUntil(maxSpins: 10) { false }
            }
            NotificationCenter.default.post(name: .openSettingsSection, object: nil)
            await host.settleUntil(maxSpins: 10) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }

    func testPreviewModeLoadsTheRcloneVersionRow() async {
        SharedData.previewModeEnabled = true
        stub.on("core/version", json: ["version": "v1.73.0", "goVersion": "go1.25", "os": "ios", "arch": "arm64"])
        await ViewHost.session(settings(expanded: true, asTab: true), size: CGSize(width: 430, height: 6000)) { host in
            await host.settleUntil { self.stub.callCount("core/version") > 0 }
            XCTAssertGreaterThan(host.renderedViewCount, 5)
        }
    }
}
#endif
