// soren.config.mjs — QA suites for Enter Space (run with: soren run "Enter Space")
//
// This config lives in the OUTER "Enter Space" directory because that is what
// `soren run "Enter Space"` resolves to (<Apps>/Enter Space/soren.config.mjs).
// The project's source actually lives one level down, so `root` is set
// explicitly to the inner repo; every suite `cwd` resolves against it.
//
// ENTER_SPACE_ROOT overrides the root (e.g. a git worktree outside iCloud), so
// a branch can be gated before it lands in the shared checkout:
//   ENTER_SPACE_ROOT=/private/tmp/coverage/enter-space soren run "Enter Space" macos-unit
// The rclone fork is resolved as the root's sibling `rclone-fork` unless
// RCLONE_FORK_DIR says otherwise.
// A fresh worktree has no EnterSpaceShared/rclone/rclone.xcframework (it is
// gitignored), so the xcodebuild suites fail with "There is no XCFramework
// found". Symlink the shared checkout's copy in first (and remove the link
// before committing).
//
// Suite map (one per shipped surface):
//   macos-unit   EnterSpaceTests on macOS (app, Shared, FPE logic, File
//                Requests, Doppel, crypto, sync policy…) — the main gate
//   ios-unit     the same tests on the iOS simulator (+ iOS-only cases)
//   tvos-unit    EnterSpaceTVTests on the tvOS simulator
//   photos-restore  Restore to Photos + backup format 2 against real PhotoKit
//                (dedicated simulator, Photos access granted) — also the Photos
//                integrity verify/repair (missing Live motion, sidecar, still)
//   watchos-build EnterSpaceWatch + complication compile gate (WatchSyncKit
//                logic is covered by the unit suites, the UI by ui-watchos)
//   go-bridge    Go tests of the gomobile rclone bridge (temp-module run,
//                never edits the bridge go.mod — see Scripts/go-bridge-tests.sh)
//   rclone-fork-cov  Go tests + coverage of ONLY what the fork changes vs the
//                upstream release it merged (bin/es-forkcov-include.txt), with
//                a floor — upstream rclone is upstream's to test
//   upload-durability  the rclone fork's vfsbridge upload behaviour: a close waits for
//                its file's upload, failures retry with backoff and are visible, pending
//                files can be rescued with their folders, writers are held back by a
//                backlog, and streaming writes pace the writer (Go, hermetic)
//   sync-engine  the real ScheduledSyncManager sync path against two loopback
//                rclone serve backends (isolated .syncqa identity, temp config)
//                — also integrity reports: check, repair, filters, scheduled
//                checks with auto-repair (SyncIntegrityService)
//   client-cert-mtls  rclone's per-remote client-certificate (mTLS) options with
//                relative paths, against a throwaway-CA python mTLS server
//                (hermetic; rclone built from the fork)
//   client-cert-e2e  the APP's client-certificate path (import -> Apply -> real fork
//                rcd -> TLS) against a real `rclone serve webdav --client-ca` mTLS
//                stub (Scripts/mtls-stub.sh); isolated .syncqa identity, temp config
//   fpe          the real File Provider extension via NSFileProviderManager +
//                NSFileCoordinator in the isolated test variant (manual: needs
//                the variant installed once)
//   core         Rust enterspace-core (cargo test)
//   mount-helper EnterSpaceMount helper: frame crypto + name sanitizers
//   worker / worker-syntax  filereq-signal Cloudflare worker (node --test)
//   fskit        macOS FSKit volume e2e (manual: needs the variant installed and
//                its module enabled in System Settings; reports SKIP otherwise)
//   ari-assist   the code editor's Inline Assist (⌘I) through a REAL Ari in the
//                QA VM: Enter Space → Ari's Local Inference API → Ari's
//                OpenAI-compatible provider → a deterministic stub, and back
//                into the buffer (Scripts/soren/ari-assist, Documentation/AriAssistQA.md)
//
// One-time owner steps and the isolation design: docs/QA-FPE-FSKIT-SYNC.md.
//   ui-ios       EnterSpaceUITests (XCUITest) on the iPhone simulator
//   ui-ipad      the same UI suite on the iPad simulator
//   ui-tvos      EnterSpaceTVUITests on the Apple TV simulator
//   ui-macos     EnterSpaceUITests on macOS, isolated .uitest identity only
//   ui-watchos   EnterSpaceWatchUITests on the watchOS simulator
//
// The UI suites run the DEBUG-only `-UITestMode` (ESUITestMode in
// EnterSpaceShared/SharedData.swift): the screenshot/demo data set — five
// fictional remotes, demo trees served without a network, demo syncs, no
// iCloud/CloudKit/push/StoreKit, refused config writes — plus fresh defaults
// and seeded App Documents fixtures. The former "manual" LiveUIVerificationTests
// now run on that mode too (no real simulator state, no sleeps) and are part
// of ui-ios / ui-ipad.
//
// Deliberately NOT here: Scripts/test-nfs-e2e.sh and EnterSpaceMount/test-helper
// (need a real mount + helper) — they are manual tools, not unattended gates.

