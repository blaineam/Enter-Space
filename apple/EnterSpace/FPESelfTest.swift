//
//  FPESelfTest.swift
//  EnterSpace (macOS, DEBUG + ES_FSKIT_TEST only)
//
//  The in-app half of `Scripts/fpe-tests/run.mjs` (Soren suite `fpe`).
//
//  WHY IN-APP. A File Provider domain's files belong to the app that owns the
//  domain. Any OTHER process touching ~/Library/CloudStorage/<domain> — a
//  harness script, Terminal — makes macOS ask the owner "… would like to access
//  files managed by …" (and the owner does not grant broad file access to
//  tooling). The providing app itself may coordinate on its own domain freely,
//  so the operations run here, inside the isolated "Enter Space FSKit Test"
//  variant (own bundle id, own App Group, own File Provider extension, own
//  domain), and the harness only checks the BACKEND (a loopback
//  `rclone serve webdav` directory it owns) and this file's JSON report.
//
//  Never compiled into a shipping build: the whole file is DEBUG && ES_FSKIT_TEST
//  && macOS, and it only runs when launched with `-ESFPESelfTest <runID>`.
//
//  Each step is bounded; a hang in fileproviderd is a reported failure, and the
//  remaining steps are skipped rather than stacked on a wedged domain.
//

#if os(macOS) && DEBUG && ES_FSKIT_TEST
import AppKit
import CryptoKit
import FileProvider
import Foundation

