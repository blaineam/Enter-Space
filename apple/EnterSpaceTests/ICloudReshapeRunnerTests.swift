//
//  ICloudReshapeRunnerTests.swift
//  EnterSpaceTests
//
//  The EXECUTOR half of the iCloud destination reshape, driven end to end
//  against an in-memory destination.
//
//  `ICloudDestinationReshapeTests` pins every DECISION — plans, refusals,
//  ordering, resume, retry policy. What it cannot reach is the runner that
//  carries those decisions out: the dry run's listings and their bounds, the
//  pause, the journal written after every verified step, the folder merge and
//  its leftovers, the post-repair read-back and the merge of the two jobs.
//  Those used to be reachable only through the owner's real syncs and real
//  remotes, i.e. never.
//
//  Everything here goes through `ICloudReshapeEnvironment` with
//  `FakeReshapeEnvironment`: a tree held in memory, a scripted RC server, a
//  sync list that is just an array, and a throwaway UserDefaults suite for the
//  journal. No rclone, no network, no App Group, no Keychain. Waits are zero
//  (`Timing.instant`); the few tests that exercise a BOUND use bounds of a few
//  milliseconds against a listing that never answers, so the outcome cannot
//  depend on scheduling.
//

#if os(macOS)

import XCTest
@testable import EnterSpace

// MARK: - The fake world

/// A plain error carrying exactly the text the classifiers will read.
private struct FakeRemoteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
final class FakeReshapeEnvironment: ICloudReshapeEnvironment {

    // MARK: The destination, in memory

    /// Per remote: directories and files (path → size), remote-relative, no
    /// leading or trailing slash. The remote root ("") always exists.
    private(set) var dirs: [String: Set<String>] = [:]
    private(set) var files: [String: [String: Int64]] = [:]

    func addDirectory(_ remote: String, _ path: String) {
        var current = norm(path)
        while !current.isEmpty {
            dirs[remote, default: [""]].insert(current)
            current = parent(current)
        }
        dirs[remote, default: [""]].insert("")
    }

    func addFile(_ remote: String, _ path: String, size: Int64) {
        let p = norm(path)
        addDirectory(remote, parent(p))
        files[remote, default: [:]][p] = size
    }

    func exists(_ remote: String, _ path: String) -> Bool {
        let p = norm(path)
        return isDir(remote, p) || files[remote]?[p] != nil
    }

    func isDir(_ remote: String, _ path: String) -> Bool {
        let p = norm(path)
        return p.isEmpty || dirs[remote]?.contains(p) == true
    }

    /// Every path under `root`, relative to it, for assertions.
    func tree(_ remote: String, under root: String) -> [String] {
        let base = norm(root)
        let prefix = base.isEmpty ? "" : base + "/"
        let all = (dirs[remote] ?? []).map { $0 + "/" } + (files[remote] ?? [:]).keys.map { $0 }
        return all
            .filter { $0.hasPrefix(prefix) && $0 != prefix }
            .map { String($0.dropFirst(prefix.count)) }
            .sorted()
    }

