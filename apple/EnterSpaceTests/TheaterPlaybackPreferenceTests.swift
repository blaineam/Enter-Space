//
//  TheaterPlaybackPreferenceTests.swift
//  EnterSpaceTests
//
//  The decision core of Theater's remembered audio / subtitle / speed choices:
//  what a user change merges into the stored preference (and what it must NOT
//  clobber), language-tag normalisation, and the capture log labels. The
//  AVPlayer-driven apply path is covered by the tvOS capture test against a
//  generated multi-audio fixture.
//

import XCTest
@testable import EnterSpace

@MainActor
final class TheaterPlaybackPreferenceTests: XCTestCase {

    private typealias Applier = TheaterPlaybackPreferenceApplier
    private typealias Snap = TheaterPlaybackPreferenceApplier.Snapshot
    private typealias Choice = TheaterPlaybackPreferenceApplier.AudioChoice

    private func fp(_ index: Int, count: Int = 3, name: String? = nil, track: Int? = nil) -> TheaterTrackFingerprint {
        TheaterTrackFingerprint(groupOptionIndex: index, optionDisplayName: name, groupOptionCount: count, trackID: track)
    }

    // MARK: updatedPreferences

    func testNothingChangedYieldsNil() {
        let base = Snap(audioSelection: Choice(language: "en"), audioTrack: Choice(language: "en"))
        XCTAssertNil(Applier.updatedPreferences(stored: nil, baseline: base, current: base))
        XCTAssertNil(Applier.updatedPreferences(stored: TheaterPlaybackPreferences(), baseline: Snap(), current: Snap()))
    }

    func testTaggedAudioChangeStoresLanguageAndClearsFingerprint() throws {
        var stored = TheaterPlaybackPreferences()
        stored.audioFingerprint = fp(1)
        let base = Snap(audioTrack: Choice(language: "en"))
        let cur = Snap(audioTrack: Choice(language: "ja", characteristics: ["public.accessibility.describes-video"]))
        let out = try XCTUnwrap(Applier.updatedPreferences(stored: stored, baseline: base, current: cur))
        XCTAssertEqual(out.audioLanguage, "ja")
        XCTAssertEqual(out.audioCharacteristics, ["public.accessibility.describes-video"])
        XCTAssertNil(out.audioFingerprint, "language supersedes a previous fingerprint")
    }

    func testUntaggedAudioChangeStoresFingerprintAndClearsLanguage() throws {
        var stored = TheaterPlaybackPreferences()
        stored.audioLanguage = "en"
        stored.audioCharacteristics = ["x"]
        let base = Snap(audioTrack: Choice(fingerprint: fp(0)))
        let cur = Snap(audioTrack: Choice(fingerprint: fp(2, name: "Commentary", track: 9)))
        let out = try XCTUnwrap(Applier.updatedPreferences(stored: stored, baseline: base, current: cur))
        XCTAssertNil(out.audioLanguage)
        XCTAssertTrue(out.audioCharacteristics.isEmpty)
        XCTAssertEqual(out.audioFingerprint?.groupOptionIndex, 2)
        XCTAssertEqual(out.audioFingerprint?.trackID, 9)
    }

    func testTracksChannelWinsWhenBothChannelsMove() throws {
        let base = Snap(audioSelection: Choice(language: "en"), audioTrack: Choice(language: "en"))
        let cur = Snap(audioSelection: Choice(language: "fr"), audioTrack: Choice(language: "de"))
        let out = try XCTUnwrap(Applier.updatedPreferences(stored: nil, baseline: base, current: cur))
        XCTAssertEqual(out.audioLanguage, "de")
    }

    func testIndeterminateTracksChannelFallsBackToSelectionChannel() throws {
        // HLS: no audio asset tracks, so only the selection channel exists.
        let base = Snap(audioSelection: Choice(language: "en"), audioTrack: nil)
        let cur = Snap(audioSelection: Choice(language: "es"), audioTrack: nil)
        XCTAssertEqual(try XCTUnwrap(Applier.updatedPreferences(stored: nil, baseline: base, current: cur)).audioLanguage, "es")
        // A track that becomes determinate only on one side is not a change.
        XCTAssertNil(Applier.updatedPreferences(stored: nil, baseline: Snap(audioTrack: nil), current: Snap(audioTrack: Choice(language: "en"))))
    }

    func testEmptyAudioChoiceChangesNothing() {
        let base = Snap(audioSelection: Choice(language: "en"))
        let cur = Snap(audioSelection: Choice())   // neither language nor fingerprint
        XCTAssertNil(Applier.updatedPreferences(stored: nil, baseline: base, current: cur))
    }

    func testSubtitleTransitions() throws {
        // Off -> language
        var out = try XCTUnwrap(Applier.updatedPreferences(
            stored: nil, baseline: Snap(),
            current: Snap(legibleOff: false, legibleLanguage: "en", legibleCharacteristics: ["sdh"])))
        XCTAssertFalse(out.legibleOff)
        XCTAssertEqual(out.legibleLanguage, "en")
        XCTAssertEqual(out.legibleCharacteristics, ["sdh"])
        XCTAssertNil(out.legibleFingerprint)

        // language -> untagged fingerprint
        let onBase = Snap(legibleOff: false, legibleLanguage: "en")
        out = try XCTUnwrap(Applier.updatedPreferences(
            stored: out, baseline: onBase,
            current: Snap(legibleOff: false, legibleFingerprint: fp(1, name: "Forced"))))
        XCTAssertNil(out.legibleLanguage)
        XCTAssertEqual(out.legibleFingerprint?.optionDisplayName, "Forced")
        XCTAssertTrue(out.legibleCharacteristics.isEmpty)

        // anything -> off wipes the stored subtitle choice
        out = try XCTUnwrap(Applier.updatedPreferences(
            stored: out, baseline: Snap(legibleOff: false, legibleFingerprint: fp(1)), current: Snap()))
        XCTAssertTrue(out.legibleOff)
        XCTAssertNil(out.legibleLanguage)
        XCTAssertNil(out.legibleFingerprint)
    }

