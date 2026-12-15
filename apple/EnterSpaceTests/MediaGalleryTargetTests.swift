//
//  MediaGalleryTargetTests.swift
//  EnterSpaceTests
//
//  The value a gallery window / sheet is opened with, and the local-file
//  media item's type detection and caption. No thumbnails or disk caches are
//  touched — only constructors and pure properties.
//

import XCTest
import MediaStream
@testable import EnterSpace

final class MediaGalleryTargetTests: XCTestCase {

    func testLocalFactoryDefaultsAndTitleFallback() {
        let t = MediaGalleryTarget.local(folderPath: "/tmp/photos", title: "")
        XCTAssertFalse(t.isRemote)
        XCTAssertEqual(t.localFolderPath, "/tmp/photos")
        XCTAssertEqual(t.windowTitle, "Media Gallery", "an empty title falls back")
        XCTAssertNil(t.remoteName)
        XCTAssertNil(t.prebuiltEntries)
        XCTAssertNil(t.comicSessionID)
        let named = MediaGalleryTarget.local(folderPath: "/x", title: "Trip", initialFile: "a.jpg",
                                             orderedFileNames: ["b.jpg", "a.jpg"], cleanupPath: "/tmp/c")
        XCTAssertEqual(named.windowTitle, "Trip")
        XCTAssertEqual(named.initialFileName, "a.jpg")
        XCTAssertEqual(named.orderedFileNames, ["b.jpg", "a.jpg"])
        XCTAssertEqual(named.cleanupPath, "/tmp/c")
        XCTAssertNotEqual(named.id, t.id, "every target is a distinct window identity")
    }

    func testRemoteFactoryCarriesSortAndBase64Options() {
        let t = MediaGalleryTarget.remote(name: "R", path: "Photos", title: "P", initialFile: "z.png",
                                          sortOrderRaw: "date", sortAscending: false, decodeBase64Names: true,
                                          orderedFileNames: ["z.png"])
        XCTAssertTrue(t.isRemote)
        XCTAssertEqual(t.remoteName, "R")
        XCTAssertEqual(t.remotePath, "Photos")
        XCTAssertEqual(t.sortOrderRaw, "date")
        XCTAssertEqual(t.sortAscending, false)
        XCTAssertEqual(t.decodeBase64Names, true)
        XCTAssertNil(t.localFolderPath)
        let plain = MediaGalleryTarget.remote(name: "R", path: "", title: "")
        XCTAssertEqual(plain.decodeBase64Names, false)
        XCTAssertEqual(plain.windowTitle, "Media Gallery")
    }

    func testRemoteSearchTargetSkipsFolderListing() {
        let entries = [
            MediaGalleryTarget.GalleryEntry(path: "A/1.jpg", name: "1.jpg", size: 5, modTime: "2024-01-01T00:00:00Z", mimeType: "image/jpeg"),
            MediaGalleryTarget.GalleryEntry(path: "B/2.jpg", name: "2.jpg", size: 6, modTime: "2024-01-02T00:00:00Z", mimeType: "image/jpeg"),
        ]
        let t = MediaGalleryTarget.remoteSearch(name: "R", title: "Results", initialFile: "2.jpg", decodeBase64Names: false, entries: entries)
        XCTAssertTrue(t.isRemote)
        XCTAssertNil(t.remotePath, "a cross-folder result set has no single folder")
        XCTAssertEqual(t.prebuiltEntries, entries)
        XCTAssertEqual(t.initialFileName, "2.jpg")
    }

    func testTargetsAreHashableAndCodableForWindowGroup() throws {
        let t = MediaGalleryTarget.remote(name: "R", path: "P", title: "T", sortOrderRaw: "size", sortAscending: true)
        let back = try JSONDecoder().decode(MediaGalleryTarget.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
        XCTAssertEqual(Set([t, back]).count, 1)
        // Older persisted targets lacked the optional fields entirely.
        let legacy = Data("""
        {"id":"\(UUID().uuidString)","isRemote":false,"localFolderPath":"/x","windowTitle":"Old"}
        """.utf8)
        let old = try JSONDecoder().decode(MediaGalleryTarget.self, from: legacy)
        XCTAssertEqual(old.windowTitle, "Old")
        XCTAssertNil(old.sortOrderRaw)
        XCTAssertNil(old.orderedFileNames)
    }

    // MARK: Local media item

    func testLocalItemClassifiesByExtension() {
        let dir = URL(fileURLWithPath: "/nonexistent")
        let video = LocalFileMediaItem(url: dir.appendingPathComponent("a.mp4"), filename: "a.mp4", size: 10, modificationDate: Date())
        XCTAssertEqual(video.type, .video)
        let photo = LocalFileMediaItem(url: dir.appendingPathComponent("a.jpg"), filename: "a.jpg", size: 10, modificationDate: Date())
        XCTAssertEqual(photo.type, .image)
        XCTAssertNil(photo.sourceURL, "only animated images expose a source URL")
        // A .gif that is not actually animated (missing/garbage file) is a still.
        let gif = LocalFileMediaItem(url: dir.appendingPathComponent("a.gif"), filename: "a.gif", size: 10, modificationDate: Date())
        XCTAssertEqual(gif.type, .image)
        XCTAssertEqual(video.sensitiveGateKey, "gallery:/nonexistent/a.mp4")
    }

    func testLocalItemCaptionVideoURLAndShareable() async {
        let url = URL(fileURLWithPath: "/nonexistent/clip.mov")
        let item = LocalFileMediaItem(url: url, filename: "clip.mov", size: 2048, modificationDate: Date(timeIntervalSince1970: 0))
        let caption = await item.getCaption()
        XCTAssertTrue(caption?.hasPrefix("clip.mov\n") ?? false)
        XCTAssertEqual(caption?.split(separator: "\n").count, 3, "name, date, size")
        let video = await item.loadVideoURL()
        XCTAssertEqual(video, url)
        let shareable = await item.getShareableItem() as? URL
        XCTAssertEqual(shareable, url)
        let img = LocalFileMediaItem(url: URL(fileURLWithPath: "/nonexistent/a.jpg"), filename: "a.jpg", size: 1, modificationDate: Date())
        let none = await img.loadVideoURL()
        XCTAssertNil(none)
        let missing = await img.loadImage()
        XCTAssertNil(missing, "a missing file yields no image rather than a crash")
        let thumb = await img.loadThumbnail(targetSize: 64)
        XCTAssertNil(thumb)
        let audio = await img.hasAudioTrack()
        XCTAssertFalse(audio, "stills never have an audio track")
        let anim = await img.getAnimatedImageDuration()
        XCTAssertNil(anim)
        let vid = await img.getVideoDuration()
        XCTAssertNil(vid)
    }
}