    private func norm(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<slash])
    }

    private func name(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    private func children(_ remote: String, _ path: String) -> [DirectRemoteFile] {
        let p = norm(path)
        let dirRows = (dirs[remote] ?? []).filter { !$0.isEmpty && parent($0) == p }.map {
            DirectRemoteFile(path: $0, name: name($0), size: -1, modTime: "",
                             isDirectory: true, mimeType: nil)
        }
        let fileRows = (files[remote] ?? [:]).filter { parent($0.key) == p }.map {
            DirectRemoteFile(path: $0.key, name: name($0.key), size: $0.value, modTime: "",
                             isDirectory: false, mimeType: nil)
        }
        return (dirRows + fileRows).sorted { $0.name < $1.name }
    }

    private func descendants(_ remote: String, _ path: String) -> (dirs: [String], files: [String]) {
        let prefix = norm(path) + "/"
        return ((dirs[remote] ?? []).filter { $0.hasPrefix(prefix) }.sorted(),
                (files[remote] ?? [:]).keys.filter { $0.hasPrefix(prefix) }.sorted())
    }

    /// Relocate a directory's whole subtree, merging into `target` if it is
    /// already there. Leaves the source directory itself in place.
    private func moveContents(_ remote: String, from source: String, to target: String,
                              except sticky: Set<String> = []) {
        let s = norm(source), t = norm(target)
        addDirectory(remote, t)
        let (subdirs, subfiles) = descendants(remote, s)
        for file in subfiles where !sticky.contains(file) {
            let size = files[remote]![file]!
            files[remote]![file] = nil
            addFile(remote, t + file.dropFirst(s.count), size: size)
        }
        for dir in subdirs {
            addDirectory(remote, t + dir.dropFirst(s.count))
        }
        // Remove source subdirectories that are now empty, deepest first.
        for dir in subdirs.sorted(by: { $0.count > $1.count }) where children(remote, dir).isEmpty {
            dirs[remote]!.remove(dir)
        }
    }

    // MARK: Scripting

    /// `remote:path` listings that never answer. `onHang` fires when one is
    /// issued.
    var hangingListings: Set<String> = []
    var onHang: (() -> Void)?
    private(set) var hungCompletions: [(Result<[DirectRemoteFile], Error>) -> Void] = []
    /// `remote:path` → error text for a listing.
    var listErrors: [String: String] = [:]
    /// Source path → queued error texts, one per move call, thrown BEFORE the
    /// move does anything.
    var moveFailures: [String: [String]] = [:]
    /// Source paths whose move copies but never removes the source.
    var copyOnlyMoves: Set<String> = []
    /// Directory sources whose rename leaves an empty husk behind (the Go
    /// binding's ignored purge error).
    var huskOnDirectoryMove: Set<String> = []
    /// Object-store semantics: `mkdir` is a no-op.
    var mkdirIsInvisible = false
    /// Called after every successful move, to make the world change mid-run.
    var afterMove: ((_ source: String, _ target: String) -> Void)?
    /// Paths `delete` refuses with this message.
    var deleteErrors: [String: String] = [:]
    /// Source path → error thrown AFTER the move has landed (the reply was
    /// lost on the way back). Consumed once.
    var failAfterMoving: [String: String] = [:]
    /// Called with `remote:path` before every in-process listing.
    var beforeList: ((String) -> Void)?

    var goQueueOccupant: DirectRcloneInterface.GoQueueOccupant?
    var serverRunning = true
    var syncMoveAvailable = true
    /// Files `sync/move` will not move (full paths), so the job fails.
    var syncMoveSticky: Set<String> = []
    var rcListError: String?
    var rcMoveFileError: String?
    var configText = ""
    /// `config/get` answers, by remote name.
    var configSections: [String: [String: String]] = [:]
    var sizingErrors: [String: String] = [:]
    var sizingIncomplete: Set<String> = []

    // MARK: Recorded

    private(set) var listCalls: [String] = []
    private(set) var moves: [(source: String, target: String)] = []
    private(set) var deletes: [String] = []
    private(set) var mkdirs: [String] = []
    private(set) var rcCalls: [String] = []

    // MARK: rclone, in process

    func listFiles(remote: String, path: String,
                   onStart: (() -> Void)?,
                   completion: @escaping (Result<[DirectRemoteFile], Error>) -> Void) {
        let key = "\(remote):\(norm(path))"
        beforeList?(key)
        listCalls.append(key)
        onStart?()
        if hangingListings.contains(key) {
            hungCompletions.append(completion)
            onHang?()
            return
        }
        if let message = listErrors[key] {
            completion(.failure(FakeRemoteError(message: message)))
            return
        }
        guard isDir(remote, path) else {
            completion(.failure(FakeRemoteError(message: "directory not found")))
            return
        }
        completion(.success(children(remote, path)))
    }

    /// Let every hung listing come back now (empty), as a late Go call would.
    func releaseHungListings() {
        let pending = hungCompletions
        hungCompletions = []
        for completion in pending { completion(.success([])) }
    }

    func createDirectory(remote: String, path: String) async throws {
        mkdirs.append(norm(path))
        if !mkdirIsInvisible { addDirectory(remote, path) }
    }

    func moveServerSide(remote: String, sourcePath: String, targetPath: String) async throws {
        let s = norm(sourcePath), t = norm(targetPath)
        if var queued = moveFailures[s], !queued.isEmpty {
            let message = queued.removeFirst()
            moveFailures[s] = queued
            throw FakeRemoteError(message: message)
        }
        if let size = files[remote]?[s] {
            addFile(remote, t, size: size)
            if !copyOnlyMoves.contains(s) { files[remote]![s] = nil }
        } else if isDir(remote, s), !s.isEmpty {
            moveContents(remote, from: s, to: t)
            if !copyOnlyMoves.contains(s) && !huskOnDirectoryMove.contains(s) {
                dirs[remote]!.remove(s)
            }
        } else {
            throw FakeRemoteError(message: "object not found")
        }
        moves.append((s, t))
        afterMove?(s, t)
        if let message = failAfterMoving.removeValue(forKey: s) {
            throw FakeRemoteError(message: message)
        }
    }

    func delete(remote: String, path: String, isDirectory: Bool) async throws {
        let p = norm(path)
        deletes.append(p)
        if let message = deleteErrors[p] { throw FakeRemoteError(message: message) }
        if isDirectory {
            guard isDir(remote, p), !p.isEmpty else {
                throw FakeRemoteError(message: "directory not found")
            }
            guard children(remote, p).isEmpty else {
                throw FakeRemoteError(message: "directory not empty")
            }
            dirs[remote]!.remove(p)
        } else {
            guard files[remote]?[p] != nil else { throw FakeRemoteError(message: "object not found") }
            files[remote]![p] = nil
        }
    }

    func listBackupContents(remote: String, snapshotPath: String,
                            maxEntries: Int) async throws -> DirectRcloneInterface.CheckedBackupContents {
        let p = norm(snapshotPath)
        if let message = sizingErrors[p] { throw FakeRemoteError(message: message) }
        let (subdirs, subfiles) = descendants(remote, p)
        let items = subdirs.map {
            BackupContentItem(path: String($0.dropFirst(p.count + 1)), name: name($0),
                              isDir: true, size: 0, modTime: "")
        } + subfiles.map {
            BackupContentItem(path: String($0.dropFirst(p.count + 1)), name: name($0),
                              isDir: false, size: files[remote]![$0]!, modTime: "")
        }
        return .init(items: items, complete: !sizingIncomplete.contains(p))
    }

    func loadConfig() -> String { configText }

    // MARK: rclone RC server

    func ensureServerRunning() async -> Bool { serverRunning }

    private var nextJobID = 1
    private var jobSucceeded: [Int: Bool] = [:]
    private var lastJobTransfers = 0
    private var lastJobBytes: Int64 = 0

    func rcRequest<T: Decodable>(_ query: String, json: Data?, timeout: TimeInterval,
                                 decodeAs: T.Type,
                                 completion: @escaping (T?, Error?) -> Void) {
        rcCalls.append(query)
        let body = json.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        func reply(_ object: Any) {
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                completion(try JSONDecoder().decode(T.self, from: data), nil)
            } catch {
                completion(nil, error)
            }
        }
        func fail(_ message: String) { completion(nil, FakeRemoteError(message: message)) }
        func split(_ fs: Any?) -> (remote: String, path: String) {
            let text = fs as? String ?? ""
            guard let colon = text.firstIndex(of: ":") else { return (text, "") }
            return (String(text[..<colon]), String(text[text.index(after: colon)...]))
        }

        switch query {
        case "config/get":
            guard let name = body["name"] as? String, let section = configSections[name] else {
                return fail("couldn't find remote")
            }
            reply(section)
        case "operations/list":
            if let rcListError { return fail(rcListError) }
            let remote = split(body["fs"]).remote
            let path = body["remote"] as? String ?? ""
            guard isDir(remote, path) else { return fail("directory not found") }
            reply(["list": children(remote, path).map {
                ["Path": $0.path, "Name": $0.name, "Size": $0.size, "MimeType": "",
                 "ModTime": "", "IsDir": $0.isDirectory] as [String: Any]
            }])
        case "operations/movefile":
            if let rcMoveFileError { return fail(rcMoveFileError) }
            let remote = split(body["srcFs"]).remote
            let source = norm(body["srcRemote"] as? String ?? "")
            let target = norm(body["dstRemote"] as? String ?? "")
            guard let size = files[remote]?[source] else { return fail("object not found") }
            files[remote]![source] = nil
            addFile(remote, target, size: size)
            moves.append((source, target))
            reply([String: Any]())
        case "sync/move":
            guard syncMoveAvailable else { return fail("connection refused") }
            let src = split(body["srcFs"]), dst = split(body["dstFs"])
            let before = descendants(src.remote, src.path).files
            lastJobBytes = before.filter { !syncMoveSticky.contains($0) }
                .reduce(0) { $0 + (files[src.remote]![$1] ?? 0) }
            lastJobTransfers = before.filter { !syncMoveSticky.contains($0) }.count
            moveContents(src.remote, from: src.path, to: dst.path, except: syncMoveSticky)
            moves.append((norm(src.path), norm(dst.path)))
            let id = nextJobID
            nextJobID += 1
            jobSucceeded[id] = before.allSatisfy { !syncMoveSticky.contains($0) }
            reply(["jobid": id])
        case "core/stats":
            reply(["transfers": lastJobTransfers, "totalTransfers": lastJobTransfers,
                   "bytes": lastJobBytes, "totalBytes": lastJobBytes,
                   "speed": 1024.0, "errors": 0, "eta": 0.0] as [String: Any])
        case "job/status":
            let id = body["jobid"] as? Int ?? 0
            let ok = jobSucceeded[id] ?? false
            var status: [String: Any] = ["finished": true, "success": ok]
            if !ok { status["error"] = "1 file could not be moved" }
            reply(status)
        case "job/stop":
            reply([String: Any]())
        default:
            fail("unknown call \(query)")
        }
    }

    // MARK: Syncs and storage

    var scheduledSyncs: [ScheduledSync] = []
    var runningSyncIDs: Set<UUID> = []
    private(set) var syncUpdates: [ScheduledSync] = []
    var unificationSucceeds = true
    private(set) var unificationCalls = 0
    /// Ids the "merge" removes from the sync list, as the real collapse would.
    var retiredOnUnification: Set<UUID> = []

    func updateScheduledSync(_ sync: ScheduledSync) {
        syncUpdates.append(sync)
        if let index = scheduledSyncs.firstIndex(where: { $0.id == sync.id }) {
            scheduledSyncs[index] = sync
        }
    }

    func applyICloudUnificationAfterReshape() -> Bool {
        unificationCalls += 1
        guard unificationSucceeds else { return false }
        // Like the real collapse, only a destination already marked reshaped
        // is merged; another destination's pair is left alone.
        let reshaped = ICloudReshapeJournalStore.completedKeys(defaults: journalDefaults)
        scheduledSyncs.removeAll { sync in
            guard retiredOnUnification.contains(sync.id) else { return false }
            // The companion points at `<destination>/Apps`.
            let location = "\(sync.destinationRemote ?? ""):\(sync.destinationPath)"
            return reshaped.contains { location.hasPrefix($0) }
        }
        return true
    }

    var homeFolderBookmark: Data?
    var ownDevicePrefix = ""
    let journalDefaults: UserDefaults

    init(journalDefaults: UserDefaults) {
        self.journalDefaults = journalDefaults
    }
}

