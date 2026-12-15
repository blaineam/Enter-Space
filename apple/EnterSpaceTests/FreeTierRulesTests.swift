import XCTest
@testable import EnterSpace

private struct MapConf: FreeTierConf {
    var map: [String: [String: String]]
    func type(of remote: String) -> String? { map[remote]?["type"] }
    func option(_ key: String, of remote: String) -> String { map[remote]?[key] ?? "" }
}

final class FreeTierRulesTests: XCTestCase {
    private let conf = MapConf(map: [
        "gdrive": ["type": "drive"], "dbx": ["type": "dropbox"],
        "secret": ["type": "crypt", "remote": "gdrive:enc"],
        "secret2": ["type": "crypt", "remote": "secret:more"],
        "dbxcrypt": ["type": "crypt", "remote": "dbx:"],
        "both": ["type": "union", "upstreams": "gdrive:a dbx:b:ro"],
        "mix": ["type": "combine", "upstreams": "one=gdrive:a two=secret:"],
        "loop1": ["type": "alias", "remote": "loop2:"], "loop2": ["type": "alias", "remote": "loop1:"],
        "disk": ["type": "local"],
    ])

    func testRoots() {
        XCTAssertEqual(FreeTierRules.roots(of: "gdrive:Photos", conf: conf), ["gdrive"])
        XCTAssertEqual(FreeTierRules.roots(of: "secret2:x", conf: conf), ["gdrive"])
        XCTAssertEqual(FreeTierRules.roots(of: "both:", conf: conf), ["dbx", "gdrive"])
        XCTAssertEqual(FreeTierRules.roots(of: "mix:", conf: conf), ["gdrive"])
        XCTAssertEqual(FreeTierRules.roots(of: "loop1:", conf: conf), [])
        XCTAssertEqual(FreeTierRules.roots(of: "/Users/me", conf: conf), [])
        XCTAssertEqual(FreeTierRules.roots(of: "disk:x", conf: conf), [])
        XCTAssertEqual(FreeTierRules.roots(of: "nope:", conf: conf), ["nope"])
    }

    func testOneRemotePlusCryptLayersIsFree() {
        var free: String? = nil
        for spec in ["gdrive:Photos", "secret:a", "secret2:b", "gdrive:other"] {
            let v = FreeTierRules.remotes(freeRemote: free, roots: FreeTierRules.roots(of: spec, conf: conf), paid: false)
            XCTAssertTrue(v.allowed, spec)
            if let c = v.claim { free = c }
        }
        XCTAssertEqual(free, "gdrive")
    }

    func testSecondRealRemoteIsPaid() {
        let v = FreeTierRules.remotes(freeRemote: "gdrive", roots: FreeTierRules.roots(of: "dbx:", conf: conf), paid: false)
        XCTAssertEqual(v, .init(allowed: false, feature: .moreRemotes))
        XCTAssertFalse(FreeTierRules.remotes(freeRemote: "gdrive", roots: FreeTierRules.roots(of: "dbxcrypt:", conf: conf), paid: false).allowed)
        XCTAssertFalse(FreeTierRules.remotes(freeRemote: nil, roots: FreeTierRules.roots(of: "both:", conf: conf), paid: false).allowed)
        XCTAssertTrue(FreeTierRules.remotes(freeRemote: "gdrive", roots: ["dbx"], paid: true).allowed)
    }

    func testManualTasksAreFreeAndEveryAutomationIsPaid() {
        let none: (FreeTierFeature) -> Bool = { _ in false }
        let all: (FreeTierFeature) -> Bool = { _ in true }
        for t in FreeTierRules.Trigger.allCases {
            let v = FreeTierRules.task(trigger: t, paid: none)
            if t == .manual { XCTAssertTrue(v.allowed) } else { XCTAssertEqual(v.feature, .automation, "\(t)") }
            XCTAssertTrue(FreeTierRules.task(trigger: t, isBackup: true, paid: all).allowed, "\(t)")
        }
        XCTAssertEqual(FreeTierRules.task(trigger: .manual, isBackup: true, paid: none).feature, .backups)
        XCTAssertEqual(FreeTierRules.Trigger.allCases.filter(\.isAutomation).count, FreeTierRules.Trigger.allCases.count - 1)
    }

