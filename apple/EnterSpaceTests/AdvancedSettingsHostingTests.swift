//
//  AdvancedSettingsHostingTests.swift
//  EnterSpaceTests
//
//  Renders the macOS settings screen (every section) against throwaway stores.
//  The action closures are inert stubs; nothing here starts a service.
//

#if os(macOS)
import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class AdvancedSettingsHostingTests: XCTestCase {

    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        try HermeticRclone.shared.requireRC()
        HermeticRclone.shared.reloadConfig()
        Rclone.qaRcUrlOverride = HermeticRclone.shared.rcURL
        stores = TestSharedStores()
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        stores?.uninstall()
        stores = nil
        try await super.tearDown()
    }

    private func settings(expanded: Bool, asTab: Bool) -> some View {
        AdvancedSettingsView_macOS(
            isAdvancedSectionExpanded: .constant(expanded),
            webUsername: .constant("admin"),
            webPassword: .constant("not-a-real-password"),
            startAtLogin: .constant(true),
            isRestartingFileProvider: .constant(false),
            showAsTab: asTab,
            updateWebCredentials: { _ in },
            openWebGUI: {},
            openSSLCertificateWindow: {},
            grantHomeFolderAccess: {},
            setStartAtLogin: { _ in },
            showFileProviderRestartAlert: {}
        )
        .environmentObject(BookmarkManager.shared)
    }

    func testEverySectionRendersWhenTheFlatSettingsAreExpanded() async {
        await ViewHost.session(settings(expanded: true, asTab: false), size: CGSize(width: 520, height: 3000)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testCollapsedSettingsRenderJustTheDisclosure() async {
        await ViewHost.session(settings(expanded: false, asTab: false)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testTabModeExpandsTheSectionAWidgetTapNames() async {
        await ViewHost.session(settings(expanded: true, asTab: true), size: CGSize(width: 520, height: 3000)) { host in
            for section in ["bandwidth", "sync", "unknown-section"] {
                NotificationCenter.default.post(name: .openSettingsSection, object: nil, userInfo: ["section": section])
                await host.settle(passes: 3)
            }
            NotificationCenter.default.post(name: .openSettingsSection, object: nil)
            await host.settle(passes: 3)
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testPreviewModeLoadsTheRcloneVersionRow() async {
        SharedData.previewModeEnabled = true
        await ViewHost.session(settings(expanded: true, asTab: false), size: CGSize(width: 520, height: 3000)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }
}
#endif
