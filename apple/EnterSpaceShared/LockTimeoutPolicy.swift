//
//  LockTimeoutPolicy.swift
//  EnterSpaceShared
//
//  When an unlocked thing locks itself again. Pure, so it is tested without a
//  window or a keychain.
//

import Foundation

/// How long something stays unlocked once it is no longer being used.
nonisolated public enum LockTimeout: Int, CaseIterable, Sendable, Identifiable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case oneHour = 3600

    public static let `default`: LockTimeout = .fiveMinutes

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }

    /// The stored value, or the default for anything not offered.
    public static func stored(_ raw: Int?) -> LockTimeout {
        raw.flatMap(LockTimeout.init(rawValue:)) ?? .default
    }

    /// Whether something last used at `lastUsed` has to be unlocked again at
    /// `now`. A clock that has moved backwards counts as expired: setting it
    /// back must not extend an unlock.
    public func hasExpired(lastUsed: Date, now: Date) -> Bool {
        let idle = now.timeIntervalSince(lastUsed)
        return idle < -1 || idle >= seconds
    }
}