extension ICloudReshapeRunner.Timing {
    /// Zero-length waits everywhere. Bounds that only matter when something
    /// never answers are short but non-zero, so a listing that DOES answer
    /// (synchronously, in the fake) can never lose a race to them.
    static var instant: Self {
        var timing = Self()
        timing.listingTimeout = 30
        timing.queueWaitBudget = 30
        timing.queuePoll = 0.001
        timing.queueDrainGrace = 0.02
        timing.probeBudget = 30
        timing.syncMovePoll = 0
        timing.sweepSettle = 0
        timing.createVisibilityRetry = 0
        timing.perFileBackoff = 0
        timing.interiorTick = 3_600
        timing.stepRetryPolicy = .init(maxAttempts: 3, firstDelay: 0, multiplier: 1, maxDelay: 0)
        return timing
    }
}

// MARK: - Tests

@MainActor
final class ICloudReshapeRunnerTests: XCTestCase {

    private typealias Reshape = ICloudDestinationReshape
    private typealias Runner = ICloudReshapeRunner

    private let home = URL(fileURLWithPath: "/Users/tester")
    private let homeBookmark = Data("mobile-documents-bookmark".utf8)
    private let cloudDocsBookmark = Data("clouddocs-bookmark".utf8)

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var env: FakeReshapeEnvironment!

    override func setUp() async throws {
        suiteName = "ICloudReshapeRunnerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        env = FakeReshapeEnvironment(journalDefaults: defaults)
        env.homeFolderBookmark = homeBookmark
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        env = nil
    }

    // MARK: Fixtures