    func testSubtitleOnWithNoIdentityIsNotPersisted() {
        // Subtitles turned on but neither a language nor a fingerprint resolved: nothing to store.
        XCTAssertNil(Applier.updatedPreferences(stored: nil, baseline: Snap(), current: Snap(legibleOff: false)))
    }

    func testRateChangeIsStoredAboveEpsilonAndOtherFieldsSurvive() throws {
        var stored = TheaterPlaybackPreferences()
        stored.audioLanguage = "ja"
        stored.legibleLanguage = "en"
        let out = try XCTUnwrap(Applier.updatedPreferences(stored: stored, baseline: Snap(rate: 1.0), current: Snap(rate: 1.5)))
        XCTAssertEqual(out.rate, 1.5)
        XCTAssertEqual(out.audioLanguage, "ja", "an unchanged field keeps its stored value")
        XCTAssertEqual(out.legibleLanguage, "en")
        XCTAssertNil(Applier.updatedPreferences(stored: stored, baseline: Snap(rate: 1.0), current: Snap(rate: 1.0004)))
        XCTAssertNil(Applier.updatedPreferences(stored: stored, baseline: Snap(rate: 1.0), current: Snap(rate: 0)), "a zero rate is never stored")
    }

    // MARK: Tags and labels

    func testUsableTrackLanguageTag() {
        XCTAssertEqual(Applier.usableTrackLanguageTag(extended: "en_US", code: nil), "en-us")
        XCTAssertEqual(Applier.usableTrackLanguageTag(extended: "und", code: "eng"), "en", "an undetermined extended tag falls through to the 3-letter code")
        XCTAssertEqual(Applier.usableTrackLanguageTag(extended: nil, code: "jpn"), "ja")
        XCTAssertEqual(Applier.usableTrackLanguageTag(extended: nil, code: "pt-BR"), "pt-br")
        XCTAssertNil(Applier.usableTrackLanguageTag(extended: "und", code: "und"))
        XCTAssertNil(Applier.usableTrackLanguageTag(extended: "", code: ""))
        XCTAssertNil(Applier.usableTrackLanguageTag(extended: nil, code: nil))
        XCTAssertEqual(Applier.usableTrackLanguageTag(extended: "UND-Latn", code: "fra"), "fr", "'und' with a script subtag is still undetermined")
    }

    func testCaptureLabelAndSnapshotDebug() {
        XCTAssertEqual(Applier.captureLabel(language: "ja", fingerprint: fp(0)), "ja")
        XCTAssertEqual(Applier.captureLabel(language: nil, fingerprint: fp(1, name: "Director")), "#2 \"Director\"")
        XCTAssertEqual(Applier.captureLabel(language: nil, fingerprint: fp(0, name: "")), "#1")
        XCTAssertEqual(Applier.captureLabel(language: nil, fingerprint: nil), "default")

        let snap = Snap(audioSelection: Choice(language: "en", characteristics: ["a", "b"]),
                        audioTrack: Choice(fingerprint: fp(1, count: 3, track: 7)),
                        legibleOff: false, legibleLanguage: "fr", legibleCharacteristics: ["sdh"], rate: 1.5)
        let text = Applier.snapshotDebug(snap)
        XCTAssertTrue(text.contains("sel=lang:en+a,b"))
        XCTAssertTrue(text.contains("trk=fp:#2/3id7"))
        XCTAssertTrue(text.contains("subs=fr+sdh"))
        XCTAssertTrue(text.contains("rate=1.5"))
        let blank = Applier.snapshotDebug(Snap(audioSelection: Choice()))
        XCTAssertTrue(blank.contains("sel=empty"))
        XCTAssertTrue(blank.contains("trk=nil"))
        XCTAssertTrue(blank.contains("subs=off"))
    }

    func testPreferencesRoundTripThroughStore() throws {
        // The merged preference is exactly what the watch store persists.
        let stores = TestSharedStores()
        defer { stores.uninstall() }
        let suite = "com.blainemiller.ReSpace.prefs-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let merged = try XCTUnwrap(Applier.updatedPreferences(
            stored: nil, baseline: Snap(), current: Snap(audioTrack: Choice(language: "ko"), rate: 2.0)))
        // (audioTrack is nil in baseline, so the tracks channel is indeterminate and nothing audio-wise changes; rate does.)
        XCTAssertEqual(merged.rate, 2.0)
        XCTAssertNil(merged.audioLanguage)
        let store = TheaterWatchStore(defaults: defaults)
        store.recordPlaybackPreferences(merged, scope: "movie:tmdb:1")
        XCTAssertEqual(TheaterWatchStore(defaults: defaults).resolvedPlaybackPreferences(scope: "movie:tmdb:1")?.rate, 2.0)
    }
}
