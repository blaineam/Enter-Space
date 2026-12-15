//
//  DefaultSyncExcludesTests.swift
//  EnterSpaceTests
//
//  Guards the default exclusion set against the incident that produced it.
//
//  2026-08-13: a home-rooted backup uploaded 411 GB of macOS NSItemProvider
//  staging — 39,013 of 40,718 files in one log window — because nothing
//  excluded `~/Library/Containers/*/Data/tmp/`. Each staging directory has a
//  fresh random name, so every share re-uploaded the same ~200 GB under a new
//  path as brand-new content.
//
//  Both halves matter equally and are tested as such. Too narrow and the junk
//  comes back; too broad and a backup silently drops data someone is relying on
//  being there — which is the worse failure, because you don't find out until
//  you need the file back.
//
//  Hermetic: pure string matching, no filesystem, no network.
//

import XCTest
@testable import EnterSpace

final class DefaultSyncExcludesTests: XCTestCase {

    // MARK: - What must be excluded

    /// The exact path from the rclone log that cost 411 GB.
    func testExcludesTheStagingPathFromTheIncident() {
        let culprit = "Library/Containers/com.blaineam.Ari/Data/tmp/TemporaryItems/"
            + ".com.apple.Foundation.NSItemProvider.TJuHh6/Apps/Haven/.claude/worktrees/x/"
            + "apple/HavenFFI.xcframework/ios-arm64-maccatalyst/Headers/haven_ffiFFI.h"
        XCTAssertTrue(DefaultSyncExcludes.matches(culprit),
                      "the path that caused the incident must not be backed up")
    }

    func testExcludesAppContainerScratch() {
        for path in [
            "Library/Containers/com.example.App/Data/tmp/anything.txt",
            "Library/Containers/com.example.App/Data/tmp/deep/nested/file.bin",
            "Library/Group Containers/group.com.example/tmp/scratch",
        ] {
            XCTAssertTrue(DefaultSyncExcludes.matches(path), "should exclude \(path)")
        }
    }

    /// Reached by any route, not just the canonical one — a source root pointed deeper into the
    /// tree, or a container symlinked elsewhere, must not smuggle staging data back in.
    func testExcludesStagingReachedByAnyRoute() {
        for path in [
            "some/other/root/TemporaryItems/file",
            "x/.com.apple.Foundation.NSItemProvider.AbC123/Apps/thing.txt",
        ] {
            XCTAssertTrue(DefaultSyncExcludes.matches(path), "should exclude \(path)")
        }
    }

    func testExcludesRegenerableCaches() {
        for path in [
            "go/pkg/mod/github.com/foo/bar.go",
            ".gradle/caches/9.6.0/x.bin",
            ".cargo/registry/cache/crate.crate",
            ".npm/_cacache/index-v5/00/ab",
            "Library/Caches/whatever",
            "Library/Developer/Xcode/DerivedData/App-abc/Build/x.o",
            "Documents/project/node_modules/react/index.js",
            "Pictures/.DS_Store",
        ] {
            XCTAssertTrue(DefaultSyncExcludes.matches(path), "should exclude \(path)")
        }
    }

    /// 2026-08-14: Docker Desktop's `Docker.raw` reported 3.6 TiB while holding 4.5 GiB. These are
    /// name-excluded on top of the sparse guard because the size is only half the reason — a
    /// file-level copy of a live guest filesystem is torn, so it would not restore even at the
    /// right size. See `SparseFileGuard` for the files nobody thought to name.
    func testExcludesContainerAndVMDiskStores() {
        for path in [
            "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
            "Library/Application Support/rancher-desktop/lima/0/diffdisk",
            ".lima/default/diffdisk",
            ".colima/_lima/colima/basedisk",
            ".local/share/containers/podman/machine/applehv/podman.raw",
            ".local/share/containers/storage/overlay/abc/diff",
            "Library/Developer/CoreSimulator/Devices/ABC-123/data/foo.db",
            ".android/avd/Pixel_9.avd/userdata-qemu.img",
        ] {
            XCTAssertTrue(DefaultSyncExcludes.matches(path), "should exclude \(path)")
        }
    }

