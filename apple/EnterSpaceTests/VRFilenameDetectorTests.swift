//
//  VRFilenameDetectorTests.swift
//  EnterSpaceTests
//
//  The gallery opens a video in the VR player purely from these filename tags,
//  so a wrong answer either hides a VR video's projection or warps a normal
//  video onto a sphere.
//

import XCTest
import MediaStream
@testable import EnterSpace

final class VRFilenameDetectorTests: XCTestCase {

    private func d(_ n: String) -> VRProjection? { VRFilenameDetector.detect(filename: n) }

    func testMonoProjections() {
        XCTAssertEqual(d("beach_360.mp4"), .equirectangular360)
        XCTAssertEqual(d("Beach-180.MOV"), .equirectangular180)
        XCTAssertEqual(d("concert.360.mkv"), .equirectangular360)
        XCTAssertEqual(d("walk_vr.mp4"), .equirectangular360)
    }

    func testStereoCompoundsPreferTheMoreSpecificProjection() {
        XCTAssertEqual(d("clip_LR_180.mp4"), .sbs180)
        XCTAssertEqual(d("clip_180_sbs.mp4"), .sbs180)
        XCTAssertEqual(d("clip_TB_180.mp4"), .tb180)
        XCTAssertEqual(d("clip_ou_180.mp4"), .tb180)
        XCTAssertEqual(d("clip_sbs.mp4"), .stereoscopicSBS)
        XCTAssertEqual(d("clip_tb.mp4"), .stereoscopicTB)
    }

    func testHalfAndFisheyeModes() {
        XCTAssertEqual(d("movie_hsbs.mkv"), .hsbs)
        XCTAssertEqual(d("movie_htb.mkv"), .htb)
        XCTAssertEqual(d("dive_fisheye.mp4"), .fisheye180)
        XCTAssertEqual(d("dive_fisheye_sbs.mp4"), .fisheyeSBS)
        XCTAssertEqual(d("dive_fisheye_tb.mp4"), .fisheyeTB)
    }

    func testTagFollowedByMoreTagsStillMatches() {
        XCTAssertEqual(d("trip_360_4k.mp4"), .equirectangular360)
    }

    func testNonVRAndNonVideoAreNil() {
        XCTAssertNil(d("holiday.mp4"))
        XCTAssertNil(d("my_tbone_steak.mp4"), "'_tb' inside a word is not a stereo tag")
        XCTAssertNil(d("panorama_360.jpg"), "images are never tagged as VR")
        XCTAssertNil(d("song_360.mp3"))
    }
}
