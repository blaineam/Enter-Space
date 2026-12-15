//
//  TVViewHost.swift
//  EnterSpaceTVTests
//
//  Hosts a SwiftUI view in a real (offscreen-sized) UIWindow on the Apple TV
//  simulator so its `body` closures actually run. SwiftUI only evaluates a
//  body when the view is rendered, so without this the big tvOS screens
//  contribute no executed lines to the unit lane. Mirrors the iOS/macOS
//  ViewHost in EnterSpaceTests.
//
//  Deterministic by construction: no sleeps. `settle` yields to the main
//  actor and pumps the run loop a fixed number of times, and `tearDown`
//  removes the window so the view's tasks and timers stop with the test.
//

import SwiftUI
import UIKit

@MainActor
final class TVViewHost {
    private var window: UIWindow?
    private var controller: UIViewController?
    let size: CGSize

    init<V: View>(_ view: V, size: CGSize = CGSize(width: 1920, height: 1080)) {
        self.size = size
        let controller = UIHostingController(rootView: view)
        controller.view.frame = CGRect(origin: .zero, size: size)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = controller
            window.isHidden = false
            self.window = window
        }
        self.controller = controller
        layout()
    }

    func layout() {
        controller?.view.setNeedsLayout()
        controller?.view.layoutIfNeeded()
    }

    /// Let queued main-actor work (onAppear tasks, state writes) run, then
    /// lay out again.
    func settle(passes: Int = 8) async {
        for _ in 0..<passes {
            await Task.yield()
            pump()
        }
    }

    /// Settle until `condition` holds (work finishing off the main actor,
    /// such as decoding an image, takes real time under a loaded test run),
    /// or `timeout` passes. Returns whether it held.
    func settle(until condition: (TVViewHost) -> Bool, timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(self) {
            if Date() > deadline { return false }
            await settle(passes: 1)
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    /// One non-blocking run-loop turn (sync, so it is legal outside async contexts).
    private func pump() {
        RunLoop.current.run(until: Date())
        layout()
    }

    /// Number of views in the hosted tree: a cheap "something rendered" signal.
    var renderedViewCount: Int {
        func count(_ v: UIView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return controller.map { count($0.view) } ?? 0
    }

    /// All views of a type in the hosted tree.
    func views<T: UIView>(ofType type: T.Type) -> [T] {
        var found: [T] = []
        func walk(_ v: UIView) {
            if let match = v as? T { found.append(match) }
            v.subviews.forEach(walk)
        }
        if let root = controller?.view { walk(root) }
        return found
    }

    func tearDown() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        controller = nil
    }

    /// Host `view`, settle, run `inspect`, always tear down.
    static func session<V: View>(_ view: V,
                                 size: CGSize = CGSize(width: 1920, height: 1080),
                                 passes: Int = 8,
                                 _ inspect: (TVViewHost) async -> Void = { _ in }) async {
        let host = TVViewHost(view, size: size)
        await host.settle(passes: passes)
        await inspect(host)
        host.tearDown()
    }
}

/// Hands a view builder the environment's DismissAction (which has no public
/// initializer) so views that take one by value can be hosted.
struct TVDismissProbe<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let content: (DismissAction) -> Content
    var body: some View { content(dismiss) }
}
