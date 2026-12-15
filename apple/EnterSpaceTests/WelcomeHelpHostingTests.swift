//
//  WelcomeHelpHostingTests.swift
//  EnterSpaceTests
//
//  Renders the Welcome tour, the Help screens and their reusable pieces in a
//  hosted window so each page / topic body is evaluated.
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class WelcomeHelpHostingTests: XCTestCase {

    private var rclone: RcloneManager!
    private var hadSeenWelcome: Any?

    override func setUp() async throws {
        try await super.setUp()
        rclone = RcloneManager()
        rclone.hasCompletedSetup = true
        // WelcomeView writes this flag when it disappears; put it back.
        hadSeenWelcome = UserDefaults.standard.object(forKey: "HasSeenWelcomeGuide")
    }

    override func tearDown() async throws {
        if let hadSeenWelcome {
            UserDefaults.standard.set(hadSeenWelcome, forKey: "HasSeenWelcomeGuide")
        } else {
            UserDefaults.standard.removeObject(forKey: "HasSeenWelcomeGuide")
        }
        rclone = nil
        try await super.tearDown()
    }

    // MARK: Help

    func testEveryHelpTopicRenders() async {
        for topic in HelpView.HelpTopic.allCases {
            await ViewHost.session(
                HelpView(showDoneButton: true, initialTopic: topic).environmentObject(rclone)
            ) { host in
                XCTAssertGreaterThan(host.renderedViewCount, 1, "\(topic.rawValue) rendered nothing")
            }
        }
    }

    func testHelpWithoutDoneButtonRenders() async {
        await ViewHost.session(HelpView(showDoneButton: false).environmentObject(rclone)) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testHelpTopicDetailViewsRender() async {
        let views: [AnyView] = [
            AnyView(GettingStartedView()), AnyView(AddingRemotesView()), AnyView(FileManagementView()),
            AnyView(ScheduledSyncsHelpView()), AnyView(PhotosBackupHelpView()), AnyView(FileProviderHelpView()),
            AnyView(TimePortalHelpView()), AnyView(MediaGalleryHelpView()), AnyView(ServeAccessHelpView()),
            AnyView(SecurityView()), AnyView(ShortcutsHelpView()), AnyView(TroubleshootingView()),
            AnyView(DoppelHelpView()), AnyView(SpaceInspectorHelpView()), AnyView(CodeEditorHelpView()),
            AnyView(GitMirrorHelpView()),
        ]
        for view in views {
            await ViewHost.session(view.environmentObject(rclone)) { host in
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
            }
        }
    }

    func testHelpStepAndSectionRender() async {
        await ViewHost.session(
            VStack {
                HelpStep(number: 1, title: "Title", description: "Body")
                HelpSection(title: "Section", items: ["One", "**Two**"])
            }
        ) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    // MARK: Welcome

    func testWelcomeViewRendersEveryCard() async {
        for page in 0..<3 {
            await ViewHost.session(WelcomeView(initialPage: page).environmentObject(rclone),
                                   size: CGSize(width: 800, height: 550)) { host in
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1, "card \(page)")
            }
        }
    }

    func testWelcomeViewRendersPortraitAndLandscapeShapes() async {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390), CGSize(width: 1100, height: 800)] {
            await ViewHost.session(WelcomeView(initialPage: 1).environmentObject(rclone), size: size) { host in
                XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
            }
        }
    }

    func testShowcaseCardsRender() async {
        var continued = 0, dismissed = 0
        await ViewHost.session(
            ProviderShowcaseCard(onContinue: { continued += 1 }, onDismiss: { dismissed += 1 }),
            size: CGSize(width: 700, height: 600)
        )
        await ViewHost.session(
            ScheduledSyncShowcaseCard(onContinue: { continued += 1 }, onDismiss: { dismissed += 1 }),
            size: CGSize(width: 700, height: 600)
        )
        // Rendering alone must not fire either callback.
        XCTAssertEqual(continued, 0)
        XCTAssertEqual(dismissed, 0)
    }

    func testWelcomeControlsRender() async {
        await ViewHost.session(
            VStack {
                SpaceActionButton(icon: "plus", title: "Add", subtitle: "A cloud", colors: [.blue, .purple],
                                  action: {}, dragProgress: .constant(0))
                SpaceActionButton(icon: "plus", title: "Add", subtitle: "A cloud", colors: [.blue, .purple],
                                  action: {}, dragProgress: .constant(-0.6))
                SpaceActionButtonWithCustomIcon(title: "T", subtitle: "S", colors: [.red, .orange],
                                                iconContent: { Image(systemName: "star") }, action: {})
                FeatureBulletRow(icon: "bolt", iconColor: .yellow, text: "Fast", dragProgress: .constant(0.4),
                                 containerCenterY: 100, rowIndex: 1, totalRows: 4, navigationDirection: 1)
                SpaceTextView(text: "Hello", font: .title, dragProgress: .constant(-0.5), navigationDirection: -1)
                FlyingIconView(icon: "cloud", iconColor: .blue, appeared: true, zPosition: 1.4,
                               offsetFromCenter: CGSize(width: 10, height: -10))
                FlyingIconView(icon: "cloud", iconColor: .blue, appeared: false, zPosition: 0.2,
                               offsetFromCenter: .zero)
            }
        ) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }

    func testWelcomeBuildingBlocksRender() async {
        await ViewHost.session(
            ZStack {
                StarFieldView(warpSpeed: .constant(0.4), warpDirection: 1, isHoldWarp: false, starCount: 40)
                ProviderPlanetsView(warpSpeed: .constant(0.2))
                BinaryStarIconView()
                SyncOrbitIconView()
                FeaturesOrbitIconView()
            }
        ) { host in
            XCTAssertGreaterThanOrEqual(host.renderedViewCount, 1)
        }
    }
}
