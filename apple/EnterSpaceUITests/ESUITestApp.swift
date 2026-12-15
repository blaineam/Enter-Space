//
//  ESUITestApp.swift
//  EnterSpaceUITests
//
//  Shared launcher + helpers for the deterministic UI suites.
//
//  `-UITestMode` (DEBUG builds only, see ESUITestMode in SharedData.swift)
//  puts the app on the screenshot/demo data set: five fictional remotes
//  (Home NAS, My Cloud, Media Library, Family Photos, Backups), demo folder
//  trees served by the RC-call interception, demo scheduled syncs, no
//  network, no iCloud/CloudKit/push, StoreKit suppressed and config writes
//  refused. `-UITestScene <scene>` deep-links into a feature exactly like the
//  screenshot rig's `-EnterSpaceScreenshotScene`.
//

import XCTest

enum ESUITestApp {
    /// The five demo remotes, in the order the demo config lists them.
    static let demoRemotes = ["Home NAS", "My Cloud", "Media Library", "Family Photos", "Backups"]
    /// Root folders of every demo remote.
    static let demoRootFolders = ["Movies", "TV Shows", "Photos", "Music", "Documents", "Downloads"]

    @discardableResult
    static func launch(scene: String? = nil, extraArgs: [String] = [], extraEnv: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment.merge(extraEnv) { _, new in new }
        app.launchArguments = [
            "-UITestMode",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        if let scene { app.launchArguments += ["-UITestScene", scene] }
        #if os(macOS)
        // No window restoration between launches: each test starts from the
        // scene it asks for, not the windows the previous test left open.
        app.launchArguments += ["-ApplePersistenceIgnoreState", "YES"]
        // XCUIApplication.launch() TERMINATES any running instance of the
        // target. The Mac suite must run against the isolated UI-test
        // identity (see the ui-macos Soren suite), never the user's real
        // Enter Space with its File Provider and FSKit volumes.
        guard isIsolatedMacIdentity(app) else {
            XCTFail("Refusing to launch \(bundleID(of: app)): the Mac UI suite runs only against the isolated \(isolatedBundleID) build")
            return app
        }
        #endif
        app.launchArguments += extraArgs
        app.launch()
        return app
    }

    #if os(macOS)
    static let productionBundleID = "com.blainemiller.ReSpace"
    /// Its own bundle id, so the ad-hoc-signed, sandboxed test build gets a
    /// fresh container of its own (the .fskittest variant's container belongs
    /// to a differently signed app and macOS will not hand it over).
    static let isolatedBundleID = "com.blainemiller.ReSpace.uitest"

    /// The target's bundle id as XCUIApplication reports it ("Application
    /// 'com.example.app'").
    static func bundleID(of app: XCUIApplication) -> String {
        let d = String(describing: app)
        guard let open = d.range(of: "'"), let close = d.range(of: "'", range: open.upperBound..<d.endIndex) else { return d }
        return String(d[open.upperBound..<close.lowerBound])
    }

    static func isIsolatedMacIdentity(_ app: XCUIApplication) -> Bool {
        bundleID(of: app) == isolatedBundleID
    }
    #endif

    static var isPad: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }
}

extension XCUIElement {
    /// Any descendant (of any type) with this identifier or label.
    func any(_ idOrLabel: String) -> XCUIElement {
        descendants(matching: .any)[idOrLabel].firstMatch
    }

    /// First static text / button / cell whose label contains `text`.
    func containing(_ text: String) -> XCUIElement {
        descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    @discardableResult
    func waitToAppear(_ timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(waitForExistence(timeout: timeout), "\(self) never appeared", file: file, line: line)
        return self
    }

    func waitToDisappear(_ timeout: TimeInterval = 20) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: self)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    func waitFor(value: String, timeout: TimeInterval = 10) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: self)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    func waitUntilHittable(_ timeout: TimeInterval = 20) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: self)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

}

/// Base class: launches through `ESUITestApp`, and on failure attaches a
/// screenshot plus the accessibility tree so a red run is diagnosable from the
/// xcresult alone.
class ESUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        if let app, let run = testRun, run.failureCount > 0 {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "failure-screen"; shot.lifetime = .keepAlways
            add(shot)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "failure-tree"; tree.lifetime = .keepAlways
            add(tree)
            print("UITEST-FAILURE-TREE \(name)\n\(app.debugDescription)\nUITEST-FAILURE-TREE-END")
        }
        app?.terminate()
        app = nil
    }

    @discardableResult
    func launch(_ scene: String? = nil, _ extra: [String] = [], env: [String: String] = [:]) -> XCUIApplication {
        app = ESUITestApp.launch(scene: scene, extraArgs: extra, extraEnv: env)
        return app
    }

    #if os(iOS)
    /// A root tab button: in the iPhone tab bar, or the iPad's floating top
    /// tab bar (which is not exposed as a TabBar). Matched by SF Symbol id.
    func tabButton(_ name: String) -> XCUIElement {
        let inBar = app.tabBars.buttons[name].firstMatch
        if inBar.exists { return inBar }
        let symbol = name == "Home" ? "house" : "externaldrive"
        return app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", symbol, name)).firstMatch
    }

    /// Tap a root tab.
    func tab(_ name: String) {
        let t = tabButton(name)
        XCTAssertTrue(t.waitForExistence(timeout: 30), "\(name) tab missing")
        t.tap()
    }

    /// The Storage tab with the demo list loaded.
    func openStorageTab() {
        tab("Storage")
        app.buttons["storage.row.Home NAS"].waitToAppear(20)
    }

    /// Long-press a Storage row to raise its context menu.
    func contextMenu(forRemote name: String) {
        openStorageTab()
        app.buttons["storage.row.\(name)"].press(forDuration: 1.2)
        app.buttons["remote.edit"].waitToAppear()
        XCTAssertTrue(app.buttons["remote.edit"].waitUntilHittable(), "context menu still animating")
    }

    /// Scroll the frontmost list until `element` is hittable.
    /// Scroll the frontmost list DOWN (content moves up) until `element` is
    /// hittable. Never swipes the other way: on an iPad form sheet a downward
    /// swipe at the top of the list dismisses the sheet.
    func reveal(_ element: XCUIElement, maxSwipes: Int = 16, fast: Bool = false) {
        var n = 0
        while !(element.exists && element.isHittable) && n < maxSwipes {
            app.swipeUp(velocity: fast ? .default : .slow)
            n += 1
        }
        XCTAssertTrue(element.exists && element.isHittable, "could not scroll \(element) into view")
    }

    /// Flip a SwiftUI Toggle by tapping its switch (the trailing edge).
    func flip(_ toggle: XCUIElement) {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
    }

    /// Dismiss a popover / confirmation dialog without choosing an action.
    func dismissPopover() {
        let region = app.otherElements["PopoverDismissRegion"].firstMatch
        if region.waitForExistence(timeout: 3) { region.tap(); return }
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists { cancel.tap() }
    }
    #endif

    func text(_ label: String) -> XCUIElement { app.staticTexts[label].firstMatch }
    func button(_ label: String) -> XCUIElement { app.buttons[label].firstMatch }
    func textBeginning(_ prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }
}
