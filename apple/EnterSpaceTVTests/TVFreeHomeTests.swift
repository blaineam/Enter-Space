//
//  TVFreeHomeTests.swift
//  EnterSpaceTVTests
//
//  The free Apple TV home: what it lists, what a press does, what the add form
//  offers, and that it renders. Hermetic: in-memory stores, preset
//  configuration, no rclone server.
//

import Testing
import Foundation
import SwiftUI
@testable import EnterSpaceTV

private let freeNow = Date(timeIntervalSince1970: 1_800_000_000)

private let oneAccount = FreeTierConfFile(ini: """
[nas]
type = sftp
[vault]
type = crypt
remote = nas:p
""")

private let severalAccounts = FreeTierConfFile(ini: """
[cloud]
type = b2
[files]
type = local
[nas]
type = sftp
[nick]
type = alias
remote = nas:
[secret]
type = sftp
[vault]
type = crypt
remote = nas:p
""")

@MainActor
struct TVFreeHomeLogicTests {

    private func press(_ name: String, _ conf: FreeTierConfFile,
                       pin: String? = nil) -> TVFreeHomeLogic.Press {
        TVFreeHomeLogic.press(name, conf: conf,
                              pin: FreeTierRules.Pin(name: pin, since: pin == nil ? nil : freeNow),
                              hidden: ["secret"], now: freeNow)
    }

    @Test func theOnlyAccountOpensAndIsPinned() {
        #expect(press("nas", oneAccount) == .open(claim: "nas"))
        #expect(press("vault", oneAccount) == .open(claim: "nas"))
    }

    @Test func severalAccountsAskFirstThenLockTheRest() {
        #expect(press("nas", severalAccounts) == .choose("nas"))
        #expect(press("vault", severalAccounts) == .locked)
        #expect(press("nas", severalAccounts, pin: "nas") == .open(claim: nil))
        #expect(press("vault", severalAccounts, pin: "nas") == .open(claim: nil))
        #expect(press("cloud", severalAccounts, pin: "nas") == .choose("cloud"))
        #expect(press("nick", severalAccounts, pin: "nas") == .locked)
        #expect(press("vault", severalAccounts, pin: "cloud") == .locked)
    }

    @Test func hiddenAndLocalEntriesNeverAppear() {
        let names = TVFreeHomeLogic.listed(severalAccounts, hidden: ["secret"])
        #expect(names == ["cloud", "nas", "nick", "vault"])
        #expect(press("secret", severalAccounts, pin: "nas") == .locked)
        #expect(press("files", severalAccounts, pin: "nas") == .locked)
    }

    private func pinned(_ name: String) -> FreeTierRules.Pin {
        FreeTierRules.Pin(name: name, since: freeNow)
    }

    @Test func aRemovedFreeRemoteCanBeAddedBackUnderItsName() {
        let conf = FreeTierConfFile(ini: "[nas2]\ntype = sftp")
        #expect(TVFreeHomeLogic.accountAdd(conf, pin: pinned("nas"), now: freeNow) == .named("nas"))
        #expect(TVFreeHomeLogic.message(conf, pin: pinned("nas"), hidden: [], now: freeNow)
            == .removed("nas", retryAt: freeNow.addingTimeInterval(FreeTierRules.freeRemoteCooldown)))
        let limits = TVFreeFormLimits(step: .account, reservedNames: ["nas2"], requiredName: "nas")
        #expect(limits.nameProblem("nas") == nil)
        #expect(limits.nameProblem("other") != nil)
    }

    @Test func aHiddenRemoteIsNotARemovedOne() {
        for pin in [pinned("nas"), FreeTierRules.Pin()] {
            #expect(TVFreeHomeLogic.accountAdd(oneAccount, pin: pin, now: freeNow) == nil)
            #expect(TVFreeHomeLogic.message(oneAccount, pin: pin, hidden: ["nas"], now: freeNow) == .hidden)
            #expect(TVFreeHomeLogic.layerTargets(oneAccount, pin: pin, hidden: ["nas"], now: freeNow) == nil)
        }
    }

    @Test func severalAccountsAreAskedToChooseOne() {
        #expect(TVFreeHomeLogic.message(severalAccounts, pin: FreeTierRules.Pin(),
                                        hidden: [], now: freeNow) == .chooseOne)
        #expect(TVFreeHomeLogic.accountAdd(FreeTierConfFile(ini: ""), pin: FreeTierRules.Pin(),
                                           now: freeNow) == .anyName)
    }

    @Test func aLayerNeedsItsStorage() {
        let layer = TVFreeFormLimits(step: .layer, pickableNames: ["nas"])
        #expect(layer.targetProblem(nil) != nil)
        #expect(layer.targetProblem("") != nil)
        #expect(layer.targetProblem("cloud:x") != nil)
        #expect(layer.targetProblem("nas:x") == nil)
        #expect(TVFreeFormLimits(step: .account).targetProblem(nil) == nil)
    }

    @Test func onlyLayersThatLeadNowhereCanBeDeletedWhileLocked() {
        let conf = FreeTierConfFile(ini: """
        [both]
        type = union
        upstreams = a: b:
        [empty]
        type = crypt
        [orphan]
        type = crypt
        remote = gone:x
        [over]
        type = crypt
        remote = both:x
        """)
        #expect(TVFreeHomeLogic.isBrokenLayer("empty", conf: conf))
        #expect(TVFreeHomeLogic.isBrokenLayer("orphan", conf: conf))
        #expect(!TVFreeHomeLogic.isBrokenLayer("over", conf: conf))
        #expect(!TVFreeHomeLogic.isBrokenLayer("both", conf: conf))
    }

    @Test func theAddFormOffersOnlyWhatIsFree() {
        let account = TVFreeFormLimits(step: .account)
        #expect(account.offers("sftp"))
        #expect(!account.offers("crypt"))
        #expect(!account.offers("alias"))
        #expect(!account.offers("union"))
        #expect(!account.offers("local"))
        #expect(!account.offers("drive"))
        let layer = TVFreeFormLimits(step: .layer)
        #expect(layer.offers("crypt"))
        #expect(!layer.offers("sftp"))
        #expect(!layer.offers("alias"))
    }

    @Test func theAddFormNeverWritesOverARemote() {
        let limits = TVFreeFormLimits(step: .account, reservedNames: ["nas"])
        #expect(limits.nameProblem("NAS") != nil)
        #expect(limits.nameProblem("a:b") != nil)
        #expect(limits.nameProblem("fresh") == nil)
    }
}

@MainActor
@Suite(.serialized)
struct TVFreeHomeHostedTests {

    private func home(_ conf: FreeTierConfFile) -> some View {
        TVFreeHomeView(presetConf: conf,
                       store: FreeRemoteStore(defaults: nil, kvs: LocalOnlyKVS.make()))
            .environmentObject(RcloneManager())
            .environmentObject(FavoritesManager.shared)
    }

    @Test func rendersEmptySingleAndSeveralRemotes() async {
        for conf in [FreeTierConfFile(ini: ""), oneAccount, severalAccounts] {
            await TVViewHost.session(home(conf)) { host in
                #expect(host.renderedViewCount > 3)
            }
        }
    }

    @Test func plansOverTheFreeHomeHaveAWayBack() async {
        await TVViewHost.session(TVPaywallView(onBack: {})) { host in
            #expect(host.renderedViewCount > 3)
        }
    }
}
