//
//  FileInfoViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the Get Info sheet for each kind of target: a local JPEG with EXIF,
//  a local movie and audio files (generated, tiny), a folder whose size is
//  calculated on load, plain documents, and remote targets pointing at a
//  dead loopback RC port (so the remote fetch paths run and fail fast). No GPS
//  is embedded in any hosted file: a location would trigger a real reverse
//  geocode over the network. The sheet's accessibility tree is not built for an
//  off-screen window, so what is observed is the view tree growing as the
//  load lands; the extracted values themselves are asserted in
//  FileInfoLogicTests.
//

import AVFoundation
import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class FileInfoViewHostingTests: FileViewsHostingCase {

    private func sheet(_ target: FileInfoTarget) -> some View {
        FileInfoView(target: target)
            .defaultAppStorage(stores.defaults)
    }

    private func remote(_ name: String, mime: String = "", isDir: Bool = false, size: Int64 = 2_048,
                        modTime: String = "2026-03-14T09:26:53Z") -> FileInfoTarget {
        FileInfoTarget.forRemoteFile(
            RemoteFile(path: name, name: name, size: size, mimeType: mime, modTime: modTime, isDir: isDir),
            remote: "zz_qa_remote", fullPath: "Photos/\(name)")
    }

    // MARK: Targets

    func testLocalTargetReadsSizeKindAndModificationTime() throws {
        let url = try write("note.txt", "hello")
        let target = try XCTUnwrap(FileInfoTarget.forLocalFile(url: url))
        XCTAssertEqual(target.name, "note.txt")
        XCTAssertEqual(target.size, 5)
        XCTAssertFalse(target.isDir)
        XCTAssertFalse(target.isRemote)
        XCTAssertNil(target.remoteName)
        XCTAssertEqual(target.mimeType, "text/plain")
        XCTAssertFalse(target.modTime.isEmpty)
        try mkdir("folder")
        XCTAssertEqual(FileInfoTarget.forLocalFile(url: tree.appendingPathComponent("folder"))?.isDir, true)
        XCTAssertNil(FileInfoTarget.forLocalFile(url: tree.appendingPathComponent("missing")))
    }

    func testRemoteTargetCarriesTheRemoteAndFullPath() {
        let target = remote("pic.jpg", mime: "image/jpeg")
        XCTAssertTrue(target.isRemote)
        XCTAssertEqual(target.remoteName, "zz_qa_remote")
        XCTAssertEqual(target.path, "Photos/pic.jpg")
        XCTAssertNotEqual(target.id, remote("pic.jpg", mime: "image/jpeg").id)
    }

    // MARK: Local files

    /// Renders the sheet, lets its load task finish, and reports how many views it grew by.
    private func renderGrowth(_ target: FileInfoTarget, calculate: Bool = false, settleFor: TimeInterval = 2.0,
                              expectGrowth: Bool = false) async -> (Int, Int, Bool) {
        let host = Hosted(FileInfoView(target: target, calculatesSizeOnLoad: calculate).defaultAppStorage(stores.defaults), size: hostSize)
        defer { host.tearDown() }
        let before = host.viewCount
        if expectGrowth { _ = await waitForGrowth(host, from: before) }
        await settle(settleFor)
        host.layout()
        return (before, host.viewCount, host.didRender)
    }

    func testLocalJPEGLoadsItsImageDetailsAndPreview() async throws {
        let url = tree.appendingPathComponent("cam.jpg")
        try FileInfoFixtures.jpeg(width: 24, height: 12, properties: FileInfoFixtures.cameraProperties).write(to: url)
        let (before, after, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: url)), expectGrowth: true)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before, "EXIF rows and the thumbnail are added once loaded")
    }

    func testLocalMovieLoadsVideoDetailsAndAPlayer() async throws {
        let url = tree.appendingPathComponent("clip.mov")
        try MediaFixtures.writeBlocksClip(to: url)
        let (before, after, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: url)), settleFor: 1, expectGrowth: true)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testLocalAudioLoadsTagsAndTheCustomPlayer() async throws {
        let url = tree.appendingPathComponent("song.mp3")
        try FileInfoFixtures.mp3(title: "Fixture Song", artist: "The Fixtures", album: "Greatest Tests").write(to: url)
        let (before, after, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: url)), settleFor: 1, expectGrowth: true)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testLocalWavLoadsItsSampleRate() async throws {
        let url = tree.appendingPathComponent("tone.wav")
        try FileInfoFixtures.wav().write(to: url)
        let (before, after, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: url)), settleFor: 1, expectGrowth: true)
        XCTAssertTrue(rendered)
        XCTAssertGreaterThan(after, before)
    }

    func testPlainDocumentShowsGeneralLocationAndTypeSections() async throws {
        let url = try write("readme.md", "# hi")
        let (_, _, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: url)), settleFor: 0.6)
        XCTAssertTrue(rendered)
    }

    func testFolderSizeIsCalculatedWhenAsked() async throws {
        try write("a.bin", String(repeating: "a", count: 1_000))
        try write("sub/b.bin", String(repeating: "b", count: 2_000))
        let (_, _, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: tree)), calculate: true, settleFor: 1.5)
        XCTAssertTrue(rendered)
    }

    func testFolderWithoutAutoCalculationOffersTheButton() async throws {
        let (_, _, rendered) = await renderGrowth(try XCTUnwrap(FileInfoTarget.forLocalFile(url: tree)), settleFor: 0.5)
        XCTAssertTrue(rendered)
    }

    // MARK: Remote files (dead RC port)

    func testRemoteImageFailsToFetchButStillRenders() async throws {
        let (_, _, rendered) = await renderGrowth(remote("pic.jpg", mime: "image/jpeg"), settleFor: 1.5)
        XCTAssertTrue(rendered)
    }

    func testRemoteVideoAndAudioRenderTheirLoadingStates() async throws {
        for (name, mime) in [("clip.mp4", "video/mp4"), ("song.flac", "audio/flac")] {
            let (_, _, rendered) = await renderGrowth(remote(name, mime: mime), settleFor: 1.0)
            XCTAssertTrue(rendered, name)
        }
    }

    func testRemoteFolderCalculateReportsNothingWhenTheServerIsDown() async throws {
        let (_, _, rendered) = await renderGrowth(remote("Albums", isDir: true), calculate: true, settleFor: 1.5)
        XCTAssertTrue(rendered)
    }

    func testRemoteFileWithoutModTimeOrMimeRenders() async throws {
        let (_, _, rendered) = await renderGrowth(remote("mystery", modTime: ""), settleFor: 0.5)
        XCTAssertTrue(rendered)
    }
}
