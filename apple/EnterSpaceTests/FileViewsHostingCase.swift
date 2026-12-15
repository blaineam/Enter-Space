//
//  FileViewsHostingCase.swift
//  EnterSpaceTests
//
//  Shared set-up for the tests that host the file-browser screens (local
//  files, virtual folder, Time Portal, Get Info, Doppel). Builds on
//  `SyncUIHostingCase` (throwaway defaults suite, dead loopback RC port,
//  fixture remotes) and adds a temp tree, a clipboard reset and a bounded
//  run-loop pump.
//

import XCTest
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import EnterSpace

@MainActor
class FileViewsHostingCase: SyncUIHostingCase {
    var tree: URL!

    override func setUp() async throws {
        try await super.setUp()
        tree = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-views-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        ClipboardManager.shared.clear()
        FileCopyManager.shared.clearAll()
    }

    override func tearDown() async throws {
        ClipboardManager.shared.clear()
        FileCopyManager.shared.clearAll()
        try? FileManager.default.removeItem(at: tree)
        try await super.tearDown()
    }

    @discardableResult
    func write(_ relative: String, _ text: String = "x", in base: URL? = nil) throws -> URL {
        let url = (base ?? tree).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func mkdir(_ relative: String, in base: URL? = nil) throws {
        try FileManager.default.createDirectory(at: (base ?? tree).appendingPathComponent(relative), withIntermediateDirectories: true)
    }

    func spin(_ seconds: TimeInterval = 0.02) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// Keep the run loop turning for `seconds` so `.task` loads and state writes land.
    func settle(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            spin()
            await Task.yield()
        }
    }

    /// Pump until `condition` holds or `timeout` passes; returns whether it held.
    func pump(until condition: @escaping () -> Bool, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            spin()
            await Task.yield()
        }
        return condition()
    }

    let hostSize = CGSize(width: 900, height: 700)
}

// MARK: - Observing a hosted tree

extension Hosted {
    /// Number of platform views in the hosted tree. SwiftUI's accessibility tree
    /// is not built for an off-screen test window, so the structure of the
    /// backing views is the observable signal: a populated list has far more
    /// views than the loading or empty state it replaces.
    var viewCount: Int {
        #if os(macOS)
        func count(_ v: NSView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return count(hostingView)
        #else
        func count(_ v: UIView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return count(controller.view)
        #endif
    }
}

extension FileViewsHostingCase {
    /// Pump until the hosted tree has more than `baseline` views (content landed).
    func waitForGrowth<V: View>(_ host: Hosted<V>, from baseline: Int, timeout: TimeInterval = 30) async -> Bool {
        await pump(until: { host.layout(); return host.viewCount > baseline }, timeout: timeout)
    }
}
