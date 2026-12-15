//
//  OfflineChangeJournalTests.swift
//  EnterSpaceTests
//
//  Changes made in Files / the Finder while a remote is unreachable, and what
//  happens when they are run again (replayed) after it returns:
//    - the journal: what is remembered about a waiting change, that it is
//      encrypted at rest, survives the extension being killed mid-replay, and
//      is never created or written by a reader;
//    - the replay rules: an interrupted replay that already uploaded is not
//      uploaded twice; a create, rename, edit or delete that meets something
//      new on the service keeps both versions or is refused, never overwrites
//      or deletes;
//    - which failures leave a change waiting.
//
//  Per-test temp directories and a fixed KEK: no Keychain, no app group.
//

import XCTest
@testable import EnterSpace

final class OfflineChangeJournalTests: XCTestCase {

    typealias Server = FileProviderVersioning.ServerState

    private var dir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "offline-change-test-password" }
    private let t0 = Date(timeIntervalSince1970: 2_000_000_000)

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineChangeJournalTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    /// A journal as a fresh process would open it.
    private func journal(readOnly: Bool = false, kek override: EncryptedSQLiteKEKSource?? = nil) -> OfflineChangeJournal {
        let source: EncryptedSQLiteKEKSource? = override ?? kek
        return OfflineChangeJournal(directory: dir, kekSource: { source }, readOnly: readOnly)
    }

    @discardableResult
    private func fail(_ journal: OfflineChangeJournal, _ kind: OfflineChange.Kind, _ identifier: String,
                      at date: Date, base: String? = "2026-06-11T10:00:00Z", error: String = "dial tcp: connection refused") -> OfflineChange? {
        journal.recordFailure(kind: kind, identifier: identifier, isFolder: false, baseModTime: base, baseSize: 10, size: 12, error: error, now: date)
    }

    // MARK: - Journal

    func testAnUntouchedJournalCreatesNothing() {
        let j = journal()
        XCTAssertEqual(j.all(), [])
        XCTAssertNil(j.pendingEntry(kind: .modify, identifier: "Drive/a.txt"))
        j.resolve(kind: .modify, identifier: "Drive/a.txt")
        j.recordOutcome(kind: .modify, identifier: "Drive/a.txt", state: .keptBoth, note: "x")
        XCTAssertEqual(j.prune(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "a successful operation must not create the journal")
    }

    func testAFailedChangeIsRememberedAndCountsItsAttempts() throws {
        let j = journal()
        let first = try XCTUnwrap(fail(j, .modify, "Drive/Docs/a.txt", at: t0))
        XCTAssertEqual(first.attempts, 1)
        XCTAssertEqual(first.state, .pending)
        XCTAssertEqual(first.remote, "Drive")
        XCTAssertEqual(first.path, "Docs/a.txt")
        XCTAssertEqual(first.name, "a.txt")

        let second = try XCTUnwrap(fail(j, .modify, "Drive/Docs/a.txt", at: t0.addingTimeInterval(60), base: "LATER", error: "i/o timeout"))
        XCTAssertEqual(second.attempts, 2)
        XCTAssertEqual(second.firstAttempt, t0, "the first attempt's time is what a replayed folder delete is judged against")
        XCTAssertEqual(second.lastAttempt, t0.addingTimeInterval(60))
        XCTAssertEqual(second.baseModTime, "2026-06-11T10:00:00Z", "and the version it was first based on is kept")
        XCTAssertEqual(second.lastError, "i/o timeout")
        XCTAssertEqual(j.all().count, 1)

        // A different operation on the same item is its own entry.
        fail(j, .delete, "Drive/Docs/a.txt", at: t0)
        XCTAssertEqual(j.all().count, 2)
        XCTAssertEqual(j.pending.count, 2)
    }

    func testSuccessForgetsTheChange() {
        let j = journal()
        fail(j, .create, "Drive/new.txt", at: t0)
        fail(j, .modify, "Drive/a.txt", at: t0)
        j.resolve(kind: .create, identifier: "Drive/new.txt")
        XCTAssertEqual(j.all().map(\.identifier), ["Drive/a.txt"])
        j.resolve(kind: .modify, identifier: "Drive/a.txt")
        XCTAssertEqual(j.all(), [])
        XCTAssertNil(j.pendingEntry(kind: .modify, identifier: "Drive/a.txt"))
    }

    func testAnInterruptedReplayIsStillAReplayInTheNextProcess() throws {
        // First process: the change fails offline.
        fail(journal(), .modify, "Drive/a.txt", at: t0)
        // Second process: the replay starts (sees the entry), uploads, and is
        // killed before the operation completes: nothing is recorded.
        XCTAssertNotNil(journal().pendingEntry(kind: .modify, identifier: "Drive/a.txt"))
        // Third process: the entry is still there, with the first attempt's
        // time and base, so this run is again treated as a replay.
        let again = try XCTUnwrap(journal().pendingEntry(kind: .modify, identifier: "Drive/a.txt"))
        XCTAssertEqual(again.firstAttempt, t0)
        XCTAssertEqual(again.attempts, 1)
        XCTAssertEqual(again.baseModTime, "2026-06-11T10:00:00Z")
    }

    func testAnOutcomeOtherThanSuccessIsKeptForTheRecord() throws {
        let j = journal()
        fail(j, .modify, "Drive/a.txt", at: t0)
        j.recordOutcome(kind: .modify, identifier: "Drive/a.txt", state: .keptBoth, note: "uploaded as a (Conflict).txt", now: t0.addingTimeInterval(100))
        let kept = try XCTUnwrap(j.all().first)
        XCTAssertEqual(kept.state, .keptBoth)
        XCTAssertEqual(kept.note, "uploaded as a (Conflict).txt")
        XCTAssertNil(kept.lastError)
        XCTAssertEqual(j.pending, [])
        XCTAssertNil(j.pendingEntry(kind: .modify, identifier: "Drive/a.txt"), "a resolved entry does not make the next save a replay")

        // The operation then completes without error: the record stays.
        j.resolve(kind: .modify, identifier: "Drive/a.txt")
        XCTAssertEqual(j.all().count, 1)

        // A first attempt that ends this way was never waiting: nothing is recorded.
        j.recordOutcome(kind: .delete, identifier: "Drive/other.txt", state: .refused, note: "no")
        XCTAssertEqual(j.all().count, 1)

        // A later failure of the same operation starts a fresh pending entry.
        let fresh = try XCTUnwrap(fail(j, .modify, "Drive/a.txt", at: t0.addingTimeInterval(500)))
        XCTAssertEqual(fresh.state, .pending)
        XCTAssertEqual(fresh.attempts, 1)
        XCTAssertEqual(fresh.firstAttempt, t0.addingTimeInterval(500))
    }

    func testResolvedEntriesExpireAndCanBeDismissedButPendingOnesCannot() {
        let j = journal()
        fail(j, .modify, "Drive/a.txt", at: t0)
        fail(j, .delete, "Drive/b.txt", at: t0)
        j.recordOutcome(kind: .delete, identifier: "Drive/b.txt", state: .refused, note: "changed", now: t0)

        let pendingID = OfflineChangeJournal.key(kind: .modify, identifier: "Drive/a.txt")
        let refusedID = OfflineChangeJournal.key(kind: .delete, identifier: "Drive/b.txt")
        j.dismissResolved(id: pendingID)
        XCTAssertEqual(j.all().count, 2, "the system still holds a pending change")

        XCTAssertEqual(j.prune(now: t0.addingTimeInterval(OfflineChangeJournal.resolvedLifetime - 1)), 2)
        XCTAssertEqual(j.prune(now: t0.addingTimeInterval(OfflineChangeJournal.resolvedLifetime + 1)), 1)
        XCTAssertEqual(j.all().map(\.id), [pendingID])

        j.recordOutcome(kind: .modify, identifier: "Drive/a.txt", state: .keptBoth, note: "x", now: t0)
        j.dismissResolved(id: pendingID)
        XCTAssertEqual(j.all(), [])
        _ = refusedID
    }

    func testTheJournalIsEncryptedAtRest() throws {
        let j = journal()
        fail(j, .create, "SecretRemote/Private Folder/passport-scan.pdf", at: t0, error: "lookup secret.example.com: no such host")
        let url = try XCTUnwrap(j.fileURL)
        for file in [url.path, url.path + "-wal"] where FileManager.default.fileExists(atPath: file) {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: file))
            for needle in ["passport-scan", "Private Folder", "SecretRemote", "secret.example.com"] {
                XCTAssertNil(bytes.range(of: Data(needle.utf8)), "\(needle) is readable in \((file as NSString).lastPathComponent)")
            }
        }
        // A wrong or missing key reads nothing and does not disturb the file.
        XCTAssertEqual(journal(kek: .some(.rotatingPassword { "another password" })).all(), [])
        XCTAssertEqual(journal(kek: .some(nil)).all(), [])
        XCTAssertNil(fail(journal(kek: .some(nil)), .modify, "Drive/x", at: t0), "no key: the journal does nothing")
        XCTAssertEqual(journal().all().count, 1)
    }

    func testAReaderNeverCreatesOrWrites() {
        let reader = journal(readOnly: true)
        XCTAssertEqual(reader.all(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))

        let writer = journal()
        fail(writer, .modify, "Drive/a.txt", at: t0)
        XCTAssertNil(fail(reader, .modify, "Drive/b.txt", at: t0))
        reader.resolve(kind: .modify, identifier: "Drive/a.txt")
        reader.dismissResolved(id: OfflineChangeJournal.key(kind: .modify, identifier: "Drive/a.txt"))
        XCTAssertEqual(reader.all().map(\.identifier), ["Drive/a.txt"])
        // The reader sees what the writer adds next (another process, in production).
        fail(writer, .delete, "Drive/c.txt", at: t0.addingTimeInterval(1))
        XCTAssertEqual(reader.all().map(\.identifier), ["Drive/a.txt", "Drive/c.txt"])
    }

    func testLongErrorTextIsTrimmed() throws {
        let j = journal()
        let change = try XCTUnwrap(fail(j, .modify, "Drive/a.txt", at: t0, error: String(repeating: "x", count: 5_000)))
        XCTAssertEqual(change.lastError?.count, OfflineChangeJournal.maxErrorLength)
    }

    // MARK: - Replay: an interrupted run that already uploaded

    func testAnUploadThatAlreadyArrivedIsRecognised() {
        let saved = Date(timeIntervalSince1970: 1_781_172_000)   // 2026-06-11T10:00:00Z
        let same = Server(modTime: "2026-06-11T10:00:00Z", size: 120)
        XCTAssertTrue(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [saved], server: same))
        // A service that rounds to the second still matches.
        XCTAssertTrue(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [saved.addingTimeInterval(0.7)], server: same))
        // Any one of the dates the upload may carry is enough.
        XCTAssertTrue(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [nil, saved.addingTimeInterval(500), saved], server: same))

        XCTAssertFalse(OfflineReplay.isOwnFinishedUpload(localSize: 121, localDates: [saved], server: same), "another size is another file")
        XCTAssertFalse(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [saved.addingTimeInterval(5)], server: same), "another date is another save")
        XCTAssertFalse(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [saved], server: nil))
        XCTAssertFalse(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [nil], server: same))
        XCTAssertFalse(OfflineReplay.isOwnFinishedUpload(localSize: 120, localDates: [saved], server: Server(modTime: "not a date", size: 120)))
    }

    func testReplayedCreate() {
        let saved = Date(timeIntervalSince1970: 1_781_172_000)
        XCTAssertEqual(OfflineReplay.create(localSize: 10, localDates: [saved], server: nil), .upload)
        XCTAssertEqual(OfflineReplay.create(localSize: 10, localDates: [saved], server: Server(modTime: "2026-06-11T10:00:00Z", size: 10)),
                       .alreadyUploaded, "the interrupted run's own upload is not duplicated")
        XCTAssertEqual(OfflineReplay.create(localSize: 10, localDates: [saved], server: Server(modTime: "2026-06-12T08:00:00Z", size: 10)),
                       .keepBoth, "someone else's file under that name is never overwritten")
        XCTAssertEqual(OfflineReplay.create(localSize: 10, localDates: [saved], server: Server(modTime: "2026-06-11T10:00:00Z", size: 99)), .keepBoth)
    }

    func testReplayedModify() {
        let saved = Date(timeIntervalSince1970: 1_781_172_000)
        XCTAssertEqual(OfflineReplay.modify(localSize: 10, localDates: [saved], server: Server(modTime: "2026-06-11T10:00:00Z", size: 10)), .alreadyUploaded)
        // Anything else goes to the ordinary conflict check.
        XCTAssertEqual(OfflineReplay.modify(localSize: 10, localDates: [saved], server: Server(modTime: "2026-06-12T08:00:00Z", size: 10)), .proceed)
        XCTAssertEqual(OfflineReplay.modify(localSize: 10, localDates: [saved], server: nil), .proceed)
        // That check keeps both when the service changed under the edit.
        XCTAssertEqual(FileProviderVersioning.resolveModify(base: "2026-06-10T00:00:00Z", baseSize: 8,
                                                             server: Server(modTime: "2026-06-12T08:00:00Z", size: 30), failOnConflict: false), .keepBoth)
        XCTAssertEqual(FileProviderVersioning.resolveModify(base: "2026-06-10T00:00:00Z", baseSize: 8,
                                                             server: Server(modTime: "2026-06-10T00:00:00Z", size: 8), failOnConflict: false), .upload)
    }

    // MARK: - An upload whose version could not be read back

    func testAnUnconfirmedUploadIsRecognisedLaterAndIsNotAWaitingChange() throws {
        let uploaded = Date(timeIntervalSince1970: 1_781_172_000.4)   // 2026-06-11T10:00:00.4Z
        let provisional = OfflineReplay.provisionalVersion(uploadedDate: uploaded)
        XCTAssertNotNil(provisional.parseRcloneModTime(), "the provisional version must read as one of ours")
        XCTAssertLessThanOrEqual(abs(try XCTUnwrap(provisional.parseRcloneModTime()).timeIntervalSince(uploaded)), 1)

        let j = journal()
        j.noteUnconfirmedUpload(identifier: "Drive/a.txt", provisionalVersion: provisional, size: 120, uploadedDate: uploaded, started: t0.addingTimeInterval(-3), now: t0)
        XCTAssertEqual(j.pending, [], "bookkeeping, not a change waiting to upload")
        XCTAssertNil(j.pendingEntry(kind: .modify, identifier: "Drive/a.txt"))

        // Only while the system still holds that provisional version.
        let record = try XCTUnwrap(j.unconfirmedUpload(identifier: "Drive/a.txt", version: provisional))
        XCTAssertNil(j.unconfirmedUpload(identifier: "Drive/a.txt", version: "2026-06-12T08:00:00Z"))
        XCTAssertNil(j.unconfirmedUpload(identifier: "Drive/b.txt", version: provisional))
        XCTAssertNil(j.unconfirmedUpload(identifier: "Drive/a.txt", version: nil))

        // The service kept sub-second precision, so its date is not the
        // provisional version: an ordinary comparison calls that a change...
        let server = Server(modTime: "2026-06-11T10:00:00.400Z", size: 120)
        XCTAssertTrue(FileProviderVersioning.serverChanged(base: provisional, baseSize: nil, server: server))
        // ...but it is the upload on record.
        XCTAssertTrue(OfflineReplay.isTheUnconfirmedUpload(record, server: server))
        // Someone else's edit since is still a change.
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: Server(modTime: "2026-06-11T10:07:00Z", size: 120)))
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: Server(modTime: "2026-06-11T10:00:00.400Z", size: 999)))
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: nil))
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(nil, server: server))

        // A service that stamps files with their arrival time (plain WebDAV)
        // dates its copy while the upload ran: also the upload on record.
        func at(_ offset: TimeInterval) -> Server {
            let formatter = ISO8601DateFormatter()
            return Server(modTime: formatter.string(from: t0.addingTimeInterval(offset)), size: 120)
        }
        XCTAssertTrue(OfflineReplay.isTheUnconfirmedUpload(record, server: at(-2)))
        XCTAssertTrue(OfflineReplay.isTheUnconfirmedUpload(record, server: at(3)), "the two clocks may differ a little")
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: at(60)), "an edit a minute later is someone else's")
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: at(-60)))
        XCTAssertFalse(OfflineReplay.isTheUnconfirmedUpload(record, server: Server(modTime: at(0).modTime, size: 121)))

        // Once the real version is read the record is dropped; otherwise it expires.
        j.forget(kind: .unconfirmedUpload, identifier: "Drive/a.txt")
        XCTAssertEqual(j.all(), [])
        j.noteUnconfirmedUpload(identifier: "Drive/a.txt", provisionalVersion: provisional, size: 120, uploadedDate: uploaded, started: t0.addingTimeInterval(-3), now: t0)
        XCTAssertEqual(j.prune(now: t0.addingTimeInterval(OfflineChangeJournal.resolvedLifetime + 1)), 0)
    }

    // MARK: - Replay: delete

    func testAReplayedFileDeleteIsRefusedWhenTheFileChanged() {
        let base = "2026-06-10T00:00:00Z"
        XCTAssertEqual(OfflineReplay.deleteFile(base: base, baseSize: 8, server: Server(modTime: base, size: 8)), .delete)
        XCTAssertEqual(OfflineReplay.deleteFile(base: base, baseSize: 8, server: nil), .alreadyGone)
        guard case .refuse = OfflineReplay.deleteFile(base: base, baseSize: 8, server: Server(modTime: "2026-06-12T08:00:00Z", size: 8)) else {
            return XCTFail("a file edited on the service after the delete must be kept")
        }
        guard case .refuse = OfflineReplay.deleteFile(base: base, baseSize: 8, server: Server(modTime: base, size: 900)) else {
            return XCTFail("a file replaced with the same date but another size must be kept")
        }
        // With no base version there is nothing to compare: the delete goes ahead.
        XCTAssertEqual(OfflineReplay.deleteFile(base: nil, baseSize: nil, server: Server(modTime: base, size: 8)), .delete)
    }

    func testAReplayedFolderDeleteIsRefusedWhenSomethingWasAddedOrChanged() {
        let asked = Date(timeIntervalSince1970: 1_781_172_000)   // 2026-06-11T10:00:00Z
        let old = "2026-06-01T00:00:00Z"
        let unchanged: [(relative: String, isDir: Bool, modTime: String)] = [
            ("a.txt", false, old), ("sub", true, "2026-06-20T00:00:00Z"), ("sub/b.txt", false, old),
        ]
        XCTAssertEqual(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: ["a.txt", "sub"], tree: unchanged, truncated: false), .delete)
        XCTAssertEqual(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: nil, tree: unchanged, truncated: false), .delete)
        XCTAssertEqual(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: [], tree: [], truncated: false), .delete)

        func refused(_ decision: OfflineReplay.Delete) -> Bool { if case .refuse = decision { return true } else { return false } }
        // A child the system never showed: added on the service.
        XCTAssertTrue(refused(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: ["a.txt", "sub"],
                                                         tree: unchanged + [("new.txt", false, old)], truncated: false)))
        // A file anywhere inside modified after the delete was asked.
        XCTAssertTrue(refused(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: ["a.txt", "sub"],
                                                         tree: [("a.txt", false, old), ("sub", true, old), ("sub/b.txt", false, "2026-06-11T10:00:05Z")],
                                                         truncated: false)))
        // Too large to check: keep it.
        XCTAssertTrue(refused(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: nil, tree: unchanged, truncated: true)))
        // A folder's own date changing (as it does when the service touches it) is not a change to its contents.
        XCTAssertEqual(OfflineReplay.deleteFolder(firstAttempt: asked, knownChildren: ["sub"], tree: [("sub", true, "2026-07-01T00:00:00Z")], truncated: false), .delete)
    }

    func testARefusedDeleteCanBeLookedUpAndForgotten() {
        let j = journal()
        fail(j, .delete, "Drive/a.txt", at: t0)
        j.recordOutcome(kind: .delete, identifier: "Drive/a.txt", state: .refused, note: "changed", now: t0)
        // Not pending any more, but still on record: a re-sent delete with the
        // same stale base must meet the same refusal.
        XCTAssertNil(j.pendingEntry(kind: .delete, identifier: "Drive/a.txt"))
        XCTAssertEqual(j.entry(kind: .delete, identifier: "Drive/a.txt")?.state, .refused)
        XCTAssertNil(j.entry(kind: .delete, identifier: "Drive/b.txt"))
        // A delete the user makes afterwards goes through, and the record goes with it.
        j.forget(kind: .delete, identifier: "Drive/a.txt")
        XCTAssertEqual(j.all(), [])
    }

    func testWhatIsKnownAboutAnItemTheCacheForgot() {
        typealias E = FolderChangeLogic.Entry
        let listed = E(isDir: false, modTime: "2026-06-10T00:00:00Z", size: 8)
        // Nothing on disk: nothing known (the caller then falls back).
        XCTAssertNil(FileProviderLogic.lastKnownItem(uploadedVersion: nil, listed: nil, isPackage: false))
        // The folder's last listing.
        let fromListing = FileProviderLogic.lastKnownItem(uploadedVersion: nil, listed: listed, isPackage: false)
        XCTAssertEqual(fromListing?.modTime, "2026-06-10T00:00:00Z")
        XCTAssertEqual(fromListing?.size, 8)
        // An upload made since that listing is newer knowledge; its size is not known.
        let fromUpload = FileProviderLogic.lastKnownItem(uploadedVersion: "2026-06-12T08:00:00Z", listed: listed, isPackage: false)
        XCTAssertEqual(fromUpload?.modTime, "2026-06-12T08:00:00Z")
        XCTAssertEqual(fromUpload?.size, -1)
        XCTAssertEqual(fromUpload?.isDir, false)
        // The listing describes that same upload: its size is used.
        XCTAssertEqual(FileProviderLogic.lastKnownItem(uploadedVersion: "2026-06-10T00:00:00Z", listed: listed, isPackage: false)?.size, 8)
        XCTAssertEqual(FileProviderLogic.lastKnownItem(uploadedVersion: "2026-06-12T08:00:00Z", listed: nil, isPackage: true)?.isDir, true)
    }

    // MARK: - Replay: rename

    func testAReplayedRenameNeverLandsOnSomethingElse() {
        XCTAssertEqual(OfflineReplay.rename(sourceExists: true, destinationExists: false), .rename)
        XCTAssertEqual(OfflineReplay.rename(sourceExists: true, destinationExists: true), .keepBoth)
        XCTAssertEqual(OfflineReplay.rename(sourceExists: false, destinationExists: true), .alreadyDone,
                       "an interrupted run that already renamed it")
        XCTAssertEqual(OfflineReplay.rename(sourceExists: false, destinationExists: false), .rename)
    }

    // MARK: - Which failures leave a change waiting

    func testWhichFailuresLeaveAChangeWaiting() {
        XCTAssertTrue(OfflineReplay.leavesChangePending(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        XCTAssertTrue(OfflineReplay.leavesChangePending(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        XCTAssertTrue(OfflineReplay.leavesChangePending(domain: FileProviderLogic.fileProviderErrorDomain, code: FileProviderLogic.serverUnreachableCode))
        XCTAssertTrue(OfflineReplay.leavesChangePending(domain: "rclone", code: 1), "an unclassified failure is retried by the system")
        // Refusals end the operation.
        XCTAssertFalse(OfflineReplay.leavesChangePending(domain: FileProviderLogic.fileProviderErrorDomain, code: -1005))   // noSuchItem
        XCTAssertFalse(OfflineReplay.leavesChangePending(domain: FileProviderLogic.fileProviderErrorDomain, code: -1006))   // deletionRejected
        XCTAssertFalse(OfflineReplay.leavesChangePending(domain: "com.blainemiller.ReSpace", code: -1001))
        XCTAssertFalse(OfflineReplay.leavesChangePending(domain: NSPOSIXErrorDomain, code: Int(EBUSY)))
    }

    func testAFailedUploadIsJudgedByItsCause() {
        // Uploads are reported to the system as "not connected" whatever went
        // wrong; only the cause says whether the remote was unreachable.
        func upload(cause: String) -> NSError {
            NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [
                NSLocalizedDescriptionKey: "Upload failed for a.txt",
                NSUnderlyingErrorKey: NSError(domain: "rclone", code: 1, userInfo: [NSLocalizedDescriptionKey: cause]),
            ])
        }
        XCTAssertTrue(FileProviderLogic.isRemoteUnreachable(upload(cause: "Put \"http://nas/a.txt\": dial tcp 10.0.0.10:80: connect: connection refused")))
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(upload(cause: "507 Insufficient Storage")))
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(upload(cause: "403 Forbidden")))
    }
}
