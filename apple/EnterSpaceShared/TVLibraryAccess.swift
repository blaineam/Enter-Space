//
//  TVLibraryAccess.swift
//  Enter Space
//
//  Which media libraries an Apple TV shows. Each registered Apple TV has a
//  mode per library, kept in iCloud KVS next to its hidden-remotes unlock
//  state (see TVHiddenRemotesUnlock):
//    * shown:  the library's tab is there and open,
//    * locked: the tab is there but closed until this Apple TV is unlocked
//              from an iPhone or Mac (the same time-limited unlock that
//              reveals hidden remotes),
//    * hidden: no tab, no results from it in Search, no shelf on Home.
//  Set from iPhone/Mac per TV; the TV can change its own only while it is
//  unlocked.
//

import Foundation

extension Notification.Name {
    /// Posted on this device after it writes a library mode, so its own
    /// views update without waiting for the iCloud round trip.
    public static let tvLibraryAccessChanged = Notification.Name("tvLibraryAccessChanged")
}

public nonisolated enum TVLibraryAccess {

    public nonisolated enum Library: String, CaseIterable, Identifiable, Sendable {
        case theater
        case photos
        case music

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .theater: return "Theater"
            case .photos: return "Photos"
            case .music: return "Music"
            }
        }

        public var systemImage: String {
            switch self {
            case .theater: return "film"
            case .photos: return "photo.on.rectangle"
            case .music: return "music.note"
            }
        }
    }

    public nonisolated enum Mode: String, CaseIterable, Identifiable, Sendable {
        case shown
        case locked
        case hidden

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .shown: return "Shown"
            case .locked: return "Locked"
            case .hidden: return "Hidden"
            }
        }

        /// How closed the mode is: shown < locked < hidden.
        var restriction: Int {
            switch self {
            case .shown: return 0
            case .locked: return 1
            case .hidden: return 2
            }
        }
    }

    /// What the Apple TV does with a library right now.
    public nonisolated enum Presentation: Equatable, Sendable {
        /// The tab, open.
        case open
        /// The tab, showing the unlock screen.
        case locked
        /// Nothing.
        case absent
    }

    /// The libraries that have a tab on Apple TV in this build. A library
    /// not listed here is not offered in any settings.
    public static let librariesOnAppleTV: [Library] = [.theater, .photos, .music]

    // MARK: - Rules

    public static func presentation(mode: Mode, deviceUnlocked: Bool) -> Presentation {
        switch mode {
        case .shown: return .open
        case .hidden: return .absent
        case .locked: return deviceUnlocked ? .open : .locked
        }
    }

    /// Opening a library up (towards Shown) must be confirmed by the device
    /// owner on iPhone/Mac. Closing it down never needs to be.
    public static func changeNeedsOwnerAuthentication(from old: Mode, to new: Mode) -> Bool {
        new.restriction < old.restriction
    }

    /// Modes from the stored dictionary. A missing or unreadable entry means
    /// Shown, which is how every Apple TV starts.
    public static func decode(_ raw: [String: String]?) -> [Library: Mode] {
        var out: [Library: Mode] = [:]
        for library in Library.allCases {
            out[library] = raw?[library.rawValue].flatMap(Mode.init(rawValue:)) ?? .shown
        }
        return out
    }

    public static func encode(_ modes: [Library: Mode]) -> [String: String] {
        var out: [String: String] = [:]
        for (library, mode) in modes where mode != .shown {
            out[library.rawValue] = mode.rawValue
        }
        return out
    }

    // MARK: - Storage (iCloud KVS, per Apple TV)

    static func storageKey(for deviceId: String) -> String {
        "enter-space-tv-library-access-\(deviceId)"
    }

    public static func modes(deviceId: String) -> [Library: Mode] {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        return decode(kvs.dictionary(forKey: storageKey(for: deviceId)) as? [String: String])
    }

    public static func setMode(_ mode: Mode, for library: Library, deviceId: String) {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        var modes = modes(deviceId: deviceId)
        modes[library] = mode
        kvs.set(encode(modes), forKey: storageKey(for: deviceId))
        kvs.synchronize()
        NotificationCenter.default.post(name: .tvLibraryAccessChanged, object: nil)
    }
}
