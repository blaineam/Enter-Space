//
//  ViewHost.swift
//  EnterSpaceTests
//
//  Hosts a SwiftUI view in a real (offscreen) window so its `body` closures
//  actually run. SwiftUI only evaluates a body when the view is rendered, so
//  without this the big screens (Welcome, Help, ContentView) contribute no
//  executed lines to the unit suites.
//
//  Hermetic by construction: the hosted window is never ordered front on
//  macOS, nothing is persisted, and `ViewHost.session` tears it down (stopping
//  the view's timers / tasks) when the test ends.
//

import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

@MainActor
final class ViewHost {
    #if os(macOS)
    private var window: NSWindow?
    private var hosting: NSView?
    #else
    private var window: UIWindow?
    private var controller: UIViewController?
    #endif

    let size: CGSize

    init<V: View>(_ view: V, size: CGSize = CGSize(width: 900, height: 700)) {
        self.size = size
        #if os(macOS)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.window = window
        self.hosting = host
        #else
        let controller = UIHostingController(rootView: view)
        controller.view.frame = CGRect(origin: .zero, size: size)
        // A window needs a scene (UIWindow(frame:) is deprecated); without one
        // the controller's view is still loaded and laid out, which is what
        // evaluates the bodies.
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = controller
            window.isHidden = false
            self.window = window
        }
        self.controller = controller
        #endif
        layout()
    }

    /// Force a layout + display pass so every visible branch evaluates its body.
    func layout() {
        #if os(macOS)
        hosting?.layoutSubtreeIfNeeded()
        hosting?.displayIfNeeded()
        #else
        controller?.view.setNeedsLayout()
        controller?.view.layoutIfNeeded()
        #endif
    }

    /// Let queued main-actor work (onAppear tasks, state writes) run, then
    /// lay out again. Yields rather than sleeping, so it is deterministic.
    func settle(passes: Int = 6) async {
        for _ in 0..<passes {
            await Task.yield()
            pump()
        }
    }

    /// One non-blocking run-loop turn (sync, so it is legal outside async contexts).
    private func pump() {
        RunLoop.current.run(until: Date())
        layout()
    }

    /// Spin the run loop for up to `seconds` (sync, so it is legal to call from
    /// async tests, where `RunLoop.current` itself is unavailable). Used to let
    /// off-main work (git, file IO) land before the next layout pass.
    static func spin(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Number of subviews in the hosted tree: a cheap "something rendered" signal.
    var renderedViewCount: Int {
        #if os(macOS)
        func count(_ v: NSView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return hosting.map(count) ?? 0
        #else
        func count(_ v: UIView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return controller.map { count($0.view) } ?? 0
        #endif
    }

    func tearDown() {
        #if os(macOS)
        window?.contentView = nil
        window?.close()
        window = nil
        hosting = nil
        #else
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        controller = nil
        #endif
    }

    /// Host `view`, settle, run `inspect`, always tear down.
    static func session<V: View>(_ view: V,
                                 size: CGSize = CGSize(width: 900, height: 700),
                                 _ inspect: (ViewHost) async -> Void = { _ in }) async {
        let host = ViewHost(view, size: size)
        await host.settle()
        await inspect(host)
        host.tearDown()
    }
}