enum FPESelfTest {
    /// `-ESFPESelfTest <runID>` on the command line.
    static var requestedRunID: String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-ESFPESelfTest"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
    /// The webdav remote the harness provisioned (`-ESFPERemote <name>`).
    static var remote: String {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "-ESFPERemote"), i + 1 < args.count { return args[i + 1] }
        return "fpetest_a"
    }

    /// `-ESFPEBench <count>`: run the small-file throughput step with that many files.
    static let benchCount: Int? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-ESFPEBench"), i + 1 < args.count, let n = Int(args[i + 1]), n > 0 else { return nil }
        return n
    }()

    /// `-ESFPESoftScale <0..1>`: shrinks the waits of the soft steps (fileproviderd's working-set
    /// pacing makes them run to their full 2-4 minute timeout in practice). 1 = the full waits.
    static let softScale: Double = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-ESFPESoftScale"), i + 1 < args.count,
              let v = Double(args[i + 1]), v > 0, v <= 1 else { return 1 }
        return v
    }()
    @TaskLocal static var pollScale: Double = 1

    struct Step: Codable {
        let name: String
        var ok: Bool
        var ms: Int
        var detail: String
        var soft: Bool
    }
    struct Report: Codable {
        let runID: String
        var ok: Bool
        var finished: Bool
        var domainURL: String?
        var steps: [Step]
    }

    final class Box: @unchecked Sendable { var report: Report; init(_ r: Report) { report = r } }

    /// Kicks the self-test off the main actor and quits the app when it is done.
    @MainActor static func start(setUp: @escaping @Sendable () async -> Void,
                                 loadRemotes: @escaping @Sendable () -> Void) {
        guard let runID = requestedRunID else { return }
        Task.detached(priority: .userInitiated) {
            let box = Box(Report(runID: runID, ok: false, finished: false, domainURL: nil, steps: []))
            await run(runID: runID, setUp: setUp, loadRemotes: loadRemotes, box: box)
            box.report.finished = true
            box.report.ok = box.report.steps.allSatisfy { $0.ok || $0.soft }
            await shipCoverage()
            write(box.report)
            await MainActor.run { NSApp.terminate(nil) }
        }
    }

    // MARK: - The run

    static func run(runID: String, setUp: @escaping @Sendable () async -> Void,
                    loadRemotes: @escaping @Sendable () -> Void, box: Box) async {
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles"),
                                          displayName: "Enter Space")
        var aborted = false

        func step(_ name: String, timeout: TimeInterval = 60, soft: Bool = false,
                  _ body: @escaping @Sendable () async throws -> String) async {
            if aborted {
                box.report.steps.append(Step(name: name, ok: false, ms: 0, detail: "not run (an earlier step hung)", soft: soft))
                write(box.report)
                return
            }
            // `-ESFPEOnly <prefix>`: run the set-up steps and the steps whose
            // name starts with the prefix; skip the rest. For working on one
            // group of steps without the twenty minutes of the others. A
            // filtered run is not a suite result (the harness says so).
            if let only = FPESelfTest.onlyPrefix,
               !(["app:", "domain:", "enumerate: the remote", "diagnostics"]
                 + (only.hasPrefix("perf") ? ["mkdir:", "scenarios:"] : [])   // the folders the perf step writes into
                 + [only]).contains(where: { name.hasPrefix($0) }) {
                box.report.steps.append(Step(name: name, ok: true, ms: 0, detail: "skipped (-ESFPEOnly \(only))", soft: true))
                write(box.report)
                return
            }
            let timeout = soft ? timeout * FPESelfTest.softScale : timeout
            let scale = soft ? FPESelfTest.softScale : 1
            let t0 = Date()
            let outcome: Result<String, Error>? = await withTaskGroup(of: Result<String, Error>?.self) { group in
                group.addTask { do { return .success(try await FPESelfTest.$pollScale.withValue(scale) { try await body() }) } catch { return .failure(error) } }
                group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            switch outcome {
            case .success(let detail)?:
                box.report.steps.append(Step(name: name, ok: true, ms: ms, detail: detail, soft: soft))
            case .failure(let error)?:
                box.report.steps.append(Step(name: name, ok: false, ms: ms, detail: "\(error)", soft: soft))
            case nil:
                box.report.steps.append(Step(name: name, ok: false, ms: ms, detail: "TIMED OUT after \(Int(timeout))s", soft: soft))
                if !soft { aborted = true }
            }
            write(box.report)
        }

        // `-ESFPENative`: the extension uses the in-process rclone path iOS always uses (the harness
        // sets ES_FPE_NATIVE=1). Written every run so a previous run's choice never lingers.
        SharedData.defaultsGroup?.set(CommandLine.arguments.contains("-ESFPENative"), forKey: "ESForceNativeTransport")
        SharedData.defaultsGroup?.synchronize()

        let remote = Self.remote
        let runDir = "run-\(runID)"

        await step("app: rclone up + subscription unlocked (debug)", timeout: 120) {
            await setUp()
            await Task { @MainActor in await SubscriptionManager.shared.updateSubscriptionStatus() }.value
            let unlocked = SharedData.defaultsGroup?.bool(forKey: "EnterSpace_SubscriptionActive") ?? false
            guard unlocked else { throw Failure("EnterSpace_SubscriptionActive is false — launch with -EnterSpaceDebugUnlock 1") }
            // setupServer() returns before the RC server is necessarily up, and
            // launch restarts it more than once (each restart may roll the
            // password and rewrite htpasswd). Retry until it answers, rebuilding
            // the credential every attempt, instead of failing on the first
            // refused connection or the transient 401 of a restart in flight.
            var lastError: Error?
            for _ in 0..<60 {
                do {
                    _ = try await rc("operations/list", ["fs": "\(remote):", "remote": ""])
                    return "RC answers; \(remote): lists"
                } catch {
                    lastError = error
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            throw lastError ?? Failure("RC never answered")
        }

        // Keep Offline fixture: on the backend BEFORE the domain exists, so the
        // remote's first listing shows the folder and nothing inside it has
        // ever been listed when the backend goes away (see the offline steps).
        let offlineDir = "offline-\(runID)"
        let offlineSmall = Data("kept offline, read with the backend down\n".utf8)
        var offlineBigBytes = Data(count: OfflineMirrorStore.chunkSize + 70_001)   // two sealed chunks
        offlineBigBytes.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in stride(from: 0, to: bytes.count, by: 97) { bytes[index] = UInt8(truncatingIfNeeded: index / 97) }
        }
        let offlineBig = offlineBigBytes
        await step("offline fixture: a folder on the backend before anything is listed", timeout: 120) {
            try await backendPut("\(offlineDir)/keep/a.txt", offlineSmall)
            try await backendPut("\(offlineDir)/keep/sub/b.bin", offlineBig)
            try await backendPut("\(offlineDir)/unpinned.txt", Data("not kept offline\n".utf8))
            return "3 files"
        }

        await step("domain: add + resolve the user-visible root", timeout: 60) {
            // Start from a fresh domain. A run that timed out before its own
            // removeDomain step leaves the domain registered; re-adding it
            // just adopts that record, including whatever state fileproviderd
            // kept for it (seen 2026-10-09: an adopted domain whose extension
            // was never launched, so nothing ever enumerated).
            try? await NSFileProviderManager.remove(domain)
            try await NSFileProviderManager.add(domain)
            guard let manager = NSFileProviderManager(for: domain) else { throw Failure("no manager for the domain") }
            let root = try await manager.getUserVisibleURL(for: .rootContainer)
            box.report.domainURL = root.path
            Self.visibleRoot = root
            // The sandboxed app may only read its domain through the sandbox
            // extension this URL carries; every later path-based access
            // (coordinated reads/writes, FileManager) is denied with EPERM
            // unless the scope is open. Held for the whole run — the app quits
            // when the self-test finishes. Seen 2026-10-24 (macOS 27): without
            // it even `open(~/Library/CloudStorage)` fails and the suite
            // reported an empty root.
            _ = root.startAccessingSecurityScopedResource()
            return root.path
        }
        guard let rootPath = box.report.domainURL else {
            await removeDomain(domain, step: step)
            return
        }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let remoteDir = root.appendingPathComponent(remote, isDirectory: true)
        let dir = remoteDir.appendingPathComponent(runDir, isDirectory: true)

        await step("enumerate: the remote appears in the domain root", timeout: 90) {
            do {
                try await poll("\(remote) in the root listing", timeout: 85) {
                    (try? coordinatedList(root))?.contains(remote) == true
                }
            } catch {
                // What the extension itself recorded, so a failure says whether
                // it ever ran and how far its first listing got.
                // Say WHY an empty list is empty: a read the app is denied
                // (EPERM) throws, and `try?` used to render that as `[]`.
                let listing: String
                do { listing = "\(try coordinatedList(root))" } catch { listing = "listing threw \(error)" }
                let plain = (try? FileManager.default.contentsOfDirectory(atPath: root.path)).map { "\($0)" } ?? "plain listing threw"
                throw Failure("\(error) | root now lists \(listing) (uncoordinated: \(plain)) | \(syscallProbe(root.path)) | \(urlProbe(Self.visibleRoot ?? root)) | \(extensionDiagnostics())")
            }
            return "root lists \(remote)"
        }

        // Nothing below can pass on a domain whose extension never listed the
        // root; report the rest as not run instead of waiting out every timeout.
        if box.report.steps.last?.ok == false { aborted = true }

        // Field report (7.4.0): a deleted remote's folder stayed in Finder for weeks.
        await step("deleted remote: its folder leaves the root", timeout: 330) {
            let gone = "fpetest_gone"
            guard let manager = NSFileProviderManager(for: domain) else { throw Failure("no manager for the domain") }
            SharedData.enabledRemotes += [gone]
            try await manager.signalEnumerator(for: .workingSet)
            try await manager.signalEnumerator(for: .rootContainer)
            try await poll("\(gone) in the root listing", timeout: 150) {
                (try? coordinatedList(root))?.contains(gone) == true
            }

            SharedData.forgetDeletedRemotes([gone])
            try await manager.signalEnumerator(for: .workingSet)
            try await manager.signalEnumerator(for: .rootContainer)
            try await poll("\(gone) out of the root listing", timeout: 170) {
                (try? coordinatedList(root))?.contains(gone) == false
            }
            guard (try coordinatedList(root)).contains(remote) else { throw Failure("\(remote) left the root too") }
            guard SharedData.fileProviderRemovedRemotes.isEmpty else { throw Failure("the removal queue was not drained") }
            return "gone from the root; \(remote) still listed"
        }

        // The same report's install: the name was left behind by an earlier build, so
        // only its tombstone says it was deleted, and loading the remotes must clean up.
        await step("upgrade: a remote deleted before this build leaves on load", timeout: 330) {
            let stale = "fpetest_stale"
            guard let manager = NSFileProviderManager(for: domain) else { throw Failure("no manager for the domain") }
            guard let tombURL = RcloneWorkingConfig.tombstonesURL else { throw Failure("no tombstones file") }
            var tombstones = ((try? Data(contentsOf: tombURL)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }) ?? [:]
            tombstones[stale] = ["d": true, "g": Int64(Date().timeIntervalSince1970)]
            try JSONSerialization.data(withJSONObject: tombstones).write(to: tombURL)

            SharedData.enabledRemotes += [stale]
            try await manager.signalEnumerator(for: .workingSet)
            try await manager.signalEnumerator(for: .rootContainer)
            try await poll("\(stale) in the root listing", timeout: 150) {
                (try? coordinatedList(root))?.contains(stale) == true
            }

            loadRemotes()
            try await poll("\(stale) off the enabled list", timeout: 30) {
                !SharedData.enabledRemotes.contains(stale)
            }
            try await poll("\(stale) out of the root listing", timeout: 140) {
                (try? coordinatedList(root))?.contains(stale) == false
            }
            guard SharedData.enabledRemotes.contains(remote) else { throw Failure("\(remote) was dropped too") }
            guard (try coordinatedList(root)).contains(remote) else { throw Failure("\(remote) left the root too") }
            return "cleaned up on load; \(remote) kept"
        }

        await step("mkdir: a folder created locally reaches the backend", timeout: 90) {
            try coordinatedWrite(dir, options: []) { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            try await poll("backend has \(runDir)/", timeout: 80) { try await backendNames("").contains(runDir) }
            return "created \(runDir)"
        }

        let hello = dir.appendingPathComponent("hello.txt")
        let v1 = "hello from the File Provider self-test \(runID)\n"
        await step("create: a new file uploads with its bytes", timeout: 90) {
            try coordinatedWrite(hello, options: .forReplacing) { url in try Data(v1.utf8).write(to: url) }
            try await poll("backend hello.txt has \(v1.utf8.count) bytes", timeout: 80) {
                try await backendSize("\(runDir)/hello.txt") == Int64(v1.utf8.count)
            }
            return "\(v1.utf8.count) bytes"
        }

        // The extension must reach the app's RC over HTTPS to upload at all; it once
        // built http://127.0.0.1:9983 (a listener that no longer exists), so nothing
        // uploaded and the ledger stayed empty. Sami and the backup confirmation read it.
        await step("ledger: the extension records the upload as uploaded", timeout: 60) {
            // This file only exists in the isolated ES_FSKIT_TEST variant, which is deliberately
            // outside the shared ledger group (it must never write Sami-visible entries). macOS
            // still hands back a container path for a group the build isn't entitled to, so
            // a nil check can't tell; the record/read path itself is covered by UploadLedgerTests.
            #if ES_FSKIT_TEST
            return "skipped: the isolated variant is not in the upload-ledger App Group (UploadLedgerTests cover it)"
            #else
            let key = "\(remote)/\(runDir)/hello.txt"
            try await poll("ledger entry for \(key)", timeout: 50) {
                UploadLedger.entry(forKey: key, in: UploadLedger.defaultDirectory())?.state == .uploaded
            }
            let entry = UploadLedger.entry(forKey: key, in: UploadLedger.defaultDirectory())
            guard entry?.size == Int64(v1.utf8.count) else {
                throw Failure("ledger size \(String(describing: entry?.size)), expected \(v1.utf8.count)")
            }
            return "uploaded, \(v1.utf8.count) bytes"
            #endif
        }

        await step("read: coordinated read returns the same bytes", timeout: 60) {
            let got = try coordinatedRead(hello)
            guard got == Data(v1.utf8) else { throw Failure("read \(got.count) bytes, expected \(v1.utf8.count)") }
            return "match"
        }

        let v2 = v1 + "second line, modified in place\n"
        await step("modify: an in-place rewrite uploads the new version", timeout: 90) {
            try coordinatedWrite(hello, options: .forReplacing) { url in try Data(v2.utf8).write(to: url, options: .atomic) }
            try await poll("backend hello.txt has \(v2.utf8.count) bytes", timeout: 80) {
                try await backendSize("\(runDir)/hello.txt") == Int64(v2.utf8.count)
            }
            return "\(v2.utf8.count) bytes"
        }

        let renamed = dir.appendingPathComponent("renamed.txt")
        await step("rename: the backend moves the file, keeps its bytes", timeout: 90) {
            try coordinatedMove(hello, to: renamed)
            try await poll("backend has renamed.txt and not hello.txt", timeout: 80) {
                let names = try await backendNames(runDir)
                return names.contains("renamed.txt") && !names.contains("hello.txt")
            }
            guard try await backendSize("\(runDir)/renamed.txt") == Int64(v2.utf8.count) else { throw Failure("renamed.txt size changed") }
            return "renamed"
        }

        // Remote → local: a change made on the SERVICE must reach the local
        // listing. Paced by fileproviderd (working-set enumeration), so it is
        // reported but never fails the run on timing alone.
        await step("remote change: a folder created on the backend shows up locally", timeout: 150, soft: true) {
            _ = try await rc("operations/mkdir", ["fs": "\(remote):", "remote": "\(runDir)/made-on-the-backend"])
            if let manager = NSFileProviderManager(for: domain) {
                try? await manager.signalEnumerator(for: .workingSet)
            }
            try await poll("made-on-the-backend listed locally", timeout: 140) {
                (try? coordinatedList(dir))?.contains("made-on-the-backend") == true
            }
            return "appeared"
        }

        // MARK: Scenarios beyond the basic round trip. Everything lives under
        // `<run>/scenarios`, which the final folder delete removes.
        let scen = dir.appendingPathComponent("scenarios", isDirectory: true)
        let scenRel = "\(runDir)/scenarios"

        await step("scenarios: folder created", timeout: 90) {
            try coordinatedWrite(scen, options: []) { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            try await poll("backend has \(scenRel)/", timeout: 80) { try await backendNames(runDir).contains("scenarios") }
            return "created"
        }

        await step("move: a file moves into another folder, then the folder is renamed", timeout: 180) {
            let from = scen.appendingPathComponent("from", isDirectory: true)
            let to = scen.appendingPathComponent("to", isDirectory: true)
            for folder in [from, to] {
                try coordinatedWrite(folder, options: []) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) }
            }
            try await poll("backend has from/ and to/", timeout: 60) {
                let names = try await backendNames(scenRel)
                return names.contains("from") && names.contains("to")
            }
            let file = from.appendingPathComponent("m.txt")
            try coordinatedWrite(file, options: .forReplacing) { try Data("moved bytes".utf8).write(to: $0) }
            try await poll("backend from/m.txt", timeout: 60) { try await backendSize("\(scenRel)/from/m.txt") == 11 }
            try coordinatedMove(file, to: to.appendingPathComponent("m.txt"))
            try await poll("m.txt moved from/ to to/", timeout: 60) {
                let moved = try await backendNames("\(scenRel)/to").contains("m.txt")
                let gone = !(try await backendNames("\(scenRel)/from").contains("m.txt"))
                return moved && gone
            }
            try coordinatedMove(to, to: scen.appendingPathComponent("to-renamed", isDirectory: true))
            try await poll("folder renamed on the backend with its content", timeout: 60) {
                let names = try await backendNames(scenRel)
                guard names.contains("to-renamed"), !names.contains("to") else { return false }
                return try await backendNames("\(scenRel)/to-renamed").contains("m.txt")
            }
            return "moved, then renamed with content"
        }

        await step("modify: saves in the same second end with the last version on the backend", timeout: 120) {
            let rapid = scen.appendingPathComponent("rapid.txt")
            try coordinatedWrite(rapid, options: .forReplacing) { try Data(String(repeating: "a", count: 100).utf8).write(to: $0) }
            try await poll("backend rapid.txt 100 bytes", timeout: 60) { try await backendSize("\(scenRel)/rapid.txt") == 100 }
            for n in 2...4 {
                try coordinatedWrite(rapid, options: .forReplacing) { try Data(String(repeating: "b", count: 100 * n).utf8).write(to: $0, options: .atomic) }
            }
            try await poll("backend rapid.txt 400 bytes", timeout: 100) { try await backendSize("\(scenRel)/rapid.txt") == 400 }
            return "400 bytes"
        }

        await step("ignored: system files and lock markers are not uploaded", timeout: 120) {
            for name in [".DS_Store", "._shadow", "doc.enterspace-lock"] {
                try coordinatedWrite(scen.appendingPathComponent(name), options: .forReplacing) { try Data("junk".utf8).write(to: $0) }
            }
            // The sentinel is created last; once it is on the backend the others have been dealt with.
            try coordinatedWrite(scen.appendingPathComponent("sentinel.txt"), options: .forReplacing) { try Data("s".utf8).write(to: $0) }
            try await poll("backend sentinel.txt", timeout: 100) { try await backendSize("\(scenRel)/sentinel.txt") == 1 }
            let names = try await backendNames(scenRel)
            let leaked = names.filter { $0 == ".DS_Store" || $0.hasPrefix("._") || $0.hasSuffix(".enterspace-lock") }
            guard leaked.isEmpty else { throw Failure("uploaded files that must stay local: \(leaked)") }
            return "none of .DS_Store, ._shadow, doc.enterspace-lock reached the backend"
        }

        // A folder with a few files and a subfolder: removing it locally must
        // remove it on the backend. Run while the tree is still small — the
        // run folder itself is deleted at the end, after the 5,050-item step.
        // Throughput of many small files through the extension. Off unless the harness asks
        // (`-ESFPEBench <count>`, ES_FPE_BENCH=<count> on run.mjs): it measures, it asserts nothing
        // about speed. The harness compares the number with `rclone copy` of the same files to the
        // same backend and prints the ratio.
        await step("perf: \(FPESelfTest.benchCount ?? 0) small files reach the backend", timeout: 1800) {
            guard let count = FPESelfTest.benchCount else { return "skipped (no -ESFPEBench)" }
            let perfDir = scen.appendingPathComponent("perf", isDirectory: true)
            let perfRel = "\(scenRel)/perf"
            try coordinatedWrite(perfDir, options: []) { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            try await poll("backend has perf/", timeout: 80) { try await backendNames(scenRel).contains("perf") }

            // Same bytes the harness gives the CLI: file i is 1 KiB..8 KiB, content from i.
            var totalBytes = 0
            let started = Date()
            for i in 0..<count {
                let size = 1024 + (i * 733) % 7168
                var bytes = Data(count: size)
                for j in 0..<size { bytes[j] = UInt8(truncatingIfNeeded: i &* 31 &+ j) }
                totalBytes += size
                try coordinatedWrite(perfDir.appendingPathComponent(String(format: "f%04d.bin", i)), options: .forReplacing) { try bytes.write(to: $0) }
            }
            let writeMs = Int(Date().timeIntervalSince(started) * 1000)

            final class Progress: @unchecked Sendable { var halfMs = -1 }
            let progress = Progress()
            try await poll("all \(count) files on the backend", timeout: 1700) {
                let arrived = try await backendNames(perfRel).filter { $0.hasPrefix("f") }.count
                if progress.halfMs < 0, arrived >= count / 2 { progress.halfMs = Int(Date().timeIntervalSince(started) * 1000) }
                return arrived >= count
            }
            let totalMs = Int(Date().timeIntervalSince(started) * 1000)
            return "files=\(count) bytes=\(totalBytes) local_write_ms=\(writeMs) half_ms=\(progress.halfMs) total_ms=\(totalMs) per_file_ms=\(totalMs / max(count, 1))"
        }

        await step("delete: a small folder tree deletes recursively on the backend", timeout: 200) {
            let tree = scen.appendingPathComponent("small-tree", isDirectory: true)
            let treeRel = "\(scenRel)/small-tree"
            try coordinatedWrite(tree, options: []) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) }
            try coordinatedWrite(tree.appendingPathComponent("a.txt"), options: .forReplacing) { try Data("a".utf8).write(to: $0) }
            try coordinatedWrite(tree.appendingPathComponent("sub", isDirectory: true), options: []) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) }
            try coordinatedWrite(tree.appendingPathComponent("sub/c.txt"), options: .forReplacing) { try Data("c".utf8).write(to: $0) }
            try await poll("backend has \(treeRel)/sub/c.txt", timeout: 90) { try await backendSize("\(treeRel)/sub/c.txt") == 1 }
            try coordinatedWrite(tree, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
            try await poll("backend no longer has \(treeRel)/", timeout: 150) { !(try await backendNames(scenRel)).contains("small-tree") }
            return "deleted"
        }

        // Download paths: each size class goes through a different strategy in
        // the extension (direct, image, chunked, streaming). Evict the local
        // copy, then read it back through a coordinated read (fetchContents).
        for (label, name, size) in [("direct", "small.txt", 10_000), ("image", "photo.png", 200_000),
                                    ("chunked", "medium.bin", 3 * 1_048_576), ("streaming", "large.bin", 52 * 1_048_576)] {
            await step("download (\(label)): an evicted \(size)-byte file reads back byte-identical", timeout: 240) {
                let file = scen.appendingPathComponent(name)
                var bytes = Data(count: size)
                bytes.withUnsafeMutableBytes { raw in
                    var g = SystemRandomNumberGenerator()
                    for i in stride(from: 0, to: raw.count - 7, by: 8) { raw.storeBytes(of: g.next(), toByteOffset: i, as: UInt64.self) }
                }
                let digest = SHA256.hash(data: bytes)
                try coordinatedWrite(file, options: .forReplacing) { try bytes.write(to: $0) }
                try await poll("backend \(name) \(size) bytes", timeout: 120) { try await backendSize("\(scenRel)/\(name)") == Int64(size) }
                guard let manager = NSFileProviderManager(for: domain) else { throw Failure("no manager") }
                let identifier = NSFileProviderItemIdentifier("\(remote)/\(scenRel)/\(name)")
                try await poll("evicted (dataless)", timeout: 90) {
                    try? await manager.evictItem(identifier: identifier)
                    return isDataless(file)
                }
                let got = try coordinatedRead(file)
                guard got.count == size, SHA256.hash(data: got) == digest else { throw Failure("read back \(got.count) bytes, different from what was uploaded") }
                return "\(size) bytes identical"
            }
        }

        await step("package: a .rtfd folder uploads as a tree, and a save mirrors it", timeout: 150, soft: true) {
            let pkg = scen.appendingPathComponent("note.rtfd", isDirectory: true)
            try coordinatedWrite(pkg, options: .forReplacing) { url in
                try FileManager.default.createDirectory(at: url.appendingPathComponent("images"), withIntermediateDirectories: true)
                try Data("first".utf8).write(to: url.appendingPathComponent("TXT.rtf"))
                try Data("image".utf8).write(to: url.appendingPathComponent("images/p.bin"))
            }
            try await poll("backend note.rtfd/TXT.rtf and images/p.bin", timeout: 80) {
                let text = try await backendSize("\(scenRel)/note.rtfd/TXT.rtf")
                let image = try await backendSize("\(scenRel)/note.rtfd/images/p.bin")
                return text == 5 && image == 5
            }
            try coordinatedWrite(pkg, options: .forReplacing) { url in
                try Data("second save".utf8).write(to: url.appendingPathComponent("TXT.rtf"))
                try FileManager.default.removeItem(at: url.appendingPathComponent("images"))
            }
            try await poll("backend TXT.rtf 11 bytes and images/ gone", timeout: 80) {
                let text = try await backendSize("\(scenRel)/note.rtfd/TXT.rtf")
                let members = try await backendNames("\(scenRel)/note.rtfd")
                return text == 11 && !members.contains("images")
            }
            return "uploaded, then mirrored (stale member removed)"
        }

        await step("conflict: a local save over a newer remote edit keeps the local save", timeout: 150, soft: true) {
            let file = scen.appendingPathComponent("conflict.txt")
            try coordinatedWrite(file, options: .forReplacing) { try Data("base".utf8).write(to: $0) }
            try await poll("backend conflict.txt", timeout: 60) { try await backendSize("\(scenRel)/conflict.txt") == 4 }
            try await backendPut("\(scenRel)/conflict.txt", Data("remote edit made elsewhere".utf8))
            let local = "local edit that is the last writer"
            try coordinatedWrite(file, options: .forReplacing) { try Data(local.utf8).write(to: $0, options: .atomic) }
            try await poll("backend holds the local save", timeout: 120) { try await backendSize("\(scenRel)/conflict.txt") == Int64(local.utf8.count) }
            let related = try await backendNames(scenRel).filter { $0.contains("conflict") }
            return "last writer kept; backend now: \(related)"
        }

        await step("trash: moving a file to the Trash is either refused or removes it from the backend", timeout: 90, soft: true) {
            let file = scen.appendingPathComponent("trash-me.txt")
            try coordinatedWrite(file, options: .forReplacing) { try Data("bin".utf8).write(to: $0) }
            try await poll("backend trash-me.txt", timeout: 60) { try await backendSize("\(scenRel)/trash-me.txt") == 3 }
            do {
                try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            } catch {
                return "trash refused by the system for this domain: \((error as NSError).domain) \((error as NSError).code)"
            }
            try await poll("backend no longer has trash-me.txt", timeout: 70) { !(try await backendNames(scenRel)).contains("trash-me.txt") }
            return "trashed; gone from the backend"
        }

        await step("remote changes: edit, delete and new file on the backend reach the local copy", timeout: 200, soft: true) {
            let edited = scen.appendingPathComponent("edited.txt")
            let doomed = scen.appendingPathComponent("doomed.txt")
            for (url, text) in [(edited, "v1"), (doomed, "to be deleted")] {
                try coordinatedWrite(url, options: .forReplacing) { try Data(text.utf8).write(to: $0) }
            }
            try await poll("backend has both", timeout: 60) {
                let a = try await backendSize("\(scenRel)/edited.txt")
                let b = try await backendSize("\(scenRel)/doomed.txt")
                return a == 2 && b == 13
            }
            try await backendPut("\(scenRel)/edited.txt", Data("v2 written on the service".utf8))
            _ = try await rc("operations/deletefile", ["fs": "\(remote):", "remote": "\(scenRel)/doomed.txt"])
            try await backendPut("\(scenRel)/fresh.txt", Data("new on the service".utf8))
            if let manager = NSFileProviderManager(for: domain) { try? await manager.signalEnumerator(for: .workingSet) }
            try await poll("local copy shows all three changes", timeout: 190) {
                let names = (try? coordinatedList(scen)) ?? []
                guard names.contains("fresh.txt"), !names.contains("doomed.txt") else { return false }
                return (try? coordinatedRead(edited)) == Data("v2 written on the service".utf8)
            }
            return "edit, delete and new file all arrived"
        }

        // A folder bigger than one page (5,000 items) lists completely.
        await step("enumerate: a folder of 5,050 items pages through completely", timeout: 240, soft: true) {
            let bulk = "\(runDir)-bulk"
            let source = FileManager.default.temporaryDirectory.appendingPathComponent("fpe-bulk-\(runID)", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: source) }
            for i in 0..<5_050 { try Data("x".utf8).write(to: source.appendingPathComponent("f\(i).txt")) }
            _ = try await rc("sync/copy", ["srcFs": source.path, "dstFs": "\(remote):\(bulk)"], timeout: 200)
            defer { Task { _ = try? await rc("operations/purge", ["fs": "\(remote):", "remote": bulk]) } }
            if let manager = NSFileProviderManager(for: domain) { try? await manager.signalEnumerator(for: .workingSet) }
            let local = remoteDir.appendingPathComponent(bulk, isDirectory: true)
            try await poll("\(bulk) lists 5,050 items", timeout: 200) {
                ((try? coordinatedList(local)) ?? []).count == 5_050
            }
            return "5050 items listed"
        }

        await step("delete: removing the file deletes it on the backend", timeout: 90) {
            try coordinatedWrite(renamed, options: .forDeleting) { url in try FileManager.default.removeItem(at: url) }
            try await poll("backend no longer has renamed.txt", timeout: 80) {
                !(try await backendNames(runDir)).contains("renamed.txt")
            }
            return "deleted"
        }

        // The run folder now holds the 5,050-item tree. fileproviderd deletes a
        // folder tree item by item, each behind its own recursive-deletion
        // back-off, and on macOS 27 it sent nothing to the extension for 10+
        // minutes (2026-10-24), so this stays a warning; the small-tree step
        // above is the hard check. Whatever is left is purged on the backend
        // directly so the run never leaves files on the user's disk or server.
        await step("delete: removing the whole run folder (5,000+ items) reaches the backend", timeout: 270, soft: true) {
            try coordinatedWrite(dir, options: .forDeleting) { url in try FileManager.default.removeItem(at: url) }
            try await poll("backend no longer has \(runDir)/", timeout: 250) { !(try await backendNames("")).contains(runDir) }
            return "deleted"
        }
        if (try? await backendNames("").contains(runDir)) == true {
            _ = try? await rc("operations/purge", ["fs": "\(remote):", "remote": runDir])
        }

        // MARK: Keep Offline served by the extension with the backend down
        //
        // The harness stops and restarts the backend on request
        // (`/backend/stop`, `/backend/start` on its loopback listener). The
        // steps are skipped as passes by a harness that cannot.
        let offlineURL = remoteDir.appendingPathComponent(offlineDir, isDirectory: true)
        let keepURL = offlineURL.appendingPathComponent("keep", isDirectory: true)
        let canStopBackend = (try? await backendControl("ping")) != nil
        await step("offline: Keep Offline mirrors the pinned folder", timeout: 180) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            let pinned = await MainActor.run {
                OfflinePinManager.shared.pin(remote: remote, path: "\(offlineDir)/keep", wifiOnly: false)
            }
            guard let pinned else { throw Failure("pin() returned nil: \(await MainActor.run { OfflinePinManager.shared.lastPinError ?? "no reason" })") }
            await OfflinePinManager.shared.lastInitialSyncTask?.value
            try await poll("the pin is up to date with 2 files", timeout: 120) {
                await MainActor.run {
                    let pin = OfflinePinManager.shared.pins.first { $0.id == pinned.id }
                    return pin?.lastSyncStatus == .upToDate && pin?.fileCount == 2
                }
            }
            return "2 files mirrored"
        }

        await step("offline: the pinned folder lists and opens with the backend down", timeout: 300) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            // The remote's own listing (made online) holds the folder.
            try await poll("\(offlineDir) is listed under the remote", timeout: 90) {
                ((try? coordinatedList(remoteDir)) ?? []).contains(offlineDir)
            }
            try await backendControl("stop")
            // Never listed before: only what is kept offline can be shown.
            try await poll("\(offlineDir) lists keep/ offline", timeout: 120) {
                ((try? coordinatedList(offlineURL)) ?? []).contains("keep")
            }
            let top = try coordinatedList(offlineURL).sorted()
            guard top == ["keep"] else { throw Failure("offline listing of \(offlineDir): \(top), expected [keep]") }
            try await poll("keep/ lists its two children offline", timeout: 120) {
                ((try? coordinatedList(keepURL)) ?? []).sorted() == ["a.txt", "sub"]
            }
            let small = try coordinatedRead(keepURL.appendingPathComponent("a.txt"))
            guard small == offlineSmall else { throw Failure("a.txt read \(small.count) bytes offline, expected \(offlineSmall.count)") }
            let big = try coordinatedRead(keepURL.appendingPathComponent("sub/b.bin"))
            guard big == offlineBig else { throw Failure("sub/b.bin read \(big.count) bytes offline, expected \(offlineBig.count) (or the bytes differ)") }
            return "listed 2 levels and read \(small.count) + \(big.count) bytes from the mirror"
        }

        await step("offline: the backend returns and nothing was lost", timeout: 120) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            try await backendControl("start")
            try await poll("the backend answers again", timeout: 60) { try await backendNames(offlineDir).contains("unpinned.txt") }
            // Same items as before: still there, still the same bytes.
            let names = try coordinatedList(keepURL).sorted()
            guard names == ["a.txt", "sub"] else { throw Failure("keep/ lists \(names) after reconnect") }
            guard try coordinatedRead(keepURL.appendingPathComponent("a.txt")) == offlineSmall else { throw Failure("a.txt changed after reconnect") }
            return "keep/ intact"
        }

        await step("offline: what was not kept offline appears after reconnect", timeout: 200, soft: true) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            try await poll("\(offlineDir) lists unpinned.txt", timeout: 190) {
                ((try? coordinatedList(offlineURL)) ?? []).contains("unpinned.txt")
            }
            return "unpinned.txt appeared"
        }

        // MARK: Changes made with the backend down, replayed when it returns
        //
        // The system keeps each change and runs it again; the extension
        // journals it (OfflineChangeJournal) and, on the replay, refuses to
        // overwrite or delete what changed on the backend in the meantime.
        let chgDir = "chg-\(runID)"
        let chgURL = remoteDir.appendingPathComponent(chgDir, isDirectory: true)
        @Sendable func chg(_ name: String) -> URL { chgURL.appendingPathComponent(name) }
        let editV1 = Data("edit v1\n".utf8), editV2 = Data("edit v2, written with the backend down\n".utf8)
        let conflictV1 = Data("conflict v1\n".utf8)
        let conflictLocal = Data("conflict: the local edit, made with the backend down\n".utf8)
        let conflictRemote = Data("conflict: someone else's edit on the backend, a different length\n".utf8)
        let keepRemote = Data("keepme: edited on the backend after it was deleted locally\n".utf8)
        let createdOffline = Data("created with the backend down\n".utf8)

        await step("offline changes: files exist and are uploaded before the backend goes away", timeout: 150) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            try coordinatedWrite(chgURL, options: .forReplacing) { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) }
            for (name, data) in [("edit.txt", editV1), ("conflict.txt", conflictV1), ("gone.txt", Data("gone\n".utf8)),
                                 ("keepme.txt", Data("keepme v1\n".utf8)), ("ren.txt", Data("rename me\n".utf8))] {
                try coordinatedWrite(chg(name), options: .forReplacing) { try data.write(to: $0) }
            }
            let expected: [String: Int64] = ["edit.txt": Int64(editV1.count), "conflict.txt": Int64(conflictV1.count), "gone.txt": 5,
                                             "keepme.txt": 10, "ren.txt": 10]
            try await poll("the backend holds all five files with their bytes", timeout: 120) {
                var sizes: [String: Int64] = [:]
                for entry in try await backendList(chgDir) {
                    if let name = entry["Name"] as? String { sizes[name] = (entry["Size"] as? NSNumber)?.int64Value ?? -1 }
                }
                return expected.allSatisfy { sizes[$0.key] == $0.value }
            }
            // The scenario is "changes made while the backend is away", not
            // "the backend went away in the middle of an upload": wait until
            // the system itself counts every file as uploaded (its create or
            // save has completed, version read back and all).
            try await poll("the system counts all five as uploaded", timeout: 60) {
                expected.keys.allSatisfy { name in
                    (try? chg(name).resourceValues(forKeys: [.ubiquitousItemIsUploadedKey]))?.ubiquitousItemIsUploaded != false
                }
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
            return "5 files"
        }

        await step("offline changes: create, edit, rename and delete with the backend down are kept waiting", timeout: 420) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            try await backendControl("stop")
            try coordinatedWrite(chg("new.txt"), options: .forReplacing) { try createdOffline.write(to: $0) }
            try coordinatedWrite(chg("edit.txt"), options: .forReplacing) { try editV2.write(to: $0) }
            try coordinatedWrite(chg("conflict.txt"), options: .forReplacing) { try conflictLocal.write(to: $0) }
            try coordinatedMove(chg("ren.txt"), to: chg("renamed.txt"))
            try coordinatedWrite(chg("gone.txt"), options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
            try coordinatedWrite(chg("keepme.txt"), options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
            // Meanwhile the backend changes behind its back (the harness
            // writes straight into the served directory).
            try await harnessPut("\(chgDir)/conflict.txt", conflictRemote)
            try await harnessPut("\(chgDir)/keepme.txt", keepRemote)
            // The extension journals each change once its attempt has failed
            // (the first one waits for rclone to give up on the backend).
            let seen = Captured<[OfflineChange]>([])
            try await poll("all six changes are journaled as waiting", timeout: 400) {
                await OfflineChangesModel.shared.refresh()
                seen.value = await MainActor.run { OfflineChangesModel.shared.pending }
                return seen.value.filter { $0.identifier.contains(chgDir) }.count >= 6
            }
            let kinds = seen.value.filter { $0.identifier.contains(chgDir) }.map { "\($0.kind.rawValue) \($0.name)" }.sorted()
            return "waiting: \(kinds.joined(separator: ", "))"
        }

        await step("offline changes: they replay when the backend returns; nothing changed remotely is overwritten or deleted", timeout: 420) {
            guard canStopBackend else { return "skipped: this harness cannot stop the backend" }
            try await backendControl("start")
            try await poll("the backend answers again", timeout: 60) { !(try await backendNames(chgDir)).isEmpty }
            await OfflineChangesModel.shared.retryNow(force: true)
            let last = Captured("")
            do {
                try await poll("every change reached the backend", timeout: 380) {
                    let listing = try await backendList(chgDir)
                    var sizes: [String: Int64] = [:]
                    for entry in listing { if let name = entry["Name"] as? String { sizes[name] = (entry["Size"] as? NSNumber)?.int64Value ?? -1 } }
                    let conflictCopy = sizes.first { $0.key.hasPrefix("conflict (Conflict") }
                    var missing: [String] = []
                    if sizes["new.txt"] != Int64(createdOffline.count) { missing.append("new.txt not uploaded") }
                    if sizes["edit.txt"] != Int64(editV2.count) { missing.append("edit.txt is not the offline edit") }
                    if sizes["renamed.txt"] == nil || sizes["ren.txt"] != nil { missing.append("ren.txt not renamed") }
                    if sizes["gone.txt"] != nil { missing.append("gone.txt not deleted") }
                    if sizes["conflict.txt"] != Int64(conflictRemote.count) { missing.append("conflict.txt is not the backend's edit (\(sizes["conflict.txt"] ?? -1) bytes)") }
                    if conflictCopy?.value != Int64(conflictLocal.count) { missing.append("no conflict copy holding the local edit") }
                    if sizes["keepme.txt"] != Int64(keepRemote.count) { missing.append("keepme.txt (edited on the backend) was deleted or replaced") }
                    last.value = missing.joined(separator: "; ")
                    if missing.isEmpty { return true }
                    // The system runs the waiting changes on its own schedule: keep asking.
                    await OfflineChangesModel.shared.retryNow(force: true)
                    return false
                }
            } catch {
                throw Failure("\(error) — still wrong: \(last.value)")
            }
            // And the app can say how the two conflicts ended.
            try await poll("the journal has nothing waiting and records both outcomes", timeout: 60) {
                await OfflineChangesModel.shared.refresh()
                let ours = await MainActor.run { OfflineChangesModel.shared.changes }.filter { $0.identifier.contains(chgDir) }
                last.value = ours.map { "\($0.kind.rawValue) \($0.name): \($0.state.rawValue)" }.sorted().joined(separator: ", ")
                return !ours.contains { $0.state == .pending }
                    && ours.contains { $0.name == "conflict.txt" && $0.state == .keptBoth }
                    && ours.contains { $0.name == "keepme.txt" && $0.state == .refused }
            }
            return "replayed; journal: \(last.value)"
        }

        // Never leave the backend down or the fixture behind.
        if canStopBackend { _ = try? await backendControl("start") }
        _ = try? await rc("operations/purge", ["fs": "\(remote):", "remote": chgDir])
        await MainActor.run {
            for pin in OfflinePinManager.shared.pins where pin.remote == remote { OfflinePinManager.shared.unpin(id: pin.id) }
        }
        _ = try? await rc("operations/purge", ["fs": "\(remote):", "remote": offlineDir])

        await step("diagnostics: what the extension recorded", timeout: 20, soft: true) { extensionDiagnostics() }

        await removeDomain(domain, step: step)
    }

    private static func removeDomain(_ domain: NSFileProviderDomain,
                                     step: (String, TimeInterval, Bool, @escaping @Sendable () async throws -> String) async -> Void) async {
        await step("domain: remove (nothing left in Finder)", 60, false) {
            try await NSFileProviderManager.remove(domain)
            return "removed"
        }
    }

    // MARK: - Coordinated file access (what an app saving a document does)

    struct Failure: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

    static func coordinatedWrite(_ url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: options, error: &coordinationError) { u in
            do { try body(u) } catch { bodyError = error }
        }
        if let e = coordinationError ?? bodyError { throw e }
    }

    static func coordinatedMove(_ from: URL, to: URL) throws {
        var coordinationError: NSError?
        var bodyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: from, options: .forMoving,
                                                        writingItemAt: to, options: .forReplacing,
                                                        error: &coordinationError) { a, b in
            do { try FileManager.default.moveItem(at: a, to: b) } catch { bodyError = error }
        }
        if let e = coordinationError ?? bodyError { throw e }
    }

    static func coordinatedRead(_ url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(Failure("coordinator never ran the reader"))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { u in
            result = Result { try Data(contentsOf: u) }
        }
        if let e = coordinationError { throw e }
        return try result.get()
    }

    /// Raw errno of stat / open / opendir on `path` and on its parent, so a
    /// refused read says which layer refuses (sandbox, TCC, fileproviderd).
    static func syscallProbe(_ path: String) -> String {
        func errnoText() -> String { "errno \(errno) \(String(cString: strerror(errno)))" }
        func probe(_ p: String) -> String {
            var st = stat()
            let s = stat(p, &st) == 0 ? "stat ok" : "stat \(errnoText())"
            let fd = open(p, O_RDONLY | O_DIRECTORY)
            let o = fd >= 0 ? "open ok" : "open \(errnoText())"
            if fd >= 0 { close(fd) }
            let d = opendir(p)
            let dd = d != nil ? "opendir ok" : "opendir \(errnoText())"
            if let d { closedir(d) }
            return "\(s), \(o), \(dd)"
        }
        let parent = (path as NSString).deletingLastPathComponent
        return "probe[\(probe(path))] parent[\(probe(parent))] home=\(NSHomeDirectory())"
    }

    /// URL-based access (the URL may carry a sandbox extension that path-based
    /// calls do not consume) and a security-scoped start on the same URL.
    nonisolated(unsafe) static var visibleRoot: URL?

    static func urlProbe(_ root: URL) -> String {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let byURL: String
        do { byURL = "\(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).map(\.lastPathComponent))" }
        catch { byURL = "threw \((error as NSError).code)/\(((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? 0)" }
        return "urlProbe[scoped=\(scoped) contentsOfDirectory(at:)=\(byURL)]"
    }

    static func coordinatedList(_ url: URL) throws -> [String] {
        var coordinationError: NSError?
        var result: Result<[String], Error> = .failure(Failure("coordinator never ran the reader"))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { u in
            result = Result { try FileManager.default.contentsOfDirectory(atPath: u.path) }
        }
        if let e = coordinationError { throw e }
        return try result.get()
    }

    // MARK: - Backend ground truth (the app's own RC server → the webdav remote)

    static func poll(_ what: String, timeout: TimeInterval, _ condition: @Sendable () async throws -> Bool) async throws {
        let timeout = timeout * pollScale
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?
        while Date() < deadline {
            do { if try await condition() { return } } catch { lastError = error }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw Failure("waited \(Int(timeout))s for: \(what)\(lastError.map { " (last error: \($0))" } ?? "")")
    }

    static func backendList(_ path: String) async throws -> [[String: Any]] {
        let out = try await rc("operations/list", ["fs": "\(remote):", "remote": path])
        return out["list"] as? [[String: Any]] ?? []
    }
    static func backendNames(_ path: String) async throws -> [String] {
        try await backendList(path).compactMap { $0["Name"] as? String }
    }
    static func backendSize(_ path: String) async throws -> Int64? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        return try await backendList(parent).first { ($0["Name"] as? String) == name }
            .flatMap { ($0["Size"] as? NSNumber)?.int64Value }
    }

    static func rc(_ endpoint: String, _ body: [String: Any], timeout: TimeInterval = 30) async throws -> [String: Any] {
        let url = await Rclone.getInstance().getRcUrl().appendingPathComponent(endpoint)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty, let login = "\(defaultUser):\(password)".data(using: .utf8) {
            request.setValue("Basic \(login.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            // Say which server was asked and with what, without the secret:
            // a 401 from the wrong RC (another app's port) and one from our
            // own RC with an empty or stale password look identical otherwise.
            let rclone = Rclone.getInstance()
            throw Failure("\(endpoint): HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1) \(json["error"] ?? "")"
                + " [url \(url.absoluteString), password \(password.isEmpty ? "EMPTY" : "set"),"
                + " keychain \(rclone.keychainIsUnavailable ? "REFUSED" : "ok"),"
                + " https \(rclone.httpsPort)]")
        }
        return json
    }



    /// Breadcrumbs the extension leaves in the App Group (`fpe_diag_*`) and the
    /// size of its coverage profiles.
    static func extensionDiagnostics() -> String {
        var parts: [String] = []
        let defaults = UserDefaults(suiteName: ESAppGroup.id)
        for key in ["fpe_diag_init", "fpe_diag_step1", "fpe_diag_step2", "fpe_diag_step3", "fpe_diag_step4", "fpe_diag_changes"] {
            parts.append("\(key)=\(defaults?.string(forKey: key) ?? "nil")")
        }
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            let dir = group.appendingPathComponent("qa-coverage", isDirectory: true)
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            for f in files {
                parts.append("\(f.lastPathComponent)=\((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1)B")
            }
        }
        return parts.joined(separator: "; ")
    }

    // MARK: - More helpers

    /// SF_DATALESS: the file's bytes are not on this Mac.
    static func isDataless(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return st.st_flags & 0x4000_0000 != 0
    }

    /// Writes `data` to `path` on the backend directly (as another client would).
    static func backendPut(_ path: String, _ data: Data) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fpe-put-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try data.write(to: dir.appendingPathComponent("payload"))
        _ = try await rc("operations/copyfile", ["srcFs": dir.path, "srcRemote": "payload", "dstFs": "\(remote):", "dstRemote": path])
    }

    /// Ask the harness to act on the backend: `ping`, `stop` or `start`
    /// (`/backend/<action>` on its loopback listener). Throws when the harness
    /// does not answer 200 (an older harness, or no harness at all).
    @discardableResult
    static func backendControl(_ action: String) async throws -> String {
        guard let report = reportURL, var components = URLComponents(url: report, resolvingAgainstBaseURL: false) else {
            throw Failure("no harness to ask (-ESFPEReportURL)")
        }
        components.path = "/backend/\(action)"
        guard let url = components.url else { throw Failure("bad backend control URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure("backend \(action): HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// `-ESFPEOnly <prefix>`: see `step`.
    static let onlyPrefix: String? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-ESFPEOnly"), i + 1 < args.count, !args[i + 1].isEmpty else { return nil }
        return args[i + 1]
    }()

    /// A value a step's polling closure fills in for the step to report.
    final class Captured<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    /// Have the harness write `data` at `path` in the served directory, as
    /// another client changing the backend while it is unreachable from here.
    static func harnessPut(_ path: String, _ data: Data) async throws {
        guard let report = reportURL, var components = URLComponents(url: report, resolvingAgainstBaseURL: false) else {
            throw Failure("no harness to ask (-ESFPEReportURL)")
        }
        components.path = "/backend/put/" + path
        guard let url = components.url else { throw Failure("bad backend put URL") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 30
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure("backend put \(path): HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
    }

    // MARK: - Report (App Group container; the harness reads it)

    /// `-ESFPEReportURL http://127.0.0.1:<port>/…` — the harness's loopback
    /// listener. The report travels over loopback because the harness may not
    /// read this app's App Group container (macOS protects it from other apps).
    static var reportURL: URL? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "-ESFPEReportURL"), i + 1 < args.count,
              let url = URL(string: args[i + 1]), url.host == "127.0.0.1" else { return nil }
        return url
    }

    /// An instrumented variant's extensions leave `.profraw` files in the App
    /// Group (`FPECoverageFlush`, every 2s). The harness may not read that
    /// container, so they travel over the same loopback channel; the files are
    /// removed once sent. No-op for an uninstrumented build (no files).
    static func shipCoverage() async {
        guard let url = reportURL,
              let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return }
        try? await Task.sleep(nanoseconds: 3_000_000_000)   // one more flush tick
        let dir = group.appendingPathComponent("qa-coverage", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "profraw" {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if size > 256 * 1_048_576 {   // a profile is a few MB; never push a runaway file through loopback
                print("[FPESelfTest] not shipping \(file.lastPathComponent): \(size) bytes")
                try? FileManager.default.removeItem(at: file)
                continue
            }
            guard let data = try? Data(contentsOf: file) else { continue }
            var request = URLRequest(url: url.deletingLastPathComponent().appendingPathComponent("profraw")
                .appendingPathComponent(file.lastPathComponent))
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            if (try? await URLSession.shared.upload(for: request, from: data)) != nil {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Posts the report (after every step, so a hang still leaves the partial
    /// picture) and keeps a copy in the App Group for a human to look at.
    static func write(_ report: Report) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(report) else { return }
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            let dir = group.appendingPathComponent("fpe-selftest", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: dir.appendingPathComponent("\(report.runID).json"), options: .atomic)
        }
        guard let url = reportURL else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 6)
    }
}
#endif