    private func primary(remote: String, destination: String) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.make(
            sourceICloudURL: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"),
            sourceBookmarkData: cloudDocsBookmark,
            destinationRemote: remote,
            destinationPath: destination
        )
        sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_000)
        sync.lastRunStatus = .completed
        sync.isEnabled = true
        return sync
    }

    private func companion(to parent: ScheduledSync) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.makeAppContainersSync(
            mobileDocumentsURL: ICloudDriveBackupTemplate.mobileDocumentsURL(homeURL: home),
            sourceBookmarkData: homeBookmark,
            destinationRemote: parent.destinationRemote,
            destinationPath: parent.destinationPath
        )
        sync.name = "\(parent.name) — App Data"
        sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_100)
        sync.lastRunStatus = .completed
        sync.isEnabled = true
        return sync
    }

    /// One seeded pair, registered with the fake, backed by `backend`.
    @discardableResult
    private func addPair(remote: String = "Vault", destination: String = "Backup/iCloud Drive",
                         backend: String = "pcloud") -> (primary: ScheduledSync, companion: ScheduledSync) {
        let p = primary(remote: remote, destination: destination)
        let c = companion(to: p)
        env.scheduledSyncs += [p, c]
        env.retiredOnUnification.insert(c.id)
        env.configText += "[\(remote)]\ntype = \(backend)\n\n"
        return (p, c)
    }

    /// The old two-job shape: CloudDocs content loose at `<dest>`, app
    /// containers under `<dest>/Apps`.
    private func seedTree(remote: String = "Vault", at dest: String = "Backup/iCloud Drive") {
        env.addFile(remote, "\(dest)/Documents/Taxes/2024.pdf", size: 2_000_000)
        env.addFile(remote, "\(dest)/Documents/notes.md", size: 4_096)
        env.addFile(remote, "\(dest)/Desktop/shot.png", size: 900_000)
        env.addFile(remote, "\(dest)/readme.txt", size: 512)
        env.addFile(remote, "\(dest)/Apps/iCloud~com~example~Notes/db.sqlite", size: 10_000_000)
        env.addFile(remote, "\(dest)/Apps/com~apple~Pages/Letter.pages", size: 30_000)
    }

    /// What a seeded tree must look like once reshaped.
    private let reshapedTree = [
        "com~apple~CloudDocs/",
        "com~apple~CloudDocs/Desktop/",
        "com~apple~CloudDocs/Desktop/shot.png",
        "com~apple~CloudDocs/Documents/",
        "com~apple~CloudDocs/Documents/Taxes/",
        "com~apple~CloudDocs/Documents/Taxes/2024.pdf",
        "com~apple~CloudDocs/Documents/notes.md",
        "com~apple~CloudDocs/readme.txt",
        "com~apple~Pages/",
        "com~apple~Pages/Letter.pages",
        "iCloud~com~example~Notes/",
        "iCloud~com~example~Notes/db.sqlite",
    ]

    private func makeRunner(_ timing: Runner.Timing = .instant) -> Runner {
        Runner(environment: env, timing: timing)
    }

    private func failure(of runner: Runner) -> Reshape.RepairFailure? {
        if case .failed(let failure) = runner.phase { return failure }
        return nil
    }

    private func journal(_ key: String = "Vault:Backup/iCloud Drive") -> Reshape.Journal? {
        ICloudReshapeJournalStore.journal(for: key, defaults: defaults)
    }

    // MARK: - Dry run

    func testDryRunPlansASeededDestinationAndChangesNothing() async {
        addPair()
        seedTree()
        let before = env.tree("Vault", under: "")
        let runner = makeRunner()

        await runner.probe()

        XCTAssertEqual(runner.phase, .ready)
        XCTAssertNotNil(runner.lastProbedAt)
        XCTAssertFalse(runner.lastProbeWasCancelled)
        XCTAssertEqual(runner.candidates.count, 1)
        let candidate = runner.candidates[0]
        XCTAssertTrue(candidate.willRun, candidate.allRefusals.map(\.explanation).joined())
        XCTAssertEqual(candidate.plan.capability, .serverSideRename)
        XCTAssertEqual(candidate.plan.moveCount, 5)
        XCTAssertEqual(candidate.primaryName, env.scheduledSyncs[0].name)
        XCTAssertFalse(candidate.historyLines.isEmpty)
        XCTAssertEqual(runner.repairableCandidates.map(\.id), [candidate.id])
        XCTAssertTrue(runner.skippedCandidates.isEmpty)
        XCTAssertEqual(candidate.displayLine, candidate.summaryLine)

        // One row per destination, named the way the user named the backup.
        XCTAssertEqual(runner.probeRows.count, 1)
        let row = runner.probeRows[0]
        XCTAssertEqual(row.stage, .planned)
        XCTAssertTrue(row.isFinished)
        XCTAssertFalse(row.isActive)
        XCTAssertEqual(row.syncName, candidate.primaryName)
        XCTAssertEqual(row.remoteLabel, "Vault")
        XCTAssertEqual(row.destinationPath, "Backup/iCloud Drive")
        XCTAssertFalse(row.onAnotherDevice)
        // Top level (Apps, Desktop, Documents, readme.txt) + Apps (2).
        XCTAssertEqual(row.entriesRead, 6)

        // Reads only: two listings, nothing moved, nothing journalled.
        XCTAssertEqual(env.listCalls, ["Vault:Backup/iCloud Drive", "Vault:Backup/iCloud Drive/Apps"])
        XCTAssertTrue(env.moves.isEmpty)
        XCTAssertTrue(env.deletes.isEmpty)
        XCTAssertEqual(env.tree("Vault", under: ""), before)
        XCTAssertNil(journal())
        XCTAssertTrue(env.syncUpdates.isEmpty, "a dry run must not pause anything")
    }

    func testDryRunWithNoSplitBackupsFindsNothing() async {
        let runner = makeRunner()
        await runner.probe()
        XCTAssertEqual(runner.phase, .ready)
        XCTAssertTrue(runner.candidates.isEmpty)
        XCTAssertTrue(runner.probeRows.isEmpty)
        XCTAssertTrue(env.listCalls.isEmpty)
    }

    func testDryRunAsksRcloneForABackendTheConfigCannotName() async {
        let pair = addPair(backend: "pcloud")
        // An encrypted conf: the text names nothing. rclone does, through a
        // crypt wrapper.
        env.configText = "RCLONE_ENCRYPT_V0:abcdef"
        env.configSections = [
            "Vault": ["type": "crypt", "remote": "Under:enc"],
            "Under": ["type": "pcloud"],
        ]
        seedTree()
        let runner = makeRunner()

        await runner.probe()

        XCTAssertEqual(runner.candidates.first?.plan.backendType, "pcloud")
        XCTAssertTrue(runner.candidates.first?.willRun == true)
        XCTAssertEqual(env.rcCalls.filter { $0 == "config/get" }.count, 2)
        XCTAssertEqual(pair.primary.destinationRemote, "Vault")
    }

    func testABackendNobodyCanNameIsRefusedNotGuessed() async {
        addPair()
        env.configText = ""
        seedTree()
        let runner = makeRunner()

        await runner.probe()

        let candidate = runner.candidates.first
        XCTAssertEqual(candidate?.plan.backendType, "")
        XCTAssertTrue(candidate?.blocked == true)
        XCTAssertTrue(candidate?.allRefusals.contains(.backendUnrecognized(type: "")) == true,
                      "\(candidate?.allRefusals ?? [])")
        XCTAssertEqual(candidate?.displayLine, candidate?.skipLine)
        XCTAssertEqual(runner.skippedCandidates.count, 1)
        XCTAssertTrue(runner.nextStepLine?.hasPrefix("None of these destinations can be repaired") == true)
    }

    func testAnUnreadableDestinationIsARefusalWithItsReason() async {
        addPair()
        seedTree()
        env.listErrors["Vault:Backup/iCloud Drive"] = "permission denied"
        let runner = makeRunner()

        await runner.probe()

        XCTAssertEqual(runner.candidates.first?.plan.refusals,
                       [.destinationUnreadable(message: "permission denied")])
        XCTAssertEqual(runner.probeRows.first?.stage, .planned)
        XCTAssertTrue(env.moves.isEmpty)
    }

    func testAnUnreadableAppsFolderStopsThatDestination() async {
        addPair()
        seedTree()
        env.listErrors["Vault:Backup/iCloud Drive/Apps"] = "rate limited"
        let runner = makeRunner()

        await runner.probe()

        XCTAssertEqual(runner.candidates.first?.plan.refusals,
                       [.destinationUnreadable(message: "rate limited")])
    }

    func testARunningSyncBlocksItsDestinationAtTheDryRun() async {
        let pair = addPair()
        seedTree()
        env.runningSyncIDs = [pair.companion.id]
        let runner = makeRunner()

        await runner.probe()

        let candidate = runner.candidates[0]
        XCTAssertTrue(candidate.blocked)
        XCTAssertFalse(candidate.willRun)
        XCTAssertEqual(candidate.preflightRefusals, [.syncIsRunning(names: [pair.companion.name])])
    }

    func testTheDryRunReadsAnExistingCloudDocsFolderToTellAStaleRecordFromTwoCopies() async {
        addPair()
        seedTree()
        // An interrupted repair left these at BOTH levels.
        env.addFile("Vault", "Backup/iCloud Drive/com~apple~CloudDocs/readme.txt", size: 512)
        let runner = makeRunner()

        await runner.probe()

        XCTAssertTrue(env.listCalls.contains("Vault:Backup/iCloud Drive/com~apple~CloudDocs"))
        let refusals = runner.candidates.first?.allRefusals ?? []
        XCTAssertFalse(refusals.isEmpty, "a pre-existing CloudDocs folder must not plan as clean")
    }

    func testAPeerDeviceDestinationIsReadLastAndMarkedAsOnAnotherMac() async {
        env.ownDevicePrefix = "__device_AAAA__"
        let peer = addPair(remote: "__device_BBBB__Ark", destination: "iCloud Drive")
        addPair(remote: "Vault", destination: "Backup/iCloud Drive")
        seedTree(remote: "__device_BBBB__Ark", at: "iCloud Drive")
        seedTree()
        let runner = makeRunner()

        await runner.probe()

        XCTAssertEqual(runner.probeRows.map(\.destinationKey),
                       ["Vault:Backup/iCloud Drive", Reshape.destinationKey(for: peer.primary)])
        XCTAssertEqual(runner.probeRows.map(\.onAnotherDevice), [false, true])
        XCTAssertEqual(runner.probeRows[1].remoteLabel, DeviceIdentifier.displayName(for: "__device_BBBB__Ark"))
        XCTAssertEqual(runner.candidates.count, 2)
    }

    // MARK: Dry run: the other transport

    func testABusyGoQueueReadsOverTheRcloneServerInstead() async {
        addPair()
        seedTree()
        env.goQueueOccupant = .init(label: "Vault:Backup (backup run)", startedAt: Date())
        let runner = makeRunner()

        await runner.probe()

        XCTAssertTrue(runner.candidates.first?.willRun == true)
        XCTAssertEqual(env.rcCalls.filter { $0 == "operations/list" }.count, 2)
        // Neither destination listing went to the busy queue (the CloudDocs
        // look is separate and absent here).
        XCTAssertTrue(env.listCalls.isEmpty, "\(env.listCalls)")
        XCTAssertTrue(runner.log.contains { $0.contains("read over the rclone server") }, "\(runner.log)")
    }

    func testWhenTheServerCannotReadEitherTheQueueIsUsedAndTheReasonRecorded() async {
        addPair()
        seedTree()
        env.goQueueOccupant = .init(label: "backup run", startedAt: Date())
        env.rcListError = "connection refused"
        let runner = makeRunner()

        await runner.probe()

        XCTAssertTrue(runner.candidates.first?.willRun == true)
        XCTAssertEqual(env.listCalls.count, 2, "falls back to the queue and waits its turn")
        XCTAssertTrue(runner.log.contains { $0.contains("could not read") && $0.contains("connection refused") },
                      "\(runner.log)")
    }

    func testAServerThatWillNotStartIsReportedAndTheQueueStillAnswers() async {
        addPair()
        seedTree()
        env.goQueueOccupant = .init(label: "backup run", startedAt: Date())
        env.serverRunning = false
        let runner = makeRunner()

        await runner.probe()

        XCTAssertTrue(runner.candidates.first?.willRun == true)
        XCTAssertTrue(runner.log.contains { $0.contains("not running and could not be started") }, "\(runner.log)")
    }

    // MARK: Dry run: bounds and cancel

    /// The first destination never answers and its Go call keeps the queue:
    /// it is refused as unreadable, and the one behind it is NOT asked — it is
    /// recorded as not read, naming what held the queue.
    func testANeverAnsweringDestinationTimesOutAndTheOneBehindIsNotAsked() async {
        let first = addPair(remote: "Alpha", destination: "iCloud Drive")
        addPair(remote: "Beta", destination: "iCloud Drive")
        seedTree(remote: "Alpha", at: "iCloud Drive")
        seedTree(remote: "Beta", at: "iCloud Drive")
        env.hangingListings = ["Alpha:iCloud Drive"]
        var timing = Runner.Timing.instant
        timing.listingTimeout = 0.02
        let runner = makeRunner(timing)

        await runner.probe()

        XCTAssertEqual(runner.probeRows.map(\.stage), [.timedOut, .notAttempted])
        XCTAssertEqual(env.listCalls, ["Alpha:iCloud Drive"], "Beta must never be asked")
        XCTAssertEqual(runner.candidates.count, 2)
        XCTAssertEqual(runner.candidates[0].plan.refusals,
                       [Reshape.listingTimedOutRefusal(path: "iCloud Drive", seconds: 0)])
        XCTAssertEqual(runner.candidates[1].plan.refusals,
                       [Reshape.listingBlockedRefusal(by: first.primary.name)])
        XCTAssertTrue(runner.log.contains { $0.contains("was not read at all") }, "\(runner.log)")
        XCTAssertTrue(runner.log.contains { $0.contains("did not answer within") }, "\(runner.log)")

        // The NEXT dry run says it is trying anyway, and — the late call
        // having come back — reads both.
        env.releaseHungListings()
        env.hangingListings = []
        await runner.probe()
        XCTAssertEqual(runner.probeRows.map(\.stage), [.planned, .planned])
    }

    func testANextDryRunWarnsAboutAListingThatNeverCameBack() async {
        addPair()
        seedTree()
        env.hangingListings = ["Vault:Backup/iCloud Drive"]
        var timing = Runner.Timing.instant
        timing.listingTimeout = 0.02
        let runner = makeRunner(timing)

        await runner.probe()
        XCTAssertEqual(runner.probeRows.first?.stage, .timedOut)

        await runner.probe()
        XCTAssertTrue(runner.log.first?.contains("never came back") == true, "\(runner.log)")
    }

    func testCancellingMidListingStopsTheDryRunAndReadsNothingElse() async {
        addPair(remote: "Alpha", destination: "iCloud Drive")
        addPair(remote: "Beta", destination: "iCloud Drive")
        seedTree(remote: "Alpha", at: "iCloud Drive")
        seedTree(remote: "Beta", at: "iCloud Drive")
        env.hangingListings = ["Alpha:iCloud Drive"]
        let runner = makeRunner()
        env.onHang = { Task { @MainActor in runner.cancel() } }

        await runner.probe()

        XCTAssertTrue(runner.lastProbeWasCancelled)
        XCTAssertEqual(runner.phase, .ready)
        XCTAssertEqual(runner.probeRows.map(\.stage), [.cancelled, .cancelled])
        XCTAssertTrue(runner.candidates.isEmpty, "a cancelled read produces no card")
        XCTAssertEqual(env.listCalls, ["Alpha:iCloud Drive"])
        XCTAssertTrue(runner.log.contains { $0.contains("Dry run cancelled") }, "\(runner.log)")
    }

    func testTheDryRunBudgetLeavesTheRestUnreadAndSaysSo() async {
        addPair(remote: "Alpha", destination: "iCloud Drive")
        addPair(remote: "Beta", destination: "iCloud Drive")
        seedTree(remote: "Alpha", at: "iCloud Drive")
        seedTree(remote: "Beta", at: "iCloud Drive")
        var timing = Runner.Timing.instant
        timing.probeBudget = -1
        let runner = makeRunner(timing)

        await runner.probe()

        XCTAssertEqual(runner.probeRows.map(\.stage), [.notAttempted, .notAttempted])
        XCTAssertEqual(runner.candidates.map(\.plan.refusals),
                       [[Reshape.listingOutOfTimeRefusal(seconds: -1)],
                        [Reshape.listingOutOfTimeRefusal(seconds: -1)]])
        XCTAssertTrue(env.listCalls.isEmpty)
    }

    func testCancelIsIgnoredWhileARepairIsRunningAndHarmlessOtherwise() {
        let runner = makeRunner()
        runner.cancel()
        XCTAssertEqual(runner.phase, .idle)
        XCTAssertFalse(runner.isRunning)
        XCTAssertFalse(runner.isProbing)
        XCTAssertFalse(runner.isSizing)
    }

    // MARK: - Measuring sizes

    func testMeasuringFillsInEveryUnmeasuredMoveAndChangesTheFingerprint() async {
        addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        let before = runner.candidates[0]
        XCTAssertTrue(before.hasUnmeasuredMoves)

        await runner.measureSizes(for: before.id)

        let after = runner.candidates[0]
        XCTAssertTrue(after.plan.sizesAreMeasured)
        XCTAssertFalse(after.hasUnmeasuredMoves)
        XCTAssertEqual(after.plan.totalBytes, 2_000_000 + 4_096 + 900_000 + 512 + 10_000_000 + 30_000)
        XCTAssertEqual(after.plan.totalFiles, 6)
        XCTAssertNotEqual(after.plan.fingerprint, before.plan.fingerprint)
        XCTAssertNil(runner.sizing, "sizing progress clears when done")
        XCTAssertTrue(runner.log.contains { $0.hasPrefix("Measured Vault:Backup/iCloud Drive") }, "\(runner.log)")
    }

    func testAnIncompleteOrFailedWalkLeavesTheMoveUnmeasured() async {
        addPair()
        seedTree()
        env.sizingIncomplete = ["Backup/iCloud Drive/Documents"]
        env.sizingErrors = ["Backup/iCloud Drive/Desktop": "timed out"]
        let runner = makeRunner()
        await runner.probe()

        await runner.measureAllSizes()

        let plan = runner.candidates[0].plan
        XCTAssertFalse(plan.sizesAreMeasured)
        let unmeasured = plan.operations.filter { !$0.sizeKnown }.map(\.sourcePath).sorted()
        XCTAssertEqual(unmeasured, ["Backup/iCloud Drive/Desktop", "Backup/iCloud Drive/Documents"])
        XCTAssertTrue(runner.log.contains { $0.contains("could not be listed all the way through") })
        XCTAssertTrue(runner.log.contains { $0.contains("Could not measure") && $0.contains("timed out") })
    }

    func testMeasuringAnUnknownDestinationDoesNothing() async {
        let runner = makeRunner()
        await runner.measureSizes(for: "Nowhere:x")
        XCTAssertNil(runner.sizing)
        XCTAssertTrue(runner.log.isEmpty)
    }

    func testMeasuringRefusesWhileAnAbandonedListingStillHoldsTheQueue() async {
        addPair()
        seedTree()
        env.hangingListings = ["Vault:Backup/iCloud Drive/Apps"]
        var timing = Runner.Timing.instant
        timing.listingTimeout = 0.02
        let runner = makeRunner(timing)
        await runner.probe()
        XCTAssertEqual(runner.probeRows.first?.stage, .timedOut)
        XCTAssertEqual(runner.probeRows.first?.entriesRead, 4, "the top level was read before Apps hung")

        await runner.measureSizes(for: "Vault:Backup/iCloud Drive")

        XCTAssertTrue(runner.log.contains { $0.contains("Sizes were not measured") }, "\(runner.log)")
    }

    // MARK: - Repair, end to end

    func testARepairReshapesTheDestinationPausesMergesAndJournals() async {
        let pair = addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        let candidate = runner.candidates[0]
        XCTAssertTrue(runner.nextStepLine?.hasPrefix("One press repairs this destination") == true)

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(runner.nextStepLine, "Repaired. Check again to see the destinations in their new shape.")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        XCTAssertTrue(runner.isConfirmed(candidate))

        // Both halves paused BEFORE the first move; only the survivor back on.
        let pauses = env.syncUpdates.prefix(2)
        XCTAssertEqual(pauses.map(\.id), [pair.primary.id, pair.companion.id])
        XCTAssertTrue(pauses.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(env.syncUpdates.last?.id, pair.primary.id)
        XCTAssertEqual(env.syncUpdates.last?.isEnabled, true)
        XCTAssertEqual(env.unificationCalls, 1)
        XCTAssertFalse(env.scheduledSyncs.contains { $0.id == pair.companion.id })

        // The journal saw every step, and the destination is marked reshaped.
        let record = journal()
        XCTAssertNotNil(record?.finishedAt)
        XCTAssertNotNil(record?.demotePhaseCompletedAt)
        XCTAssertNil(record?.lastError)
        XCTAssertEqual(Set(record?.completedOperationIDs ?? []), Set(candidate.plan.operations.map(\.id)))
        XCTAssertEqual(ICloudReshapeJournalStore.completedKeys(defaults: defaults), [candidate.id])

        // One bar, complete.
        let progress = runner.repairProgress
        XCTAssertEqual(progress?.completedSteps, progress?.totalSteps)
        XCTAssertEqual(runner.repairSchedule?.destinationCount, 1)
        XCTAssertTrue(runner.log.contains { $0.contains("is now in the unified layout") })
        XCTAssertTrue(runner.log.contains { $0.hasPrefix("Re-enabled") })

        // …and a fresh read agrees: nothing left to do.
        await runner.probe()
        // (The two jobs are one now, so there is no pair left to propose
        // anything for.)
        XCTAssertFalse(runner.candidates.contains { $0.willRun })
        XCTAssertTrue(runner.candidates.allSatisfy { $0.plan.alreadyReshaped })
    }

    func testARepairOfTwoDestinationsRunsBothUnderOneSchedule() async {
        addPair(remote: "Alpha", destination: "iCloud Drive")
        addPair(remote: "Beta", destination: "Backups/iCloud Drive")
        seedTree(remote: "Alpha", at: "iCloud Drive")
        seedTree(remote: "Beta", at: "Backups/iCloud Drive")
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Alpha", under: "iCloud Drive"), reshapedTree)
        XCTAssertEqual(env.tree("Beta", under: "Backups/iCloud Drive"), reshapedTree)
        XCTAssertEqual(runner.repairSchedule?.destinationCount, 2)
        XCTAssertEqual(env.unificationCalls, 2)
    }

    func testRepairWithNothingRepairableDoesNothing() async {
        let runner = makeRunner()
        await runner.repairAll()
        XCTAssertEqual(runner.phase, .idle)
        XCTAssertNil(runner.repairSchedule)
    }

    /// An object store: no folder rename. Folders go through rclone's own
    /// `sync/move` job, and the emptied top folder is removed afterwards.
    func testOnACopyThenDeleteBackendFoldersMoveThroughAnRcloneJob() async {
        addPair(backend: "s3")
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        XCTAssertEqual(runner.candidates.first?.plan.capability, .serverSideCopyThenDelete)

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        XCTAssertEqual(env.rcCalls.filter { $0 == "sync/move" }.count, 4, "one job per folder")
        XCTAssertTrue(env.rcCalls.contains("core/stats"))
        XCTAssertTrue(env.rcCalls.contains("job/status"))
    }

    /// A job that leaves something behind is run again, once; a job that
    /// still cannot move it is not looped on — the folder is handed to the
    /// item-by-item walk, which finishes the work.
    func testASyncMoveThatCannotEmptyAFolderFallsBackToItemByItem() async {
        addPair(backend: "s3")
        seedTree()
        env.syncMoveSticky = ["Backup/iCloud Drive/Documents/notes.md"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        XCTAssertTrue(runner.log.contains { $0.contains("rclone's move of") }, "\(runner.log)")
        XCTAssertTrue(runner.log.contains { $0.contains("item by item") }, "\(runner.log)")
        // Two jobs for the stuck folder (the second pass picks up nothing new),
        // one each for the others — never an unbounded loop.
        XCTAssertLessThanOrEqual(env.rcCalls.filter { $0 == "sync/move" }.count, 6)
        XCTAssertNil(journal()?.lastError)
        XCTAssertEqual(env.unificationCalls, 1)
    }

    /// No RC server at all: the folder is walked here — files in parallel,
    /// folders in order — and the emptied folders are removed.
    func testWithoutTheRcloneServerFoldersAreMovedItemByItem() async {
        addPair(backend: "s3")
        seedTree()
        env.syncMoveAvailable = false
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        XCTAssertTrue(runner.log.contains { $0.contains("item by item") }, "\(runner.log)")
    }

    /// Inside the item-by-item walk a file whose first move fails gets its own
    /// attempts — the second through the RC server's typed `movefile`.
    func testAFileThatFailsOnceInsideAMergeIsMovedOnItsNextAttempt() async {
        addPair(backend: "s3")
        seedTree()
        env.syncMoveAvailable = false
        env.moveFailures["Backup/iCloud Drive/Documents/notes.md"] = ["is a file not a directory"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertTrue(env.rcCalls.contains("operations/movefile"))
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
    }

    /// The typed RC call failing too falls back to the bridge on that attempt.
    func testWhenTheTypedMoveAlsoFailsTheBridgeIsTriedAgainOnTheSameAttempt() async {
        addPair(backend: "s3")
        seedTree()
        env.syncMoveAvailable = false
        env.rcMoveFileError = "object not found"
        env.moveFailures["Backup/iCloud Drive/Documents/notes.md"] = ["connection reset"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
    }

    /// A file that never moves exhausts its own attempts and fails the step,
    /// leaving everything that did move where it was put.
    func testAFileThatNeverMovesFailsTheStepAndSaysWhy() async {
        addPair(backend: "s3")
        seedTree()
        env.syncMoveAvailable = false
        env.serverRunning = false
        env.moveFailures["Backup/iCloud Drive/Documents/notes.md"] = Array(repeating: "access denied", count: 20)
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertTrue(failure.reason.contains("access denied"), failure.reason)
        XCTAssertTrue(env.exists("Vault", "Backup/iCloud Drive/Documents/notes.md"), "nothing deleted")
    }

    // MARK: Repair: rename backends

    /// The Go binding's folder rename "succeeded" but left an empty husk. The
    /// runner looks, finishes the job, and does not report two copies.
    func testAnEmptyHuskAfterAFolderRenameIsFinishedRatherThanReported() async {
        addPair()
        seedTree()
        env.huskOnDirectoryMove = ["Backup/iCloud Drive/Documents"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        XCTAssertTrue(runner.log.contains { $0.contains("is still listed after the folder move reported success") },
                      "\(runner.log)")
    }

    /// Resume: a folder's destination already exists (an earlier attempt got
    /// part of the way), so the contents are merged into it rather than
    /// renamed onto it.
    func testAFolderWhoseTargetAlreadyExistsIsMergedIntoIt() async {
        addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        // Between the read and the press: the target appears, with part of
        // the folder already in it.
        env.addFile("Vault", "Backup/iCloud Drive/com~apple~CloudDocs/Documents/Taxes/2024.pdf", size: 2_000_000)
        _ = try? await env.delete(remote: "Vault", path: "Backup/iCloud Drive/Documents/Taxes/2024.pdf",
                                  isDirectory: false)

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
    }

    /// Object-store `mkdir` is a no-op: the empty CloudDocs folder is never
    /// visible. That is recorded and the repair continues — the next step's
    /// own verification is the real proof.
    func testAnInvisibleEmptyFolderIsNotTreatedAsAFailedCreate() async {
        addPair()
        seedTree()
        env.mkdirIsInvisible = true
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertTrue(runner.log.contains { $0.contains("is not visible yet after being created") }, "\(runner.log)")
    }

    // MARK: Repair: retry and reconciliation

    func testATransientMoveFailureIsRetriedAndTheRepairFinishes() async {
        addPair()
        seedTree()
        env.moveFailures["Backup/iCloud Drive/readme.txt"] = ["connection reset by peer"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertTrue(runner.log.contains { $0.hasPrefix("↻") && $0.contains("attempt 2 of 3") }, "\(runner.log)")
        XCTAssertTrue(runner.log.contains { $0.contains("(on attempt 2)") }, "\(runner.log)")
    }

    /// A move whose reply was lost but which DID land is confirmed at the
    /// destination on the next attempt, not repeated.
    func testAMoveThatLandedButReportedFailureIsReconciledNotRepeated() async {
        addPair()
        seedTree()
        env.failAfterMoving["Backup/iCloud Drive/readme.txt"] = "i/o timeout"
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.moves.filter { $0.source == "Backup/iCloud Drive/readme.txt" }.count, 1,
                       "an already-landed move must not be issued again")
        XCTAssertTrue(runner.log.contains { $0.contains("had in fact completed") }, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
    }

    /// A copy that never removed its source: two copies may exist, so the
    /// step stops — never retried, nothing deleted — and the card says where
    /// things stand.
    func testACopyThatLeavesItsSourceStopsTheRepairWithTwoCopiesNamed() async {
        let pair = addPair()
        seedTree()
        env.copyOnlyMoves = ["Backup/iCloud Drive/readme.txt"]
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertEqual(runner.currentFailure, failure)
        XCTAssertTrue(runner.nextStepLine?.hasPrefix("The repair stopped part-way") == true)
        XCTAssertTrue(failure.reason.contains("readme.txt"), failure.reason)
        XCTAssertEqual(failure.destinationKey, "Vault:Backup/iCloud Drive")
        XCTAssertTrue(failure.state.contains { $0.contains(pair.primary.name) } ||
                      failure.remedies.contains { !$0.isEmpty })
        XCTAssertTrue(env.exists("Vault", "Backup/iCloud Drive/readme.txt"))
        XCTAssertTrue(env.exists("Vault", "Backup/iCloud Drive/com~apple~CloudDocs/readme.txt"))
        XCTAssertEqual(journal()?.lastError, failure.reason)
        XCTAssertNotNil(journal()?.completedOperationIDs.first, "the steps before it are journalled")
        XCTAssertEqual(env.unificationCalls, 0)
        // Paused, and left paused.
        XCTAssertTrue(env.scheduledSyncs.allSatisfy { !$0.isEnabled })
        XCTAssertFalse(runner.isRunning)
    }

    /// A folder emptied by its move whose husk the backend refuses to remove
    /// fails the step with the backend's own reason, and nothing is lost.
    func testAnEmptiedFolderTheBackendWillNotRemoveFailsWithItsReason() async {
        addPair()
        seedTree()
        env.huskOnDirectoryMove = ["Backup/iCloud Drive/Desktop"]
        env.deleteErrors["Backup/iCloud Drive/Desktop"] = "permission denied"
        env.syncMoveAvailable = false
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertTrue(failure.reason.contains("permission denied"), failure.reason)
        XCTAssertTrue(env.exists("Vault", "Backup/iCloud Drive/com~apple~CloudDocs/Desktop/shot.png"))
    }

    /// The backend says the emptied folder is gone but it is still listed:
    /// that is an empty husk, and it must be described as one — never as
    /// "two copies may exist".
    func testAnEmptyHuskIsReportedAsCosmeticNotAsTwoCopies() async {
        addPair()
        seedTree()
        env.huskOnDirectoryMove = ["Backup/iCloud Drive/Desktop"]
        env.deleteErrors["Backup/iCloud Drive/Desktop"] = "directory not found"
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertTrue(failure.reason.contains("now-empty folder"), failure.reason)
        XCTAssertFalse(failure.reason.contains("two copies may exist"), failure.reason)
    }

    /// Something lands in `Apps` after its containers were promoted: the one
    /// delete in the reshape refuses, because the folder is not empty.
    func testAnAppsFolderThatIsNoLongerEmptyIsNeverDeleted() async {
        addPair()
        seedTree()
        env.afterMove = { [env] source, _ in
            if source == "Backup/iCloud Drive/Apps/iCloud~com~example~Notes" {
                env?.addFile("Vault", "Backup/iCloud Drive/Apps/late.txt", size: 1)
            }
        }
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertTrue(failure.reason.contains("late.txt"), failure.reason)
        XCTAssertTrue(env.exists("Vault", "Backup/iCloud Drive/Apps/late.txt"))
    }

    // MARK: Repair: the last-moment checks and the tail

    func testASyncThatStartsAfterTheDryRunStopsTheRepairBeforeAnythingMoves() async {
        let pair = addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        env.runningSyncIDs = [pair.primary.id]

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.stepDescription, "Last-moment safety check")
        XCTAssertTrue(failure.reason.contains(pair.primary.name), failure.reason)
        XCTAssertTrue(env.moves.isEmpty)
        XCTAssertTrue(env.syncUpdates.isEmpty, "nothing paused either")
        XCTAssertNil(journal())
    }

    func testAPairThatVanishedAfterTheDryRunStopsTheRepair() async {
        addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        env.scheduledSyncs = []

        await runner.repairAll()

        XCTAssertEqual(failure(of: runner)?.stepDescription, "Last-moment safety check")
        XCTAssertTrue(env.moves.isEmpty)
    }

    func testAFailedMergeOfTheTwoJobsIsAFailureEvenThoughTheTreeIsReshaped() async {
        addPair()
        seedTree()
        env.unificationSucceeds = false
        let runner = makeRunner()
        await runner.probe()

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.stepDescription, "Merging the two backups")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        // The destination itself is done and marked so.
        XCTAssertNotNil(journal()?.finishedAt)
        XCTAssertFalse(ICloudReshapeJournalStore.completedKeys(defaults: defaults).isEmpty)
        XCTAssertTrue(env.scheduledSyncs.allSatisfy { !$0.isEnabled }, "both stay off")
    }

    func testAReadBackThatDoesNotShowTheMergedLayoutFailsTheTail() async {
        addPair()
        seedTree()
        let runner = makeRunner()
        await runner.probe()
        // Every step verifies; then the read-back of the whole destination
        // fails, so the merged layout is never OBSERVED.
        var rootReadsAfterAppsRemoved = 0
        env.beforeList = { [env] key in
            guard let env, env.deletes.contains("Backup/iCloud Drive/Apps"),
                  key == "Vault:Backup/iCloud Drive" else { return }
            rootReadsAfterAppsRemoved += 1
            // The first is the step's own verification; the second is the
            // read-back.
            if rootReadsAfterAppsRemoved == 2 {
                env.listErrors[key] = "i/o timeout"
            }
        }

        await runner.repairAll()

        guard let failure = failure(of: runner) else { return XCTFail("expected a failure: \(runner.log)") }
        XCTAssertEqual(failure.stepDescription, "Checking the new layout")
        XCTAssertTrue(failure.reason.contains("does not show the merged layout"), failure.reason)
        XCTAssertNil(journal()?.finishedAt)
        XCTAssertEqual(journal()?.lastError, failure.reason)
        XCTAssertTrue(ICloudReshapeJournalStore.completedKeys(defaults: defaults).isEmpty,
                      "never marked reshaped on the strength of counting our own successes")
        XCTAssertEqual(env.unificationCalls, 0)
    }

    // MARK: Retry after a failure

    func testRetryRereadsAndFinishesOnlyTheWorkThatIsLeft() async {
        addPair()
        seedTree()
        env.copyOnlyMoves = ["Backup/iCloud Drive/readme.txt"]
        let runner = makeRunner()
        await runner.probe()
        await runner.repairAll()
        XCTAssertNotNil(failure(of: runner))
        let movesBefore = env.moves.count

        // The owner clears the duplicate by hand, as the card tells them to.
        env.copyOnlyMoves = []
        try? await env.delete(remote: "Vault", path: "Backup/iCloud Drive/readme.txt", isDirectory: false)

        await runner.retryAfterFailure()

        XCTAssertEqual(runner.phase, .finished, "\(runner.log)")
        XCTAssertEqual(env.tree("Vault", under: "Backup/iCloud Drive"), reshapedTree)
        // Nothing already done was repeated: the earlier moves are not reissued.
        let repeated = env.moves.dropFirst(movesBefore).filter { move in
            env.moves.prefix(movesBefore).contains { $0.source == move.source }
        }
        XCTAssertTrue(repeated.isEmpty, "\(repeated)")
    }

    func testRetryStopsWhenTheFreshReadRefuses() async {
        let pair = addPair()
        seedTree()
        env.copyOnlyMoves = ["Backup/iCloud Drive/readme.txt"]
        let runner = makeRunner()
        await runner.probe()
        await runner.repairAll()
        XCTAssertNotNil(failure(of: runner))

        env.runningSyncIDs = [pair.primary.id]
        let movesBefore = env.moves.count
        await runner.retryAfterFailure()

        XCTAssertEqual(env.moves.count, movesBefore, "a refusal stops the retry before anything moves")
        XCTAssertTrue(runner.log.contains { $0.hasPrefix("Repair not continued") }, "\(runner.log)")
    }

    func testRetryWithoutAFailureDoesNothing() async {
        let runner = makeRunner()
        await runner.retryAfterFailure()
        XCTAssertEqual(runner.phase, .idle)
        XCTAssertTrue(env.listCalls.isEmpty)
    }

    // MARK: - Small pure pieces of the runner

    func testMissingObjectAndDirectoryPhrasingsDrivingTheDeletes() {
        let missingDir = FakeRemoteError(message: "Directory does not exist. (2005)")
        let missingObject = FakeRemoteError(message: "object not found")
        let failedLook = FakeRemoteError(message: "failed to list directory: permission denied")
        XCTAssertTrue(Runner.describesAMissingDirectory(missingDir))
        XCTAssertTrue(Runner.describesAMissingObject(missingDir))
        XCTAssertFalse(Runner.describesAMissingDirectory(missingObject))
        XCTAssertTrue(Runner.describesAMissingObject(missingObject))
        XCTAssertFalse(Runner.describesAMissingObject(failedLook))
    }

    func testReshapeErrorsDescribeThemselves() {
        typealias E = Runner.ReshapeError
        XCTAssertTrue(E.malformedOperation("x").localizedDescription.contains("‘x’"))
        XCTAssertTrue(E.notFoundAfterOperation("a/b").localizedDescription.contains("not there afterwards"))
        XCTAssertTrue(E.sourceStillPresent(source: "a", target: "b").localizedDescription.contains("two copies"))
        XCTAssertFalse(E.emptySourceRemains(source: "a", target: "b").localizedDescription.contains("two copies"))
        XCTAssertTrue(E.appsFolderNotEmpty(["x", "y"]).localizedDescription.contains("x, y"))
        XCTAssertTrue(E.cancelledMidMerge(moved: 3, of: 9).localizedDescription.contains("3 of 9"))
        let many = E.folderNotEmptyAfterMerge(folder: "f", names: (1...7).map { "n\($0)" })
        XCTAssertTrue(many.localizedDescription.contains("and 2 more"), many.localizedDescription)
        let few = E.folderNotEmptyAfterMerge(folder: "f", names: ["one"])
        XCTAssertFalse(few.localizedDescription.contains("more"))
    }

    func testSharedRunnerUsesTheLiveEnvironmentAndTiming() {
        XCTAssertTrue(Runner.shared.environment is LiveICloudReshapeEnvironment)
        XCTAssertEqual(Runner.shared.timing.listingTimeout, 45)
        XCTAssertEqual(Runner.shared.timing.stepRetryPolicy, Runner.stepRetryPolicy)
    }
}

#endif