    func testFreeKeepsTwoSavedTasks() {
        XCTAssertTrue(FreeTierRules.moreTasks(existing: 1, paid: { _ in false }).allowed)
        XCTAssertEqual(FreeTierRules.moreTasks(existing: 2, paid: { _ in false }).feature, .moreTasks)
        XCTAssertTrue(FreeTierRules.moreTasks(existing: 9, paid: { _ in true }).allowed)
    }

    func testManualRunOncePerDay() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(FreeTierRules.manualRun(last: nil, now: t0, paid: { _ in false }).verdict.allowed)
        let r = FreeTierRules.manualRun(last: t0, now: t0.addingTimeInterval(3600), paid: { _ in false })
        XCTAssertEqual(r.verdict.feature, .automation)
        XCTAssertEqual(r.nextAt, t0.addingTimeInterval(24 * 3600))
        XCTAssertTrue(FreeTierRules.manualRun(last: t0, now: t0.addingTimeInterval(24 * 3600), paid: { _ in false }).verdict.allowed)
        XCTAssertTrue(FreeTierRules.manualRun(last: t0, now: t0, paid: { _ in true }).verdict.allowed)
    }

    func testLapsedSubscriberHidesOtherAccountsAndPicksTheFirst() {
        let names = ["secret", "dbx", "gdrive", "dbxcrypt", "disk"]
        XCTAssertEqual(FreeTierRules.firstAccount(names: names, conf: conf), "dbx")
        XCTAssertEqual(FreeTierRules.hiddenRemotes(names: names, conf: conf, free: "gdrive"), ["dbx", "dbxcrypt"])
        XCTAssertEqual(FreeTierRules.hiddenRemotes(names: names, conf: conf, free: "dbx"), ["secret", "gdrive"])
        XCTAssertNil(FreeTierRules.firstAccount(names: ["disk", "secret"], conf: conf))
    }

    func testFreeRemoteChangesOnceADay() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let pin = FreeTierRules.Pin(name: "gdrive", since: t0)
        XCTAssertEqual(FreeTierRules.repin(pin, to: "dbx", now: t0.addingTimeInterval(23 * 3600)),
                       .failure(.tooSoon(retryAt: t0.addingTimeInterval(24 * 3600))))
        XCTAssertEqual(try FreeTierRules.repin(pin, to: "dbx", now: t0.addingTimeInterval(24 * 3600)).get().name, "dbx")
        XCTAssertEqual(try FreeTierRules.repin(FreeTierRules.Pin(), to: "dbx", now: t0).get().name, "dbx")
        XCTAssertEqual(try FreeTierRules.repin(pin, to: "gdrive", now: t0).get(), pin)
    }

    func testDeletingThePinnedRemoteIsNotAFreeSwap() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let gone = FreeTierRules.Pin(name: "gone", since: t0)
        XCTAssertEqual(FreeTierRules.effectivePin(gone, conf: conf, now: t0.addingTimeInterval(3600)), "gone")
        XCTAssertNil(FreeTierRules.effectivePin(gone, conf: conf, now: t0.addingTimeInterval(25 * 3600)))
        XCTAssertEqual(FreeTierRules.effectivePin(.init(name: "gdrive", since: t0), conf: conf, now: t0.addingTimeInterval(1000 * 3600)), "gdrive")
    }

    func testKeptItemsCannotWiden() {
        XCTAssertTrue(FreeTierRules.keptEditAllowed(oldRoots: ["a", "b"], newRoots: ["a"], oldAuto: true, newAuto: true))
        XCTAssertFalse(FreeTierRules.keptEditAllowed(oldRoots: ["a"], newRoots: ["a", "b"], oldAuto: false, newAuto: false))
        XCTAssertFalse(FreeTierRules.keptEditAllowed(oldRoots: ["a"], newRoots: ["a"], oldAuto: false, newAuto: true))
    }

    func testUncoveredAccountOpensReadOnly() {
        XCTAssertTrue(FreeTierRules.isReadOnly(roots: ["dbx"], freeRemote: "gdrive", paid: false))
        XCTAssertFalse(FreeTierRules.isReadOnly(roots: ["gdrive"], freeRemote: "gdrive", paid: false))
        XCTAssertFalse(FreeTierRules.isReadOnly(roots: ["dbx"], freeRemote: "gdrive", paid: true))
    }
}