import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = process.env.ENTER_SPACE_ROOT
  ? resolve(process.env.ENTER_SPACE_ROOT)
  : join(HERE, 'Enter Space'); // the inner git repo
const FORK = process.env.RCLONE_FORK_DIR
  ? resolve(process.env.RCLONE_FORK_DIR)
  : (existsSync(join(REPO, '..', 'rclone-fork')) ? join(REPO, '..', 'rclone-fork') : join(HERE, 'rclone-fork'));

// Release toolchain explicitly (xcode-select may point at a beta).
const XCODE = { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' };

// Vendored third-party code is measured by its own project, not by Enter
// Space's suites: the rclone xcframework (Go — measured by rclone-fork-cov and
// go-bridge, fork changes and the bridge only) and UnrarKit.
const VENDORED = [/^[Rr]clone/, 'UnrarKit'];

export default {
  name: 'Enter Space',
  root: REPO,

  suites: {
    // -------------------------------------------------------------------
    // macos-unit — the full EnterSpaceTests bundle on the macOS destination.
    // AppDelegate.isXCTestHost keeps the test host off the live FSKit volume
    // and the production services, and every new suite is hermetic (temp
    // dirs, explicit KEKs, fakes; no network, no real accounts). Env-gated
    // integration tests (S3ServeAuthIntegrationTests, RealRcloneRemoteTests)
    // skip themselves without their env vars.
    'macos-unit': {
      type: 'xcodebuild-test',
      vm: true, // macOS tests run in the QA VM (see _shared/qa-vm), not on this Mac
      coverageExclude: VENDORED,
      coverageFloor: 57.5, // ratchet up, never down; measured 57.8% 2026-10-14 (gate after round 4 writer 1; was 54.5%)
      description: 'EnterSpaceTests on macOS (unit + hermetic integration)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpace',
      platform: 'macos',
      destination: 'platform=macOS',
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceTests'],
      tags: ['regression'],
    },

    // ios-unit — same bundle on the iOS 26.5 iPhone 17 Pro: the dedicated
    // 'Enter Space QA iPhone 17 Pro' simulator (ui-ipad: 'Enter Space QA iPad
    // Pro 13-inch (M5)'). The 2026-11-06 gate found the previous UDIDs deleted;
    // recreate with simctl and update the UDIDs here if it happens again (by UDID so the
    // OS 27 beta runtime can't be picked). Adds the iOS-only cases (e.g.
    // SensitiveContentGuard privacy cover) that the macOS run compiles out.
    'ios-unit': {
      buildGroup: 'ios-unit',   // one compile shared by ios-unit, ui-ios, ui-ipad (same scheme, platform, signing)
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      coverageFloor: 53.6, // ratchet up, never down; measured 53.7% 2026-10-14 (gate after round 4 writer 1; was 48.8%)
      description: 'EnterSpaceTests on the iOS simulator',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpace',
      platform: 'ios',
      destination: 'platform=iOS Simulator,id=0A3366F3-81A2-45D4-8914-292B980E5883',
      env: XCODE,
      // No parallel clones: on a shared Mac they multiply simulator load and
      // a clone that can't launch the host costs a relaunch cycle.
      //
      // SpotlightSystemIndexIntegrationTests talks to the simulator's real
      // Spotlight daemon; on a shared, loaded sim the query can stall past
      // the test timeout and take the whole host process down with it
      // (seen 2026-10-04). It runs in macos-unit against the real system
      // index, which is the platform it gates.
      extraArgs: ['-only-testing:EnterSpaceTests', '-parallel-testing-enabled', 'NO',
        '-skip-testing:EnterSpaceTests/SpotlightSystemIndexIntegrationTests'],
      tags: ['regression'],
    },

    // tvos-unit — EnterSpaceTVTests (TV media items, Theater track capture).
    // tvOS 26.5 Apple TV 4K (3rd gen), not the screenshot device.
    'tvos-unit': {
      buildGroup: 'tvos-unit',   // one compile shared by tvos-unit, ui-tvos (same scheme, platform, signing)
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      coverageFloor: 17.2, // ratchet up, never down; measured 17.7% (gate after round 3); earlier 17.2% 2026-10-13 (round 3: tvOS views hosted + logic suites; paywall rows vary ~0.5pt with StoreKit)
      description: 'EnterSpaceTVTests on the tvOS simulator',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpaceTV',
      platform: 'tvos',
      destination: 'platform=tvOS Simulator,id=564C3B82-1EB2-4807-A954-E4743B6662CA',
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceTVTests', '-parallel-testing-enabled', 'NO'],
      tags: ['regression'],
    },

    // watchos-build — compile gate for the watch app + complication. There
    // is no watchOS test target yet; the watch's sync/playback/hidden-gate
    // logic lives in WatchSyncKit and is exercised by macos-unit/ios-unit.
    'watchos-build': {
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      action: 'build',
      description: 'EnterSpaceWatch (+ complication) builds for the watchOS simulator',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpaceWatch',
      platform: 'macos', // generic destination: nothing to boot
      destination: 'generic/platform=watchOS Simulator',
      env: XCODE,
    },

    // photos-restore — "Restore to Photos" + backup format 2 against a real
    // PhotoKit library, on a DEDICATED iOS simulator with Photos access
    // granted (Soren's xcodebuild runner can't grant it, and these tests write
    // to the simulator's library, so they don't share the ios-unit iPhone).
    // Live Photo pairing, edits, album folders, dedupe on a second pass, and
    // the in-place format-1 → format-2 backup migration. Fails — not skips —
    // if PhotoKit access isn't there. See Scripts/photos-restore-qa.sh.
    'photos-restore': {
      type: 'cmd',
      description: 'Restore to Photos + backup format 2 on a dedicated simulator with Photos access',
      cmd: 'bash',
      args: ['Scripts/photos-restore-qa.sh'],
      cwd: '.',
      env: XCODE,
      tags: ['regression'],
    },

    // go-bridge — deletefile / renamefile / writestream tests of the gomobile
    // bridge (incl. crypt honest/unverifiable hash verification).
    'go-bridge': {
      type: 'cmd',
      description: 'Go tests of the rclone bridge (EnterSpaceShared/rclone)',
      cmd: 'bash',
      args: ['Scripts/go-bridge-tests.sh'],
      cwd: '.',
      // GO_BRIDGE_FLOOR: rclone.go line coverage may not drop below this.
      env: { RCLONE_FORK_DIR: FORK, GO_BRIDGE_FLOOR: '86' },
      tags: ['regression'],
    },

    // rclone-fork-cov — the fork's OWN changes only. bin/es-forkcov-include.txt
    // (in the fork) lists fork-added files and the upstream functions the fork
    // touched, generated from `git diff <last merged upstream tag>..HEAD`;
    // regenerate it after every upstream merge (bin/es-fork-coverage.sh
    // --regen — the run warns when it is stale). Runs the Go tests of every
    // package on that list with -coverpkg across them, reports covered/
    // executable lines of the fork-only code, fails below the floor. Hermetic:
    // RCLONE_CONFIG points nowhere; tests use temp dirs and loopback servers.
    'rclone-fork-cov': {
      type: 'cmd',
      description: 'rclone fork: Go tests + coverage of the fork-only changes (floor)',
      cmd: 'bash',
      // Floor 80 since the v1.76.0 merge (2026-11-06): regenerating the include
      // list then counted the ranged-writes code the fork added in October
      // (backend range writers for sftp, smb, memory, azurefiles, pcloud,
      // hidrive; vfs/range.go), which the previous, stale list (head f0afdbcd7)
      // never did. The honest figure was 81.6% (3719/4556); the 92 floor had
      // only ever been measured against the stale subset. Lift it back as the
      // range writers get hermetic tests (sftp and smb need a server).
      args: ['bin/es-fork-coverage.sh', '--floor', '80'],
      cwd: FORK,
      env: { RCLONE_CONFIG: '/notfound' },
      tags: ['regression'],
    },

    // upload-durability — what makes "the copy finished" mean "the bytes are on the remote".
    // Runs the fork's vfsbridge (confirmed close, the 12s limit that keeps it under FSKit's
    // ~20s, retry with backoff, the visible upload queue, rescue of pending files with their
    // folders, back pressure, opt-in streaming writes with the in-place-edit and skipped-write
    // refusals), the gomobile exports the app calls, and rclone's write-back retry delay.
    // Hermetic: temp dirs and alias remotes over local folders; slow and failing uploads are
    // simulated with a bandwidth limit and a read-only folder. The app side (the monitor, the
    // notification rules, the quit advice, the close timeout) is covered by macos-unit.
    'upload-durability': {
      type: 'cmd',
      description: 'Upload durability: confirmed close, retry/backoff, queue + rescue, back pressure, streaming writes (rclone fork)',
      cmd: 'go',
      args: ['test', '-count=1', '-timeout', '10m',
        './librclone/vfsbridge/', './librclone/gomobile/', './vfs/vfscache/writeback/'],
      cwd: FORK,
      env: { RCLONE_CONFIG: '/notfound' },
      tags: ['regression'],
    },

    // sync-engine — ScheduledSyncManager's real sync path (initial, incremental,
    // deletes vs copy, bisync both-sides/conflict/mass-delete rail, interrupt +
    // resume) against two loopback `rclone serve webdav` backends and a QA
    // `rclone rcd` built from the fork. Test host = isolated
    // com.blainemiller.ReSpace.syncqa identity (ES_FSKIT_TEST App Group, ad hoc,
    // no keychain); temp rclone.conf; never the owner's data. A skip FAILS.
    'sync-engine': {
      type: 'cmd',
      description: 'Sync engine end to end against loopback rclone serve backends (isolated identity)',
      cmd: 'bash',
      args: ['Scripts/sync-engine-qa.sh'],
      cwd: '.',
      env: { ...XCODE, RCLONE_FORK_DIR: FORK },
      tags: ['regression'],
    },

    // client-cert-mtls — the rclone behaviour the client-certificate feature
    // relies on: override.client_cert/client_key/client_pass/ca_cert in a remote's
    // section, relative paths resolved against the cwd, per-remote scoping.
    // Throwaway CA + python mTLS server on a loopback port; temp conf; hermetic.
    'client-cert-mtls': {
      type: 'cmd',
      description: 'Client-certificate (mTLS) remote options against a loopback mTLS server (throwaway CA)',
      cmd: 'bash',
      args: ['Scripts/client-cert-mtls-qa.sh'],
      cwd: '.',
      env: { RCLONE_FORK_DIR: FORK },
      tags: ['regression'],
    },

    // client-cert-e2e — the app's own client-certificate code path end to end:
    // ClientCertificateManager import (PEM, PKCS#12, encrypted key) ->
    // ClientCertificateApply -> a QA `rclone rcd` built from the fork (cwd = the
    // certificate root, so the relative client-certs/<uuid>.crt paths resolve) ->
    // mutual TLS against `rclone serve webdav --client-ca` (Scripts/mtls-stub.sh):
    // lists with a trusted cert, fails with none / untrusted / wrong passphrase,
    // per-remote scoping. Test host = isolated com.blainemiller.ReSpace.syncqa
    // identity (ES_FSKIT_TEST App Group, ad hoc, no keychain); temp config; never
    // the owner's data. A skip FAILS.
    'client-cert-e2e': {
      type: 'cmd',
      description: 'Client certificates end to end: app import/apply -> fork rcd -> real mTLS server (isolated identity)',
      cmd: 'bash',
      args: ['Scripts/client-cert-e2e-qa.sh'],
      cwd: '.',
      env: { ...XCODE, RCLONE_FORK_DIR: FORK },
      tags: ['regression'],
    },

    // fpe — the REAL EnterSpaceFiles extension: the isolated test variant adds
    // its own domain and drives mkdir/create/read/modify/rename/delete through
    // NSFileCoordinator (EnterSpace/FPESelfTest.swift), each checked against a
    // loopback webdav backend, then removes the domain. Needs the variant
    // installed once (Scripts/build-fskit-test-variant.sh); SKIP otherwise.
    fpe: {
      type: 'cmd',
      description: 'File Provider extension end to end in the isolated test variant (loopback webdav backend)',
      cmd: 'node',
      args: ['Scripts/fpe-tests/run.mjs'],
      cwd: '.',
      tags: ['manual'],
    },

    // core — Rust enterspace-core (scaffold: version/build info/echo FFI).
    core: {
      type: 'cargo',
      description: 'Rust enterspace-core',
      cwd: 'core',
      env: { CARGO_TARGET_DIR: join(homedir(), 'Library/Caches/EnterSpaceCore/target') },
    },

    // mount-helper — EnterSpaceMount's MountHelperCore (TOTP frame crypto
    // interop vector, replay window, tamper; path/shell/hosts-safe names).
    'mount-helper': {
      type: 'cmd',
      description: 'EnterSpaceMount helper core (swift test)',
      cmd: 'swift',
      args: ['test', '--scratch-path', '/tmp/soren-swiftpm-enterspace-mount'],
      cwd: 'EnterSpaceMount',
      env: XCODE,
    },

    // worker — filereq-signal Cloudflare worker relay, with fake Durable
    // Object state and WebSocketPair (no wrangler, no network).
    worker: {
      type: 'cmd',
      description: 'filereq-signal worker relay (node --test)',
      cmd: 'node',
      args: ['--test', 'workers/filereq-signal/test/signal.test.mjs', 'workers/filereq-signal/test/page.test.mjs'],
      cwd: '.',
    },
    'worker-syntax': {
      type: 'node-check',
      description: 'filereq-signal worker parses',
      files: ['workers/filereq-signal/src/index.js'],
    },

    // -------------------------------------------------------------------
    // UI suites (XCUITest). One test bundle per platform; each launches the
    // app with -UITestMode (DEBUG builds only). Serial: a UI test drives one
    // app on one simulator at a time. Soren gives each suite its own /tmp
    // DerivedData, so a UI build never races the unit suites' build products.
    'ui-ios': {
      buildGroup: 'ios-unit',   // one compile shared by ios-unit, ui-ios, ui-ipad (same scheme, platform, signing)
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      coverageFloor: 22.3, // ratchet up, never down; measured 22.4-22.5% 2026-10-13 (gate after round 3)
      description: 'EnterSpaceUITests on the iPhone simulator (demo UI-test mode)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpace',
      platform: 'ios',
      destination: 'platform=iOS Simulator,id=0A3366F3-81A2-45D4-8914-292B980E5883',
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceUITests', '-parallel-testing-enabled', 'NO'],
      tags: ['regression'],
    },
    // ui-ipad — same bundle on the iPad Pro 13-inch (M5), iOS 26.5. The tests
    // branch on the idiom where the iPad layout differs.
    'ui-ipad': {
      buildGroup: 'ios-unit',   // one compile shared by ios-unit, ui-ios, ui-ipad (same scheme, platform, signing)
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      coverageFloor: 22.4, // ratchet up, never down; measured 22.5% 2026-10-14 (gate after round 4 writer 1)
      description: 'EnterSpaceUITests on the iPad simulator (demo UI-test mode)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpace',
      platform: 'ios',
      destination: 'platform=iOS Simulator,id=F97D59FC-1567-47BE-BC04-9394EC4680F8',
      shutdownSimulator: true,   // only when this run booted it
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceUITests', '-parallel-testing-enabled', 'NO'],
      tags: ['regression'],
    },
    // ui-tvos — EnterSpaceTVUITests, driven through the focus engine with the
    // Siri Remote. The template's launch-PERFORMANCE test (five cold launches)
    // was replaced by a single launch assertion, so nothing is skipped.
    'ui-tvos': {
      buildGroup: 'tvos-unit',   // one compile shared by tvos-unit, ui-tvos (same scheme, platform, signing)
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      coverageFloor: 11.1, // ratchet up, never down; measured 11.2% 2026-10-13 (gate after round 3)
      description: 'EnterSpaceTVUITests on the tvOS simulator (demo UI-test mode)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpaceTV',
      platform: 'tvos',
      destination: 'platform=tvOS Simulator,id=564C3B82-1EB2-4807-A954-E4743B6662CA',
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceTVUITests', '-parallel-testing-enabled', 'NO'],
      tags: ['regression'],
    },

    // ui-macos — the same EnterSpaceUITests bundle on macOS, built as an
    // ISOLATED identity with setting overrides in the style of
    // Scripts/build-fskit-test-variant.sh (no project surgery): every bundle id
    // becomes com.blainemiller.ReSpace.uitest[.<ext>], and ES_FSKIT_TEST
    // switches the App Group / FSKit names to the test variant's. The user's
    // real Enter Space (File Provider + FSKit volumes) runs on this Mac and
    // XCUIApplication.launch() TERMINATES a running instance of its target, so
    // the suite must never target com.blainemiller.ReSpace — ESUITestApp.launch
    // and MacIdentityGuardUITests refuse anything but the .uitest id.
    // Signed ad hoc without an entitlements file (CODE_SIGN_ENTITLEMENTS=): no
    // provisioning, no portal round trip, no Apple ID session spent
    // headlessly. Xcode still injects the App Sandbox (ENABLE_APP_SANDBOX), so
    // the app gets a fresh container of its own — which is also where
    // XCTest collects its coverage. (Not the .fskittest id: that container
    // belongs to the differently signed FSKit variant and macOS will not hand
    // it to this build, which left the suite at 0% coverage.) Soren's
    // CODE_SIGNING_ALLOWED=NO comes first; these later settings win (the macOS
    // UI-test runner must be signed to launch at all).
    'ui-macos': {
      type: 'xcodebuild-test',
      // Runs in the QA VM: a host run needs this Mac's screen unlocked and awake (a locked screen made every
      // query time out: "Failed to get matching snapshots"), and drives the real desktop session. Passes in the
      // guest (19 tests) with no dependence on the host display.
      vm: true,
      coverageExclude: VENDORED,
      description: 'EnterSpaceUITests on macOS against the isolated .uitest identity (popover + feature windows)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpace',
      platform: 'macos',
      destination: 'platform=macOS,arch=arm64',
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceUITests', '-parallel-testing-enabled', 'NO',
        // Window-driven tests lose their window now and then (the failing test differs run to run), so a failed
        // test is retried once before it counts.
        '-retry-tests-on-failure', '-test-iterations', '2',
        'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_STYLE=Manual', 'CODE_SIGN_IDENTITY=-',
        'CODE_SIGN_ENTITLEMENTS=', 'PROVISIONING_PROFILE_SPECIFIER=',
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ES_FSKIT_TEST',
        'GCC_PREPROCESSOR_DEFINITIONS=$(inherited) ES_FSKIT_TEST=1',
        'PRODUCT_BUNDLE_IDENTIFIER=$(ES_TEST_BID_$(TARGET_NAME))',
        'ES_TEST_BID_EnterSpace=com.blainemiller.ReSpace.uitest',
        'ES_TEST_BID_EnterSpaceFSKit=com.blainemiller.ReSpace.uitest.FSKit',
        'ES_TEST_BID_EnterSpaceFiles=com.blainemiller.ReSpace.uitest.ReSpaceFiles',
        'ES_TEST_BID_EnterSpaceFilesUI=com.blainemiller.ReSpace.uitest.EnterSpaceFilesUI',
        'ES_TEST_BID_EnterSpaceShareMac=com.blainemiller.ReSpace.uitest.sharemac',
        'ES_TEST_BID_EnterSpaceShare=com.blainemiller.ReSpace.uitest.share',
        'ES_TEST_BID_EnterSpaceWidgets=com.blainemiller.ReSpace.uitest.Widgets',
        'ES_TEST_BID_EnterSpaceUITests=com.blainemiller.EnterSpaceUITests',
        'ES_TEST_BID_EnterSpaceTests=com.blainemiller.EnterSpaceTests'],
      tags: ['regression'],
    },
    // ui-watchos — EnterSpaceWatchUITests on the Apple Watch Series 11 (46mm),
    // watchOS 26.5, launching the watch app's PII-free local demo library
    // (-ESScreenshotScene <scene>, WatchScreenshotDemo: no CloudKit, no
    // paired iPhone).
    'ui-watchos': {
      type: 'xcodebuild-test',
      coverageExclude: VENDORED,
      description: 'EnterSpaceWatchUITests on the watchOS simulator (local demo library)',
      project: 'EnterSpace.xcodeproj',
      scheme: 'EnterSpaceWatch',
      platform: 'watchos',
      destination: 'platform=watchOS Simulator,id=844E45C8-850D-4438-9E5A-AC5402E18BCE',
      shutdownSimulator: true,   // only when this run booted it
      env: XCODE,
      extraArgs: ['-only-testing:EnterSpaceWatchUITests', '-parallel-testing-enabled', 'NO'],
      tags: ['regression'],
    },

    // -------------------------------------------------------------------
    // fskit — end-to-end operation conformance for the EnterSpaceFSKit volume.
    //
    // WHY THIS SUITE EXISTS
    // A prior "full operation suite" driven from the shell (ls/cat/cp/mv/mkdir/
    // rm/df/cmp) passed completely against a live mount, and then the first GUI
    // save failed instantly with a `.sb-<hash>` safe-save error. Shell utilities
    // exercise a tiny, forgiving subset of filesystem semantics; applications
    // exercise atomic replacement, exclusive create, clone-copy, byte-range
    // locking and xattrs. This suite drives the syscall/Foundation layer
    // directly so that gap cannot hide a totally broken save path behind green
    // `cp` output ever again. See Scripts/fskit-tests/README.md.
    //
    // It is a `cmd` suite (not xcodebuild-test) because it does not run in a
    // simulator: it stands up two loopback `rclone serve webdav` backends,
    // relaunches the ISOLATED "Enter Space FSKit Test" variant to mount them,
    // drives every operation under a per-operation timeout, checks results
    // against the served directories on disk, and tears it all down.
    //
    // SAFE ON ANY MACHINE. The orchestrator SKIPS cleanly (exit 0) when the
    // test variant is not installed, rclone is missing, the FSKit module is not
    // registered/consented, or no volume is mounted — a suite that goes red on
    // an unrelated machine is worse than no suite. It ABORTS (exit 2) only if it
    // detects a wedged mount table, so it never compounds an existing hang.
    //
    // NEVER touches production: the /Applications/EnterSpace.app is never
    // launched, the production App Group config is fingerprinted before and
    // after and the run fails if it changed, and the user's real `foobar`
    // pCloud remote is never mounted, written or read.
    // fskit-vm — the SAME suite, run inside the macOS QA VM instead of on this Mac, so nothing it
    // mounts or restarts sits next to the real Enter Space volume. Scripts/fskit-tests/run-in-vm.sh
    // copies the installed test variant and the suite to the guest and runs it with the guest's own
    // node and rclone (~/qa/bin). One-time, in the guest: enable "Enter Space FSKit Test" under System
    // Settings > General > Login Items & Extensions > File System Extensions (a variant rebuild
    // resets it), and have the VM's UDID in the variant's provisioning profile. SKIPs, never
    // passes, when the VM, the variant or the consent is missing.
    'fskit-vm': {
      type: 'cmd',
      description: 'EnterSpaceFSKit volume suite inside the macOS QA VM (needs the variant + FSKit consent in the guest)',
      cmd: 'bash',
      args: ['Scripts/fskit-tests/run-in-vm.sh'],
      cwd: '.',
      tags: ['manual'],
    },

    // -------------------------------------------------------------------
    // ari-assist — the Ari ↔ Enter Space cooperation behind Inline Assist (⌘I),
    // run in the macOS QA VM (never on this Mac: it launches an Ari and the
    // .uitest Enter Space). Scripts/soren/ari-assist/run.mjs builds Ari
    // (macOS, ad hoc, unsandboxed, no provisioned entitlements) and the
    // Enter Space tests on this Mac, rsyncs both to the guest, starts a
    // zero-dependency stub OpenAI-compatible server (uppercases the selection)
    // and launches Ari in the guest's desktop session with its Local Inference
    // API on (-LocalAPI_Enabled YES, ARI_LOCAL_API_TOKEN pinned, the stub
    // seeded as its OpenAI-compatible endpoint through launch arguments), then
    // runs test-without-building with TEST_RUNNER_ES_ARI_QA_{ENDPOINT,TOKEN,
    // MODEL} so these two classes run instead of skipping:
    //   EnterSpaceTests/EditorAssistAriRoundTripTests  — EditorAssistService.rewrite
    //       end to end (health, catalog, exact uppercased text, fence stripping,
    //       401 on a wrong token)
    //   EnterSpaceUITests/InlineAssistAriUITests       — the codeeditor scene:
    //       select a line, ⌘I, type the instruction, Go, wait for the proposal,
    //       Accept, read the buffer
    // Offline by design: no provider key, no Apple Intelligence, no download.
    // It is a `cmd` suite rather than `vm: true` because that path builds one
    // scheme; this one needs a second app alive in the guest. It takes the same
    // VM lock and reuses lib/vm.mjs for ssh/rsync/test-without-building.
    // SKIPs (never passes) without the Ari checkout, the VM key or the VM.
    //
    // Run it (ENTER_SPACE_ROOT points the script at this checkout; from a
    // worktree pass the config path, the Apps-level one may not have the suite yet):
    //   ENTER_SPACE_ROOT="$PWD" node ~/Documents/mine/Personal/Apps/_shared/soren/soren.mjs run "$PWD/Scripts/soren/soren.config.mjs" ari-assist
    //   ENTER_SPACE_ROOT="$PWD" ES_ARI_QA_REUSE_BUILDS=1 node Scripts/soren/ari-assist/run.mjs   # guest side only, builds reused
    // 2026-10-21: service round trip green in the guest; UI test pending a clean guest session (Documentation/AriAssistQA.md).
    'ari-assist': {
      type: 'cmd',
      description: 'Inline Assist (⌘I) through a real Ari in the QA VM: service round trip + XCUITest, stub model',
      cmd: 'node',
      args: ['Scripts/soren/ari-assist/run.mjs'],
      cwd: '.',
      env: { ...XCODE, ENTER_SPACE_ROOT: REPO },
      tags: ['regression'],
    },

    fskit: {
      type: 'cmd',
      description: 'EnterSpaceFSKit volume: every filesystem op is supported or cleanly refused, never silently broken and never hanging (incl. Cocoa safe-save)',
      cmd: 'node',
      args: ['Scripts/fskit-tests/run.mjs'],
      cwd: '.',
      // Needs the owner's one-time System Settings consent for the variant's
      // module (reset by every variant rebuild): manual, not a release gate.
      tags: ['manual'],
    },
  },

  // `soren migrate` runs the fast, hermetic regression suites.
  migration: ['macos-unit', 'go-bridge', 'rclone-fork-cov', 'upload-durability'],

  release: {
    // A release build must not regress the unit suites of the platforms it
    // ships, the rclone bridge, or the FSKit safe-save / multi-remote
    // isolation guarantees.
    // fskit / fpe are not here: they need a one-time owner step (variant
    // install, FSKit consent) and are tagged `manual` — run them by hand before
    // an FSKit / File Provider change ships (docs/QA-FPE-FSKIT-SYNC.md).
    requireGreen: ['macos-unit', 'ios-unit', 'tvos-unit', 'photos-restore', 'go-bridge', 'rclone-fork-cov', 'upload-durability',
      'sync-engine', 'client-cert-mtls', 'client-cert-e2e', 'ui-ios', 'ui-ipad', 'ui-tvos'],
  },
};
