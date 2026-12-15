//
//  SpotlightSettings.swift
//  Enter Space
//
//  User-facing settings for Core Spotlight file indexing.
//
//  Storage notes:
//  - "Index file contents" defaults ON, so it is stored under an inverse key
//    ("spotlightIndexingDisabled") — absence of the key means enabled.
//  - "Names & details only" defaults OFF (content indexing is the headline
//    behavior); when ON, metadata items stay in the index but textContent is
//    stripped on the next rebuild (which the setter triggers immediately).
//  - Per-source opt-outs are stored as an array of remote names. A source
//    absent from the list is enabled.
//  - Encrypted sources are the OPPOSITE polarity: stored as an opt-IN array
//    ("spotlightEnabledEncryptedSources"). An encrypted remote absent from
//    the list is NOT indexed at all — no content, no names, no metadata —
//    even when the master toggle is ON. See SpotlightIndexPolicy.
//
//  Every setter posts .spotlightIndexingSettingsChanged so the index manager
//  can purge/rebuild immediately.
//

import Foundation

extension Notification.Name {
    /// Posted whenever any Spotlight indexing setting changes.
    static let spotlightIndexingSettingsChanged = Notification.Name("spotlightIndexingSettingsChanged")
}

enum SpotlightSettings {

    /// Backing store for every setting below.
    ///
    /// Production: the App Group suite, so the app, its extensions and the
    /// widgets all read the same user choices.
    ///
    /// TEST SEAM: XCTest runs test CLASSES in parallel *processes* which all
    /// share that one App Group suite. A class that flips `indexingEnabled`
    /// (SpotlightPrivacyGateTests.testMasterToggleOffBlocksEverything) was
    /// therefore silently zeroing the crawls another class was running at
    /// that instant — `shouldIndexSource` returned false and every
    /// `crawlLocalSource` emitted nothing. Snapshot/restore in
    /// setUp/tearDown cannot fix that: the write lands in a *different*
    /// process's store, and UserDefaults' per-process cache keeps serving
    /// the stale value long after the restore. Tests point this at a
    /// private per-test suite instead, which also stops `xcodebuild test`
    /// from mutating the developer's real Spotlight preferences.
    nonisolated(unsafe) static var defaults: UserDefaults = .appGroup

    private enum Keys {
        static let indexingDisabled = "spotlightIndexingDisabled"
        static let namesOnly = "spotlightNamesOnly"
        static let disabledSources = "spotlightDisabledSources"
        static let enabledEncryptedSources = "spotlightEnabledEncryptedSources"
        static let indexImageContents = "spotlightIndexImageContents"
    }

    /// Master switch: index files into Spotlight at all. DEFAULT ON.
    /// Turning this off purges everything Enter Space has indexed.
    static var indexingEnabled: Bool {
        get { !defaults.bool(forKey: Keys.indexingDisabled) }
        set {
            defaults.set(!newValue, forKey: Keys.indexingDisabled)
            postChange()
        }
    }

    /// "Names & details only": keep metadata indexing but never index file
    /// *content*. DEFAULT OFF (full content indexing is the default).
    static var namesOnly: Bool {
        get { defaults.bool(forKey: Keys.namesOnly) }
        set {
            defaults.set(newValue, forKey: Keys.namesOnly)
            postChange()
        }
    }

    /// "Index image contents": run the on-device visual extractor (Vision
    /// OCR + scene classification) over photos/videos when their bytes are
    /// already local (pinned mirrors, local folders, opened files) so media
    /// becomes findable by what's IN the picture. DEFAULT OFF — visual
    /// analysis is strictly opt-in. Ignored entirely in names-only mode.
    static var indexImageContents: Bool {
        get { defaults.bool(forKey: Keys.indexImageContents) }
        set {
            defaults.set(newValue, forKey: Keys.indexImageContents)
            postChange()
        }
    }

    /// Remote (storage source) names the user has opted out of indexing.
    static var disabledSources: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.disabledSources) ?? []) }
        set {
            defaults.set(Array(newValue).sorted(), forKey: Keys.disabledSources)
            postChange()
        }
    }

    /// Whether a given storage source should be indexed (master switch is
    /// checked separately by the index manager).
    static func isSourceEnabled(_ name: String) -> Bool {
        !disabledSources.contains(name)
    }

    static func setSource(_ name: String, enabled: Bool) {
        var set = disabledSources
        if enabled { set.remove(name) } else { set.insert(name) }
        disabledSources = set
    }

    /// Encrypted remotes the user has EXPLICITLY opted in to indexing.
    /// DEFAULT EMPTY: an encrypted remote is never indexed (no names, no
    /// metadata, no content) unless it appears here. Enforced by
    /// SpotlightIndexPolicy at the engine level.
    static var enabledEncryptedSources: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.enabledEncryptedSources) ?? []) }
        set {
            defaults.set(Array(newValue).sorted(), forKey: Keys.enabledEncryptedSources)
            postChange()
        }
    }

    static func isEncryptedSourceOptedIn(_ name: String) -> Bool {
        enabledEncryptedSources.contains(name)
    }

    static func setEncryptedSource(_ name: String, enabled: Bool) {
        var set = enabledEncryptedSources
        if enabled { set.insert(name) } else { set.remove(name) }
        enabledEncryptedSources = set
    }

    private static func postChange() {
        NotificationCenter.default.post(name: .spotlightIndexingSettingsChanged, object: nil)
    }
}