    /// Docker's settings and credentials do NOT live under `vms/`, and excluding the disk image
    /// must not take them with it.
    func testKeepsDockerConfigurationOutsideTheVM() {
        for path in [
            "Library/Containers/com.docker.docker/Data/settings.json",
            ".docker/config.json",
            ".docker/daemon.json",
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    /// Hand-built VMs are deliberately NOT name-excluded — someone made those and may want them
    /// kept. `SparseFileGuard` catches them by measurement instead, which reports rather than
    /// assumes. If this test starts failing, that decision was reversed by accident.
    func testKeepsUserAuthoredVirtualMachines() {
        for path in [
            "Documents/VMs/Windows 11.utm/Images/disk-0.qcow2",
            "Parallels/Windows 11.pvm/harddisk.hdd/x.hds",
            "Virtual Machines.localized/Ubuntu.vmwarevm/Ubuntu.vmdk",
            "VirtualBox VMs/Debian/Debian.vdi",
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    // MARK: - What must SURVIVE (the half that protects backups)

    /// `~/Library` is NOT excluded wholesale. Real application data lives there and people back it
    /// up deliberately; only OS scratch and caches are dropped.
    func testKeepsRealApplicationDataUnderLibrary() {
        for path in [
            "Library/Application Support/MyApp/data.db",
            "Library/Preferences/com.example.App.plist",
            "Library/Keychains/keychain-db",
            "Library/Containers/com.example.App/Data/Documents/keep.txt",
            "Library/Containers/com.example.App/Data/Library/Application Support/state.json",
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    /// Enter Space backs the music library up on purpose — that is a feature here, unlike in a
    /// media optimizer where writing inside it would corrupt the library.
    func testKeepsMusicAndPhotoLibraries() {
        for path in [
            "Music/Music/Media.localized/Music/Artist/Album/song.m4a",
            "Pictures/Photos Library.photoslibrary/originals/0/IMG_0001.HEIC",
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    func testKeepsOrdinaryUserFiles() {
        for path in [
            "Documents/Taxes/2024.pdf",
            "Photos/2019/IMG_0001.HEIC",
            "Desktop/notes.md",
            "Projects/app/src/main.swift",
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    /// `*` must not cross a path separator, or `Library/Containers/*/Data/tmp` would match far more
    /// than one container level deep.
    func testSingleStarDoesNotCrossSeparators() {
        XCTAssertFalse(
            DefaultSyncExcludes.matches("Library/Containers/a/b/Data/tmp/file",
                                        patterns: ["Library/Containers/*/Data/tmp/**"]),
            "* must match one path component, not several")
    }

    /// A name that merely starts the same must not be swept up.
    func testLookalikeNamesAreNotExcluded() {
        for path in [
            "Documents/cached-report.pdf",     // not `.cache/`
            "Projects/node_modules_notes.md",  // not `node_modules/`
            "Library/CachesOfMine/keep.txt",   // not `Library/Caches/`
        ] {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT exclude \(path)")
        }
    }

    // MARK: - Applying the set to a sync

    /// A sync saved BEFORE `applyDefaultExcludes` existed has no such key in its JSON. It must
    /// decode as protected — a missing key meaning "opted out" would leave every existing job
    /// uploading exactly the scratch this release exists to stop, silently.
    ///
    /// Built by encoding a real sync and DELETING the key, rather than hand-writing a fixture:
    /// `ScheduledSync` has a large hand-written `Codable`, and a partial fixture just fails to
    /// decode and skips the test — which is how this assertion quietly stopped running once already.
    func testSyncSavedBeforeThisFeatureDecodesAsProtected() throws {
        let sync = ScheduledSync(
            name: "Home backup",
            sourcePath: "/Users/me",
            sourceRemote: nil,
            destinationPath: "Backup/Home",
            destinationRemote: "Stronghold",
            syncType: .sync,
            triggers: []
        )
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(sync)) as? [String: Any])

        XCTAssertNotNil(json["applyDefaultExcludes"], "precondition: the flag is normally encoded")
        json.removeValue(forKey: "applyDefaultExcludes")   // now it looks like a pre-6.3.4 record

        let legacy = try JSONSerialization.data(withJSONObject: json)
        let reloaded = try JSONDecoder().decode(ScheduledSync.self, from: legacy)
        XCTAssertTrue(reloaded.applyDefaultExcludes,
                      "a sync saved before the flag existed must come back PROTECTED, not opted out")
    }

    /// A new sync is protected by default, and turning it off SURVIVES a save/load round trip.
    ///
    /// That round trip is the part worth testing: `ScheduledSync` has a hand-written `Codable`
    /// with explicit `CodingKeys`, so a Swift property default alone would have let the toggle
    /// appear to work and then silently revert on the next launch.
    func testOptOutSurvivesEncodeDecode() throws {
        var sync = ScheduledSync(
            name: "Archive the caches on purpose",
            sourcePath: "/Users/me/Library/Caches",
            sourceRemote: nil,
            destinationPath: "Backup/Caches",
            destinationRemote: "Stronghold",
            syncType: .copy,
            triggers: []
        )
        XCTAssertTrue(sync.applyDefaultExcludes, "a new sync is protected by default")

        sync.applyDefaultExcludes = false
        let data = try JSONEncoder().encode(sync)
        let reloaded = try JSONDecoder().decode(ScheduledSync.self, from: data)
        XCTAssertFalse(reloaded.applyDefaultExcludes,
                       "opting out must persist — the flag is encoded and decoded, not just defaulted")
    }
}

// MARK: - Sync-engine working state

/// Paths taken VERBATIM from a real home backup's log on 2026-08-21, where they
/// were being enumerated and catalogued thousands of times a minute. The
/// catalog had reached 2,326,982 entries / 2.0 GB and the Time Portal was
/// stalling the main thread walking it.
final class DefaultSyncExcludesSyncEngineTests: XCTestCase {

    func testFileProviderSpoolIsExcluded() {
        let real = [
            "Library/Application Support/FileProvider/C2245959-C6AF-4498-B4BA-0CE580F70DC9/wharf/wharf/propagate/2507646",
            "Library/Application Support/FileProvider/C2245959-C6AF-4498-B4BA-0CE580F70DC9/wharf/wharf/delete/ADF79906-7",
            "Library/Application Support/FileProvider/C2245959-C6AF-4498-B4BA-0CE580F70DC9/wharf/wharf/ingest/250741966",
        ]
        for path in real {
            XCTAssertTrue(DefaultSyncExcludes.matches(path), "should be excluded: \(path)")
        }
    }

    func testCloudDocsSessionIsExcluded() {
        XCTAssertTrue(DefaultSyncExcludes.matches(
            "Library/Application Support/CloudDocs/session/i/f32518a.rmeta"))
        XCTAssertTrue(DefaultSyncExcludes.matches(
            "Library/Application Support/CloudDocs/session/i/f325257.o"))
    }

    /// The documents these engines manage live elsewhere and must still be
    /// backed up — excluding the spool must not quietly exclude the data.
    func testRealDocumentsAreStillIncluded() {
        let keep = [
            "Library/Mobile Documents/com~apple~CloudDocs/Taxes/2025.pdf",
            "Library/Application Support/CloudDocs/README.txt",
            "Documents/notes.md",
        ]
        for path in keep {
            XCTAssertFalse(DefaultSyncExcludes.matches(path), "must NOT be excluded: \(path)")
        }
    }
}
