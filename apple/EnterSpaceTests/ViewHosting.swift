//
//  ViewHosting.swift
//  EnterSpaceTests
//
//  Hosts a SwiftUI view in an off-screen window so its `body` (and every
//  child body) really evaluates and lays out. That is the only way a unit
//  test reaches the large view files: each conditional branch of a body runs
//  when the state it reads is set up for it.
//
//  The window is never ordered front, so nothing flashes on the owner's
//  screen; it is released (and the hosting view with it) when `Hosted` goes
//  out of scope. Views are rendered, never clicked: tests that need an
//  action call the view's model/logic directly instead.
//

import SwiftUI
import XCTest

#if os(macOS)
import AppKit

@MainActor
final class Hosted<V: View> {
    let window: NSWindow
    let hostingView: NSHostingView<V>

    init(_ view: V, size: CGSize) {
        hostingView = NSHostingView(rootView: view)
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                          styleMask: [.titled, .resizable],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        hostingView.frame = CGRect(origin: .zero, size: size)
        layout()
    }

    /// Forces a layout + display pass so bodies re-evaluate after a state change.
    func layout() {
        hostingView.layoutSubtreeIfNeeded()
        hostingView.displayIfNeeded()
        // One pass of the main run loop lets `.onAppear` / `.task` /
        // `.onReceive` closures that SwiftUI queued run before we return.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0))
        hostingView.layoutSubtreeIfNeeded()
    }

    /// Size the view asks for; zero means the body produced nothing (or, for a
    /// NavigationStack / List root, that it has no intrinsic size).
    var fittingSize: CGSize { hostingView.fittingSize }

    /// The body produced a view tree: either it has an intrinsic size or it
    /// built backing views.
    var didRender: Bool { fittingSize.height > 0 || !hostingView.subviews.isEmpty }

    /// Every accessibility label/value/title found in the rendered tree.
    var texts: [String] {
        var out: [String] = []
        func walk(_ element: Any, depth: Int) {
            guard depth < 40 else { return }
            if let obj = element as? NSAccessibilityProtocol {
                if let l = obj.accessibilityLabel(), !l.isEmpty { out.append(l) }
                if let v = obj.accessibilityValue() as? String, !v.isEmpty { out.append(v) }
                if let t = obj.accessibilityTitle(), !t.isEmpty { out.append(t) }
                for child in obj.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
            }
        }
        walk(hostingView, depth: 0)
        return out
    }

    func tearDown() {
        window.contentView = nil
        window.close()
    }
}

#else
import UIKit

@MainActor
final class Hosted<V: View> {
    let window: UIWindow
    let controller: UIHostingController<V>

    init(_ view: V, size: CGSize) {
        controller = UIHostingController(rootView: view)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            preconditionFailure("the unit-test host has no UIWindowScene to attach a hosting window to")
        }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.isHidden = false
        layout()
    }

    func layout() {
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0))
        controller.view.layoutIfNeeded()
    }

    var fittingSize: CGSize {
        controller.sizeThatFits(in: CGSize(width: window.bounds.width, height: 10_000))
    }

    var didRender: Bool { fittingSize.height > 0 || !controller.view.subviews.isEmpty }

    var texts: [String] {
        var out: [String] = []
        func walk(_ view: UIView, depth: Int) {
            guard depth < 60 else { return }
            if let l = view.accessibilityLabel, !l.isEmpty { out.append(l) }
            if let v = view.accessibilityValue, !v.isEmpty { out.append(v) }
            for s in view.subviews { walk(s, depth: depth + 1) }
        }
        walk(controller.view, depth: 0)
        return out
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif

@MainActor
func hosted<V: View>(_ view: V, size: CGSize = CGSize(width: 720, height: 900)) -> Hosted<V> {
    Hosted(view, size: size)
}
