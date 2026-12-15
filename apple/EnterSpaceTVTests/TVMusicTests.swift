//
//  TVMusicTests.swift
//  EnterSpaceTVTests
//
//  The Music tab's rules, the slideshow music choices, and the volume duck.
//  A wrong one here is heard, not seen: music that covers a video's sound,
//  never comes back, or stops a song the user had put on themself.
//

import Foundation
import Testing
@testable import EnterSpaceTV

@MainActor
struct TVMusicTests {

    private func track(_ title: String, artist: String = "Harbor Lights", album: String = "Low Tide",
                       number: Int? = nil, year: Int? = nil, duration: Double? = 180) -> MusicTrack {
        let path = "Music/\(artist)/\(album)/\(title).mp3"
        return MusicTrack(id: MusicTrack.makeID(remote: "nas", path: path), remote: "nas", path: path,
                          title: title, artist: artist, album: album, albumArtist: artist,
                          trackNumber: number, discNumber: 1, year: year, duration: duration, size: 1)
    }

    private var index: MusicLibraryIndex {
        MusicLibraryGrouping.build([
            track("Salt Air", number: 2, year: 2019), track("Breakwater", number: 1, year: 2019),
            track("Wake", album: "Night Ferry", number: 1, year: 2022),
            track("Meadowlark", artist: "Juniper Row", album: "Field Notes", number: 1),
        ])
    }

    // MARK: Tab state

    @Test func thePlaceholderFollowsWhatTheLibraryIsDoing() {
        func state(songs: Bool = false, loaded: Bool = true, sources: Bool = true, scanning: Bool = false,
                   message: String = "", failed: Bool = false) -> TVMusicLogic.Placeholder {
            TVMusicLogic.placeholder(hasSongs: songs, hasLoaded: loaded, hasSources: sources,
                                     isScanning: scanning, scanMessage: message, scanFailed: failed)
        }
        #expect(state(songs: true, scanning: true) == .none, "songs stay on screen during a rescan")
        #expect(state(loaded: false) == .loading)
        #expect(state(sources: false) == .noFolders)
        #expect(state(scanning: true, message: "Reading songs 3 of 9") == .scanning(message: "Reading songs 3 of 9"))
        #expect(state(message: "Couldn't reach nas.", failed: true) == .failed(message: "Couldn't reach nas."))
        #expect(state() == .empty)
    }

    @Test func theTVScansOnlyWhenItHasFoldersAndNoIndex() {
        func scans(loaded: Bool = true, sources: Bool = true, songs: Bool = false, scanning: Bool = false) -> Bool {
            TVMusicLogic.shouldScanOnAppear(hasLoaded: loaded, hasSources: sources, hasSongs: songs, isScanning: scanning)
        }
        #expect(scans())
        #expect(!scans(songs: true), "an existing index is used as it is")
        #expect(!scans(sources: false))
        #expect(!scans(loaded: false), "the saved index has not been read yet")
        #expect(!scans(scanning: true))
    }

    // MARK: Text

    @Test func timesReadAsMinutesAndSeconds() {
        #expect(TVMusicLogic.time(0) == "0:00")
        #expect(TVMusicLogic.time(185.9) == "3:05")
        #expect(TVMusicLogic.time(3723) == "1:02:03")
        #expect(TVMusicLogic.time(nil) == "--:--")
        #expect(TVMusicLogic.time(.nan) == "--:--")
        #expect(TVMusicLogic.time(-4) == "--:--")
    }

    @Test func progressAndSkipsStayInsideTheSong() {
        #expect(TVMusicLogic.progress(current: 30, duration: 120) == 0.25)
        #expect(TVMusicLogic.progress(current: 500, duration: 120) == 1)
        #expect(TVMusicLogic.progress(current: 10, duration: 0) == 0)
        #expect(TVMusicLogic.progress(current: 10, duration: .nan) == 0)
        #expect(TVMusicLogic.seekTarget(current: 10, delta: -15, duration: 200) == 0)
        #expect(TVMusicLogic.seekTarget(current: 190, delta: 30, duration: 200) == 200)
        #expect(TVMusicLogic.seekTarget(current: 50, delta: 30, duration: 200) == 80)
        #expect(TVMusicLogic.seekTarget(current: 50, delta: 30, duration: 0) == 80, "unknown length does not clamp")
    }

