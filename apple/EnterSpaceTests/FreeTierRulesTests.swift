//
//  FreeTierRulesTests.swift
//  EnterSpaceTests
//
//  The free tier: one remote by hand, crypt layers on it, nothing else. Each
//  way of reaching a second account has a test, as does "a plan changes
//  nothing" and "loading is not free".
//

import XCTest
@testable import EnterSpace

final class FreeTierRulesTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private let conf = FreeTierConfFile(ini: """
    # comment
    [nas]
    type = sftp
    host = nas.local

    [cloud]
    type = b2

    [x]
    type = s3

    [files]
    type = local

    [vault]
    type = crypt
    remote = \"\"\"nas:private\"\"\"

    [vault2]
    type = crypt
    remote = vault:inner

    [cloudvault]
    type = crypt
    remote = cloud:bucket

    [nick]
    type = alias
    remote = nas:x

    [folder]
    type = alias
    remote = /var/mobile/Documents

    [both]
    type = union
    upstreams = nas: cloud:

    [split]
    type = chunker
    remote = nas:chunks

    [sneaky]
    type = crypt
    remote = :s3,provider=AWS:bucket

    [override]
    type = crypt
    remote = nas,host=elsewhere:dir

    [hollow]
    type = crypt

    [dangling]
    type = crypt
    remote = gone:dir

    [loop]
    type = crypt
    remote = loop:
    """)

    private func roots(_ spec: String) -> [String]? { FreeTierRules.roots(of: spec, conf: conf) }

    private func freeMayOpen(_ spec: String) -> Bool {
        FreeTierRules.remotes(freeRemote: "nas", roots: roots(spec), paid: false).allowed
    }

    // MARK: - Free

    func testFirstAccountIsClaimedAndCryptLayersDoNotCount() {
        XCTAssertEqual(FreeTierRules.remotes(freeRemote: nil, roots: roots("vault2:"), paid: false),
                       FreeTierRules.Verdict(allowed: true, claim: "nas"))
        XCTAssertTrue(freeMayOpen("nas:"))
        XCTAssertTrue(freeMayOpen("vault:"))
        XCTAssertTrue(freeMayOpen("vault2:deeper/still"))
    }

    func testEveryPowerToolNeedsAPlan() {
        for tool in FreeTierRules.PowerTool.allCases {
            XCTAssertFalse(FreeTierRules.allows(tool, paid: false), tool.rawValue)
            XCTAssertTrue(FreeTierRules.allows(tool, paid: true), tool.rawValue)
        }
    }

    func testLinksAndFileActionsNameTheirTool() {
        XCTAssertEqual(FreeTierRules.tool(forAction: "code-editor"), .editorAndGit)
        XCTAssertEqual(FreeTierRules.tool(forAction: "open-editor"), .editorAndGit)
        XCTAssertEqual(FreeTierRules.tool(forAction: "TimePortal"), .timePortal)
        XCTAssertEqual(FreeTierRules.tool(forAction: "timeportal"), .timePortal)
        XCTAssertEqual(FreeTierRules.tool(forAction: "PublicLink"), .publicLink)
        XCTAssertEqual(FreeTierRules.tool(forAction: "request-files"), .fileRequest)
        // Viewing stays free.
        XCTAssertNil(FreeTierRules.tool(forAction: "media-gallery"))
        XCTAssertNil(FreeTierRules.tool(forAction: "VersionHistory"))
    }

    func testLocalFoldersCostNothing() {
        XCTAssertEqual(roots("/var/a:b"), [])
        XCTAssertEqual(roots("Documents"), [])
        XCTAssertEqual(roots("files:x"), [])
        XCTAssertEqual(roots("folder:"), [])
        XCTAssertTrue(freeMayOpen("folder:"))
    }

    func testASecondAccountIsRefused() {
        XCTAssertFalse(freeMayOpen("cloud:"))
        XCTAssertFalse(freeMayOpen("cloudvault:"))
    }

    // MARK: - Paid and lapsed

    func testAPlanAllowsEverything() {
        for spec in ["cloud:", "both:", "nick:", "sneaky:", ":s3:bucket", "gone:"] {
            XCTAssertTrue(FreeTierRules.remotes(freeRemote: "nas", roots: roots(spec), paid: true).allowed, spec)
        }
    }

    func testLapsedWithSeveralRemotesPicksOneAndTheOthersStayLocked() throws {
        let pin = try FreeTierRules.repin(.init(), to: "cloud", conf: conf, now: now).get()
        let free = FreeTierRules.effectivePin(pin, conf: conf, now: now)
        XCTAssertEqual(free, "cloud")
        XCTAssertTrue(FreeTierRules.remotes(freeRemote: free, roots: roots("cloudvault:"), paid: false).allowed)
        XCTAssertFalse(FreeTierRules.remotes(freeRemote: free, roots: roots("nas:"), paid: false).allowed)
    }

    // MARK: - Bypasses

    func testOneLetterNamesAreRemotes() {
        XCTAssertEqual(roots("x:bucket"), ["x"])
        XCTAssertFalse(freeMayOpen("x:bucket"))
    }

    func testInlineRemotesAreRefused() {
        XCTAssertNil(roots(":sftp,host=a:"))
        XCTAssertNil(roots(":local:/"))
        XCTAssertNil(roots("nas,host=elsewhere:"))
        XCTAssertNil(roots("nas,key_file=/a/b:dir"))
        XCTAssertFalse(freeMayOpen("sneaky:"))
        XCTAssertFalse(freeMayOpen("override:"))
    }

    func testOtherLayersCountAsMoreThanOneRemote() {
        for spec in ["nick:", "both:", "split:", "hollow:", "dangling:", "loop:", "gone:"] {
            XCTAssertNil(roots(spec), spec)
            XCTAssertFalse(freeMayOpen(spec), spec)
        }
    }

    func testWrappingDeeperThanTheLimitIsRefused() {
        var ini = "[base]\ntype = sftp\n[c0]\ntype = crypt\nremote = base:\n"
        for level in 1...12 { ini += "[c\(level)]\ntype = crypt\nremote = c\(level - 1):\n" }
        let deep = FreeTierConfFile(ini: ini)
        // cN is N + 1 layers over base.
        XCTAssertEqual(FreeTierRules.roots(of: "c\(FreeTierRules.maxDepth - 1):", conf: deep), ["base"])
        XCTAssertNil(FreeTierRules.roots(of: "c\(FreeTierRules.maxDepth):", conf: deep))
        XCTAssertNil(FreeTierRules.roots(of: "c12:", conf: deep))
    }

    func testOnlyAnExistingAccountCanBeChosen() {
        for name in ["gone", "files", "vault", "nick", "both", "split", ""] {
            XCTAssertEqual(FreeTierRules.repin(.init(), to: name, conf: conf, now: now),
                           .failure(.notAnAccount), name)
        }
    }

    // MARK: - Once a day

    func testTheFreeRemoteChangesOnceADay() throws {
        let first = try FreeTierRules.repin(.init(), to: "nas", conf: conf, now: now).get()
        let later = now.addingTimeInterval(3600)
        XCTAssertEqual(FreeTierRules.repin(first, to: "cloud", conf: conf, now: later),
                       .failure(.tooSoon(retryAt: now.addingTimeInterval(FreeTierRules.freeRemoteCooldown))))
        XCTAssertEqual(try FreeTierRules.repin(first, to: "nas", conf: conf, now: later).get(), first)
        let nextDay = now.addingTimeInterval(FreeTierRules.freeRemoteCooldown)
        XCTAssertEqual(try FreeTierRules.repin(first, to: "cloud", conf: conf, now: nextDay).get().name, "cloud")
    }

    func testDeletingThePinnedRemoteIsNotAFreeSwap() {
        let pin = FreeTierRules.Pin(name: "gone", since: now)
        XCTAssertEqual(FreeTierRules.effectivePin(pin, conf: conf, now: now), "gone")
        XCTAssertNil(FreeTierRules.effectivePin(pin, conf: conf,
                                                now: now.addingTimeInterval(FreeTierRules.freeRemoteCooldown)))
    }

    func testAWrongClockDoesNotLockTheChoiceForever() throws {
        let pin = FreeTierRules.Pin(name: "nas", since: now.addingTimeInterval(400 * 24 * 3600))
        XCTAssertEqual(try FreeTierRules.repin(pin, to: "cloud", conf: conf, now: now).get().name, "cloud")
    }

    // MARK: - Names and configuration

    func testNewNames() {
        XCTAssertTrue(FreeTierRules.isValidNewName("My Cloud"))
        for name in ["", " a", "a ", "-a", ".a", "a:b", "a,b", "a/b", "a[b]", "a=b", "a\nb"] {
            XCTAssertFalse(FreeTierRules.isValidNewName(name), name)
        }
    }

    func testDumpAdapter() throws {
        let dump = #"{"nas":{"type":"sftp"},"vault":{"type":"crypt","remote":"nas:p"}}"#
        let parsed = try XCTUnwrap(FreeTierConfFile(dump: dump))
        XCTAssertEqual(parsed.remoteNames, ["nas", "vault"])
        XCTAssertEqual(FreeTierRules.roots(of: "vault:", conf: parsed), ["nas"])
        XCTAssertNil(FreeTierConfFile(dump: #"{"error":"nope","status":500}"#))
        XCTAssertNil(FreeTierConfFile(dump: "not json"))
    }

    func testAnEncryptedConfigOpensNothing() {
        let sealed = FreeTierConfFile(ini: "RCLONE_ENCRYPT_V0:\nabc=")
        XCTAssertTrue(sealed.remoteNames.isEmpty)
        XCTAssertNil(FreeTierRules.roots(of: "nas:", conf: sealed))
    }

    // MARK: - Storage

    @MainActor
    func testThePinRoamsAndTheNewerChoiceWins() throws {
        let suite = "freetier-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let kvs = LocalOnlyKVS.make()
        let store = FreeRemoteStore(defaults: defaults, kvs: kvs)
        XCTAssertEqual(store.load(), FreeTierRules.Pin())

        store.save(.init(name: "nas", since: now))
        XCTAssertEqual(store.load(), FreeTierRules.Pin(name: "nas", since: now))

        let elsewhere = FreeRemoteStore(defaults: nil, kvs: kvs)
        XCTAssertEqual(elsewhere.load().name, "nas")
        elsewhere.save(.init(name: "cloud", since: now.addingTimeInterval(60)))
        XCTAssertEqual(store.load().name, "cloud")
    }
}
