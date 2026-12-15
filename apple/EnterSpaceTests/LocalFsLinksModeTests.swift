//
//  LocalFsLinksModeTests.swift
//  EnterSpaceTests
//
//  How a local source/destination is handed to rclone, and why symlink options
//  are pinned on the Fs rather than in the RC `_config` block.
//
//  rclone backend/local/local.go:
//      FollowSymlinks    bool `config:"copy_links"`
//      TranslateSymlinks bool `config:"links"`
//      SkipSymlinks      bool `config:"skip_links"`
//  all `NoPrefix: true`, so the process-wide RCLONE_COPY_LINKS=true that
//  EnterSpaceShared/rclone/rclone.go sets turns copy_links on for every local
//  Fs. NewFs then rejects the pair:
//      if ci.Links { opt.TranslateSymlinks = true }
//      if opt.TranslateSymlinks && opt.FollowSymlinks { return errLinksAndCopyLinks }
//  `ci` is what `_config` writes; `opt` is the backend. Sending
//  {"Links": true, "CopyLinks": false} therefore set the first half and left
//  the env-driven second half on, and the job died at Fs creation having
//  transferred nothing — while being reported as a completed backup.
//

import XCTest
@testable import EnterSpace

final class LocalFsLinksModeTests: XCTestCase {

    private let path = "/Users/test/Library/Mobile Documents"

    private func fs(_ mode: ScheduledSync.LinksMode) -> String {
        ScheduledSyncManager.localFsString(path: path, linksMode: mode)
    }

    // MARK: - The regression

    /// .preserve is what BOTH backup templates set, so this is the case that
    /// silently disabled every Home and iCloud Drive backup.
    func testPreservePinsCopyLinksOffOnTheBackend() {
        let s = fs(.preserve)
        XCTAssertTrue(s.hasPrefix(":local,"), "must be a connection string, got \(s)")
        XCTAssertTrue(s.contains("copy_links=false"), s)
        XCTAssertTrue(s.contains("links=true"), s)
        XCTAssertTrue(s.contains("skip_links=false"), s)
        XCTAssertTrue(s.hasSuffix(":\(path)"), s)
    }

    func testFollowPinsCopyLinksOn() {
        let s = fs(.follow)
        XCTAssertTrue(s.contains("copy_links=true"), s)
        XCTAssertTrue(s.contains("links=false"), s)
    }

    func testSkipPinsSkipLinksOn() {
        let s = fs(.skip)
        XCTAssertTrue(s.contains("skip_links=true"), s)
        XCTAssertTrue(s.contains("copy_links=false"), s)
        XCTAssertTrue(s.contains("links=false"), s)
    }

    /// Exactly one of the three is ever true — enabling two is precisely the
    /// pairing rclone rejects outright.
    ///
    /// Compares whole option tokens, not substrings: "links=true" is a
    /// substring of both "copy_links=true" and "skip_links=true", so a
    /// `contains` check reports two winners for .follow and .skip and fails a
    /// correct implementation.
    func testExactlyOneModeIsEnabled() {
        for mode: ScheduledSync.LinksMode in [.preserve, .follow, .skip] {
            let s = fs(mode)
            // ":local,<opts>:<path>" — take the options segment only.
            let optionsSegment = s.dropFirst(":local,".count).prefix(while: { $0 != ":" })
            let tokens = optionsSegment.split(separator: ",").map(String.init)
            let enabled = tokens.filter { $0.hasSuffix("=true") }
            XCTAssertEqual(enabled.count, 1, "\(mode) enabled \(enabled) in \(s)")
            XCTAssertEqual(tokens.count, 3, "all three must be stated explicitly: \(tokens)")
        }
    }

    // MARK: - Leave migrated syncs alone

    /// Syncs created before linksMode existed have run under the global
    /// copy-links their whole life. Pinning anything would change what their
    /// backups contain, so they stay a bare path.
    func testRcloneDefaultIsLeftAsABarePath() {
        XCTAssertEqual(fs(.rcloneDefault), path)
    }

    // MARK: - Shape

    /// The path must survive verbatim — spaces, apostrophes and `~` all appear
    /// in real ubiquity container paths.
    func testPathWithSpacesAndTildesSurvivesVerbatim() {
        let awkward = "/Users/test/Library/Mobile Documents/iCloud~com~example~App/My Stuff"
        let s = ScheduledSyncManager.localFsString(path: awkward, linksMode: .preserve)
        XCTAssertTrue(s.hasSuffix(":\(awkward)"), s)
    }

    /// Only the FIRST colon-delimited segment is options; the path keeps its own.
    func testOptionsSegmentIsSeparatedFromThePath() {
        let s = fs(.preserve)
        let head = s.dropFirst(1).prefix(while: { $0 != ":" })   // after leading ':'
        XCTAssertTrue(head.hasPrefix("local,"), String(head))
        XCTAssertFalse(head.contains("/"), "options segment must not swallow the path: \(head)")
    }
}