    @Test func albumAndArtistLinesDescribeTheirContents() throws {
        let library = index
        let lowTide = try #require(library.albums.first { $0.title == "Low Tide" })
        #expect(TVMusicLogic.albumSubtitle(lowTide) == "Harbor Lights · 2019")
        #expect(TVMusicLogic.albumDetail(lowTide) == "2 songs · 6 min")
        let fieldNotes = try #require(library.albums.first { $0.title == "Field Notes" })
        #expect(TVMusicLogic.albumSubtitle(fieldNotes) == "Juniper Row", "no year, no separator")
        #expect(TVMusicLogic.albumDetail(fieldNotes) == "1 song · 3 min")
        let harbor = try #require(library.artists.first { $0.name == "Harbor Lights" })
        #expect(TVMusicLogic.artistSubtitle(harbor) == "2 albums · 3 songs")
        #expect(TVMusicLogic.songSubtitle(track("X")) == "Harbor Lights — Low Tide")
        var bare = track("X")
        bare.artist = " "
        bare.album = nil
        #expect(TVMusicLogic.songSubtitle(bare) == "")
    }

    @Test func theQueuePositionCountsFromOne() {
        let queue = [track("A"), track("B"), track("C")]
        #expect(TVMusicLogic.queuePosition(of: queue[1], in: queue) == "2 of 3")
        #expect(TVMusicLogic.queuePosition(of: nil, in: queue) == nil)
        #expect(TVMusicLogic.queuePosition(of: track("Z"), in: queue) == nil)
    }

    // MARK: Slideshow music

    @Test func slideshowChoicesAreOffShuffleThenEveryAlbum() {
        #expect(TVSlideshowMusic.choices(in: .empty).map(\.selection) == [.off], "an empty library offers Off only")
        let library = index
        let choices = TVSlideshowMusic.choices(in: library)
        #expect(choices.map(\.title) == ["Off", "Shuffle All Songs", "Field Notes", "Low Tide", "Night Ferry"])
        #expect(choices[1].subtitle == "4 songs")
        #expect(choices[3].subtitle == "Harbor Lights")
        #expect(Set(choices.map(\.id)).count == choices.count, "every row is distinct")
    }

