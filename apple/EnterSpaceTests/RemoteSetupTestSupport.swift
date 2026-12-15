//
//  RemoteSetupTestSupport.swift
//  EnterSpaceTests
//
//  Shared helpers for the remote-setup screen tests (post-auth config,
//  OneDrive selector, path pickers, options screen).
//

import XCTest
import SwiftUI
@testable import EnterSpace

extension ViewHost {
    /// Keep turning the run loop until `condition` holds (bounded), then a few
    /// more passes so the state writes that follow the condition land and the
    /// view re-renders. No fixed sleeps: the loop ends as soon as work is done.
    func settleUntil(maxSpins: Int = 300, _ condition: () -> Bool) async {
        var spins = 0
        while !condition() && spins < maxSpins {
            ViewHost.spin(0.01)
            await settle(passes: 2)
            spins += 1
        }
        for _ in 0..<8 {
            ViewHost.spin(0.01)
            await settle(passes: 2)
        }
    }
}

/// Counts calls from inside value-type fakes.
final class CallProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func hit() { lock.lock(); _count += 1; lock.unlock() }
}

/// Decodes a provider option the way the rclone schema delivers it.
func makeProviderOption(_ name: String, required: Bool = false, advanced: Bool = false, hide: Int = 0,
                        password: Bool = false, type: String = "string", def: String = "",
                        examples: [[String: String]]? = nil, exclusive: Bool = false) -> ProviderOptions {
    var json: [String: Any] = [
        "Name": name, "FieldName": name, "Help": "Help for \(name)", "Required": required,
        "Advanced": advanced, "Hide": hide, "IsPassword": password, "Type": type,
        "DefaultStr": def, "Exclusive": exclusive,
    ]
    if let examples { json["Examples"] = examples }
    return try! JSONDecoder().decode(ProviderOptions.self, from: JSONSerialization.data(withJSONObject: json))
}
