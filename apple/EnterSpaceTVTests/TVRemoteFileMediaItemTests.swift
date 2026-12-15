//
//  TVRemoteFileMediaItemTests.swift
//  EnterSpaceTVTests
//
//  The Apple TV gallery picks the player (video / audio / animated / still)
//  and the loopback path for each remote file from TVRemoteFileMediaItem's
//  init. A wrong type sends a video to the image viewer; a wrong path 404s
//  every file in a sub-folder.
//

import Testing
import MediaStream
@testable import EnterSpaceTV

@MainActor
struct TVRemoteFileMediaItemTests {

    private func item(_ name: String, base: String = "/Movies", confirmed: Bool = false) -> TVRemoteFileMediaItem {
        let file = RemoteFile(path: name, name: name, size: 42, mimeType: "", modTime: "2026-01-01T00:00:00Z", isDir: false)
        return TVRemoteFileMediaItem(remote: "nas", file: file, basePath: base, hasConfirmedAnimation: confirmed)
    }

    @Test func classifiesByExtensionCaseInsensitively() {
        #expect(item("Film.MKV").type == .video)
        #expect(item("clip.3g2").type == .video)
        #expect(item("song.FLAC").type == .audio)
        #expect(item("ring.m4r").type == .audio)
        #expect(item("loop.gif").type == .animatedImage)
        #expect(item("photo.jpg").type == .image)
        #expect(item("README").type == .image, "unknown extensions fall back to the still viewer")
    }

    @Test func webpAndHeicAreAnimatedOnlyWhenConfirmed() {
        #expect(item("sticker.webp").type == .image)
        #expect(item("sticker.webp", confirmed: true).type == .animatedImage)
        #expect(item("live.HEIC", confirmed: true).type == .animatedImage)
        #expect(item("photo.jpg", confirmed: true).type == .image, "confirmation never promotes a JPEG")
    }

    @Test func remotePathJoinsBaseWithoutLeadingSlash() {
        #expect(item("a.mp4", base: "/Movies/2025").remotePath == "Movies/2025/a.mp4")
        #expect(item("a.mp4", base: "Movies").remotePath == "Movies/a.mp4")
        #expect(item("a.mp4", base: "/").remotePath == "a.mp4")
        #expect(item("a.mp4", base: "").remotePath == "a.mp4")
    }

    @Test func carriesFileMetadata() {
        let i = item("Film.mkv")
        #expect(i.filename == "Film.mkv")
        #expect(i.fileSize == 42)
        #expect(i.remote == "nas")
        #expect(i.sourceURL == nil, "only animated images expose a direct source URL")
    }
}