    @Test func aSlideshowSelectionResolvesToItsSongs() throws {
        let library = index
        let lowTide = try #require(library.albums.first { $0.title == "Low Tide" })
        let harbor = try #require(library.artists.first { $0.name == "Harbor Lights" })
        #expect(TVSlideshowMusic.tracks(for: .off, in: library).isEmpty)
        #expect(TVSlideshowMusic.tracks(for: .shuffleLibrary, in: library).count == 4)
        #expect(TVSlideshowMusic.tracks(for: .album(id: lowTide.id), in: library).map(\.title) == ["Breakwater", "Salt Air"],
                "an album plays in album order")
        #expect(TVSlideshowMusic.tracks(for: .artist(id: harbor.id), in: library).count == 3)
        #expect(TVSlideshowMusic.tracks(for: .album(id: "gone"), in: library).isEmpty,
                "an album that left the library plays nothing")
        #expect(TVSlideshowMusic.shuffles(.shuffleLibrary) && TVSlideshowMusic.shuffles(.artist(id: harbor.id)))
        #expect(!TVSlideshowMusic.shuffles(.album(id: lowTide.id)) && !TVSlideshowMusic.shuffles(.off))
        #expect(TVSlideshowMusic.title(for: .album(id: lowTide.id), in: library) == "Low Tide")
        #expect(TVSlideshowMusic.title(for: .album(id: "gone"), in: library) == "Off")
    }

    @Test func theSlideshowChoiceIsRemembered() throws {
        let name = "tv-music-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(TVSlideshowMusic.storedSelection(in: defaults) == .off, "off until the user chooses")
        for selection in [TVSlideshowMusicSelection.shuffleLibrary, .album(id: "a\u{1}b"), .artist(id: "x"), .off] {
            TVSlideshowMusic.store(selection, in: defaults)
            #expect(TVSlideshowMusic.storedSelection(in: defaults) == selection)
        }
    }

    // MARK: Ducking

    @Test func aRampEasesBetweenItsEnds() {
        let ramp = TVMusicVolumeRamp(from: 1, to: 0, duration: 2)
        #expect(ramp.volume(atElapsed: 0) == 1)
        #expect(ramp.volume(atElapsed: 1) == 0.5)
        #expect(ramp.volume(atElapsed: 2) == 0)
        #expect(ramp.volume(atElapsed: 9) == 0)
        #expect(ramp.volume(atElapsed: 0.2) > 0.9, "slow start")
        #expect(!ramp.isFinished(atElapsed: 1.99) && ramp.isFinished(atElapsed: 2))
        #expect(TVMusicVolumeRamp(from: 0.3, to: 0.3, duration: 0).volume(atElapsed: 0) == 0.3)
    }

    @Test func duckingIsFastAndRestoringIsSlow() {
        let down = TVMusicDucking.ramp(from: 1, ducked: true)
        #expect(down.to == TVMusicDucking.duckedVolume && down.duration == TVMusicDucking.duckDuration)
        #expect(TVMusicDucking.duckedVolume > 0 && TVMusicDucking.duckedVolume <= 0.05, "almost silent, not muted")
        let up = TVMusicDucking.ramp(from: TVMusicDucking.duckedVolume, ducked: false)
        #expect(up.to == 1 && up.duration == TVMusicDucking.restoreDuration)
        #expect(up.duration >= 4 * down.duration)
        let partial = TVMusicDucking.ramp(from: 0.52, ducked: false)
        #expect(abs(partial.duration - TVMusicDucking.restoreDuration / 2) < 0.01,
                "a restore that starts half-way takes half the time")
        #expect(TVMusicDucking.ramp(from: 1, ducked: false).duration == 0, "already there")
    }

    @Test func theDuckerLowersTheMusicAndBringsItBack() async {
        var sent: [Float] = []
        let ducker = TVMusicDucker(apply: { sent.append($0) }, sleep: { _ in await Task.yield() })
        #expect(ducker.volume == 1 && !ducker.isDucked)

        ducker.duck(for: "slideshow")
        #expect(ducker.isDucked)
        await ducker.awaitRamp()
        #expect(ducker.volume == TVMusicDucking.duckedVolume)
        #expect(sent.count > 5, "the volume moves in steps, not at once")
        #expect(zip(sent, sent.dropFirst()).allSatisfy { $0 >= $1 }, "down only")

        sent = []
        ducker.restore(for: "slideshow")
        #expect(!ducker.isDucked)
        await ducker.awaitRamp()
        #expect(ducker.volume == 1)
        #expect(sent.count > 30, "the way back up is gradual")
        #expect(zip(sent, sent.dropFirst()).allSatisfy { $0 <= $1 }, "up only")
    }

    @Test func theMusicStaysDownUntilTheLastCallerLetsGo() async {
        let ducker = TVMusicDucker(apply: { _ in }, sleep: { _ in await Task.yield() })
        ducker.duck(for: "slideshow")
        ducker.duck(for: "slideshow")
        ducker.duck(for: "preview")
        await ducker.awaitRamp()
        ducker.restore(for: "slideshow")
        await ducker.awaitRamp()
        #expect(ducker.isDucked && ducker.volume == TVMusicDucking.duckedVolume, "another caller still needs quiet")
        ducker.restore(for: "preview")
        await ducker.awaitRamp()
        #expect(!ducker.isDucked && ducker.volume == 1)
        ducker.restore(for: "never-ducked")
        await ducker.awaitRamp()
        #expect(ducker.volume == 1)
    }

    @Test func aVideoThatStartsDuringTheRestoreTakesTheMusicBackDown() async {
        var steps = 0
        let ducker = TVMusicDucker(apply: { _ in }, sleep: { _ in
            steps += 1
            await Task.yield()
        })
        ducker.duck(for: "slideshow")
        await ducker.awaitRamp()
        ducker.restore(for: "slideshow")
        while steps < 30 { await Task.yield() }
        let midway = ducker.volume
        #expect(midway > TVMusicDucking.duckedVolume && midway < 1, "caught part-way up")
        ducker.duck(for: "slideshow")
        await ducker.awaitRamp()
        #expect(ducker.volume == TVMusicDucking.duckedVolume)
    }

    @Test func aSongThatStartsWhileDuckedStartsQuiet() async {
        var last: Float = 1
        let ducker = TVMusicDucker(apply: { last = $0 }, sleep: { _ in await Task.yield() })
        ducker.duck(for: "slideshow")
        await ducker.awaitRamp()
        last = 1   // a new player arrives at full volume
        ducker.reapply()
        #expect(last == TVMusicDucking.duckedVolume)
    }

    // MARK: Folder list from the user's other devices

    @Test func aRoamedFolderListBecomesLocalSources() {
        let sources = MusicLibrary.sources(fromRoamed: [
            .init(remote: "nas", path: "/Music/"), .init(remote: "nas", path: "Music"),
            .init(remote: "b2", path: ""), .init(remote: "", path: "x"),
        ])
        #expect(sources == [MusicSource(remote: "nas", path: "Music"), MusicSource(remote: "b2", path: "")],
                "slashes are trimmed, the same folder is listed once, a nameless remote is dropped")
    }

    @Test func theDemoLibrarySortsIntoArtistsAlbumsAndSongs() {
        let library = MusicLibraryGrouping.build(MusicDemoLibrary.tracks(remote: "Media Library", root: "Music"))
        #expect(library.artists.map(\.name) == ["Harbor Lights", "Juniper Row", "The Paper Kites Club"])
        #expect(library.albums.map(\.title) == ["Field Notes", "Low Tide", "Night Ferry", "Small Hours"])
        #expect(library.songs.count == 17)
        #expect(library.albums.first { $0.title == "Low Tide" }?.tracks.first?.title == "Breakwater")
    }
}
