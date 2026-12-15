//
//  FSKitVolumeTests.swift
//
//  Operation-level conformance suite for the EnterSpaceFSKit volume.
//
//  WHY THIS EXISTS — read before changing anything here.
//  ----------------------------------------------------
//  A "full operation suite" driven from the shell (ls / cat / cp / mv / mkdir /
//  rm / df / cmp) passed completely against a live mount, and the volume was
//  reported stable. The very next action — a GUI app saving a file — failed
//  with:
//
//      "hello.txt.sb-6b5bb93e-QfuH2u" can't be found
//
//  That `.sb-<hash>-<rand>` sibling is macOS **safe-save**. Cocoa applications
//  never write in place: they write a temp sibling, then atomically swap it
//  with the original (exchangedata → renamex_np(RENAME_SWAP), or
//  -[NSFileManager replaceItemAtURL:...]). *Every real save on that volume was
//  broken while the entire shell suite was green.*
//
//  The lesson is structural, not incidental: shell utilities exercise a small,
//  forgiving subset of filesystem semantics. Applications exercise a much
//  larger one — atomic replacement, exclusive create, clone-copy, byte-range
//  locking, xattrs, fsync ordering. A suite that only runs `cp` and `mv`
//  measures almost nothing about whether the volume is usable.
//
//  So this binary drives the *syscall and Foundation* layer directly. Every
//  test asserts one of:
//     * the operation behaves correctly, or
//     * the operation fails with a specific, defensible errno,
//  and never that it merely "didn't crash". An operation that blocks forever is
//  a FAILURE with diagnostics, never a propagated hang (see `guarded`).
//
//  GROUND TRUTH.
//  The volume is backed by two harness-owned `rclone serve webdav` instances
//  over loopback, each serving a plain local directory. Those directories are
//  handed to this binary, so a write can be asserted **through the volume and
//  on the backing store**. That second assertion is not redundant: `sync`,
//  `unmount` and `deactivate` once all returned success without flushing, so a
//  file written just before teardown was reported stored and then silently
//  discarded. Only a backing-store read catches that class of bug.
//
//  Two remotes are always mounted, because the worst bugs this volume has had
//  were invisible with one: `doGetAttr` answering ENOENT for the synthetic
//  root, `doCreate` prefixing the remote name into the child path, and
//  `doRemove`/`doRename` resolving a path against `getFirstVFS()` — which, with
//  several remotes, could delete from the WRONG one. Go map iteration order
//  decided which. `testCrossRemoteIsolation` is the regression test for that,
//  and it is checked on disk rather than inferred.
//
//  Usage:
//    FSKitVolumeTests <mount-root> <remoteA> <remoteB> <backingA> <backingB> <run-id>
//
//  Emits human-readable progress on stderr and a JSON result document on
//  stdout, which `run.mjs` parses.
//

import Foundation

// MARK: - Constants not reliably imported into Swift

// copyfile(3) flags. Declared here as literals rather than relying on the
// macro import, so this file compiles identically under any toolchain.
private let CF_ACL: Int32 = 1 << 0
private let CF_STAT: Int32 = 1 << 1
private let CF_XATTR: Int32 = 1 << 2
private let CF_DATA: Int32 = 1 << 3
private let CF_ALL: Int32 = CF_ACL | CF_STAT | CF_XATTR | CF_DATA
private let CF_CLONE: Int32 = 1 << 24   // COPYFILE_CLONE — Finder's Duplicate
private let RENAME_SWAP_FLAG: UInt32 = 0x0002
private let RENAME_EXCL_FLAG: UInt32 = 0x0004

/// `struct flock` collides with the `flock(2)` function once both are imported
/// into the same Swift scope, and the compiler resolves the bare name to the
/// function. An explicit typealias in type position disambiguates it.
private typealias FileLock = flock

// MARK: - Result model

enum Status: String, Codable {
    case pass
    case fail
    case skip
    case timeout
}

struct TestResult: Codable {
    let name: String
    let group: String
    let status: Status
    let detail: String
    let ms: Int
}

/// Global run state. Once the volume is judged wedged we stop touching it —
/// continuing to issue syscalls against a hung FSKit volume is how a single
/// stuck operation becomes a machine-wide `getmntinfo(3)` wedge that takes down
/// `mount`, `diskutil` and Finder for every process on the system.
final class Run {
    static var results: [TestResult] = []
    static var volumeWedged = false
    static var wedgedBy = ""

    static func record(_ r: TestResult) {
        results.append(r)
        let mark: String
        switch r.status {
        case .pass: mark = "  ok  "
        case .fail: mark = " FAIL "
        case .skip: mark = " skip "
        case .timeout: mark = "TIMEOUT"
        }
        FileHandle.standardError.write(
            "[\(mark)] \(r.group)/\(r.name)  \(r.detail)\n".data(using: .utf8)!)
    }
}

// MARK: - Hang containment

/// The single most important function in this file.
///
/// A filesystem operation against a broken FSKit volume does not fail — it
/// blocks in the kernel, uninterruptibly, forever. `timeout(1)` cannot help
/// (it is not even installed on stock macOS) and neither can a signal: the
/// thread is parked in a VFS call that never returns.
///
/// So every operation runs on a throwaway thread and the caller waits on a
/// semaphore with a deadline. On expiry we report a TIMEOUT result with
/// diagnostics, mark the volume wedged, and unwind. The stuck thread is
/// deliberately abandoned — it cannot be joined or cancelled, and waiting for
/// it is precisely the hang we are containing. The process exits with results
/// intact; `run.mjs` enforces a second, outer deadline in case even that fails.
func guarded<T>(_ timeout: TimeInterval = 25, _ body: @escaping () -> T) -> T? {
    if Run.volumeWedged { return nil }
    let sem = DispatchSemaphore(value: 0)
    let box = Box<T>()
    let t = Thread {
        box.value = body()
        sem.signal()
    }
    t.stackSize = 1 << 20
    t.start()
    if sem.wait(timeout: .now() + timeout) == .timedOut {
        return nil
    }
    return box.value
}

final class Box<T> { var value: T? }

/// Run one test under the guard. A nil return from `guarded` means the
/// operation never came back.
func test(_ group: String, _ name: String, timeout: TimeInterval = 25,
          _ body: @escaping () throws -> String) {
    if Run.volumeWedged {
        Run.record(TestResult(name: name, group: group, status: .skip,
                              detail: "skipped — volume wedged by \(Run.wedgedBy)", ms: 0))
        return
    }
    let start = Date()
    let outcome: Result<String, Error>? = guarded(timeout) {
        do { return .success(try body()) }
        catch { return .failure(error) }
    }
    let ms = Int(Date().timeIntervalSince(start) * 1000)

    guard let outcome else {
        Run.volumeWedged = true
        Run.wedgedBy = "\(group)/\(name)"
        Run.record(TestResult(
            name: name, group: group, status: .timeout,
            detail: "operation did not return within \(Int(timeout))s — the volume is "
                  + "not answering. Remaining tests are skipped so we do not compound a "
                  + "wedged mount table. Recover with: pkill -9 -f \"Enter Space FSKit Test.app/Contents/Extensions/EnterSpaceFSKit\"",
            ms: ms))
        return
    }
    switch outcome {
    case .success(let detail):
        Run.record(TestResult(name: name, group: group, status: .pass, detail: detail, ms: ms))
    case .failure(let err):
        if let s = err as? Skip {
            Run.record(TestResult(name: name, group: group, status: .skip, detail: s.why, ms: ms))
        } else {
            Run.record(TestResult(name: name, group: group, status: .fail,
                                  detail: "\(err)", ms: ms))
        }
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
struct Skip: Error { let why: String }

func fail(_ msg: String) -> Failure { Failure(msg) }

// MARK: - POSIX helpers

func errnoName(_ e: Int32) -> String {
    let name: String
    switch e {
    case 0: return "0 (success)"
    case EPERM: name = "EPERM"
    case ENOENT: name = "ENOENT"
    case EIO: name = "EIO"
    case EBADF: name = "EBADF"
    case EACCES: name = "EACCES"
    case EEXIST: name = "EEXIST"
    case EXDEV: name = "EXDEV"
    case ENOTDIR: name = "ENOTDIR"
    case EISDIR: name = "EISDIR"
    case EINVAL: name = "EINVAL"
    case ENOSPC: name = "ENOSPC"
    case EROFS: name = "EROFS"
    case ENOTEMPTY: name = "ENOTEMPTY"
    case ENOTSUP: name = "ENOTSUP/EOPNOTSUPP"
    case ENOATTR: name = "ENOATTR"
    case ESTALE: name = "ESTALE"
    case EAGAIN: name = "EAGAIN"
    case EWOULDBLOCK: name = "EWOULDBLOCK"
    case ERANGE: name = "ERANGE"
    default: name = "errno \(e)"
    }
    return "\(name)(\(e)) \(String(cString: strerror(e)))"
}

/// Assert a syscall that returns -1 on error failed with one of `allowed`.
/// "Correct behaviour OR a correct errno" is the contract of this whole suite,
/// so an unexpected-but-plausible errno is still a failure: silently accepting
/// any error is how a broken volume passes a test suite.
func expectFailure(_ rc: Int32, _ allowed: [Int32], _ what: String) throws -> String {
    if rc != -1 {
        throw fail("\(what): expected failure \(allowed.map(errnoName).joined(separator: " or ")), but it SUCCEEDED")
    }
    let e = errno
    guard allowed.contains(e) else {
        throw fail("\(what): failed with \(errnoName(e)); expected \(allowed.map(errnoName).joined(separator: " or "))")
    }
    return "correctly refused with \(errnoName(e))"
}

func expectSuccess(_ rc: Int32, _ what: String) throws {
    if rc == -1 { throw fail("\(what) failed: \(errnoName(errno))") }
}

func randomBytes(_ n: Int) -> Data {
    var d = Data(count: n)
    d.withUnsafeMutableBytes { p in
        arc4random_buf(p.baseAddress, n)
    }
    return d
}

// MARK: - Environment

struct Env {
    let mountRoot: String
    let remoteA: String
    let remoteB: String
    let backingA: String
    let backingB: String
    let runID: String
    /// The third remote: SFTP over loopback with streaming writes on, the one
    /// configuration where an existing file is edited in place with ranged
    /// writes (FSKIT.md §30). Optional: older harnesses do not start it. It
    /// arrives through the environment (ES_FSKIT_REMOTE_C, ES_FSKIT_BACKING_C)
    /// so the positional arguments stay what they always were.
    let remoteC: String?
    let backingC: String?

    /// Per-run working directory inside remote A, reached through the volume.
    var dirA: String { "\(mountRoot)/\(remoteA)/\(runID)" }
    var dirB: String { "\(mountRoot)/\(remoteB)/\(runID)" }
    var dirC: String { "\(mountRoot)/\(remoteC ?? "-")/\(runID)" }
    /// The same directory on remote A's backing store — ground truth on disk.
    var backingDirA: String { "\(backingA)/\(runID)" }
    var backingDirB: String { "\(backingB)/\(runID)" }
    var backingDirC: String { "\(backingC ?? "-")/\(runID)" }

    func a(_ p: String) -> String { "\(dirA)/\(p)" }
    func b(_ p: String) -> String { "\(dirB)/\(p)" }
    func c(_ p: String) -> String { "\(dirC)/\(p)" }
}

let args = CommandLine.arguments
guard args.count >= 7 else {
    FileHandle.standardError.write("usage: FSKitVolumeTests <mount> <remoteA> <remoteB> <backingA> <backingB> <runID>\n".data(using: .utf8)!)
    exit(64)
}
let processEnv = ProcessInfo.processInfo.environment
let env = Env(mountRoot: args[1], remoteA: args[2], remoteB: args[3],
              backingA: args[4], backingB: args[5], runID: args[6],
              remoteC: processEnv["ES_FSKIT_REMOTE_C"].flatMap { $0.isEmpty ? nil : $0 },
              backingC: processEnv["ES_FSKIT_BACKING_C"].flatMap { $0.isEmpty ? nil : $0 })

// `rclone serve webdav` + the VFS cache mean a write through the volume is not
// necessarily on the backing store the instant the syscall returns. Poll rather
// than sleeping a flat interval: a fixed sleep is either flaky or slow, and
// this way a fast path stays fast while a slow one still gets its chance.
func waitForBacking(_ path: String, timeout: TimeInterval = 20,
                    predicate: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate(path) { return true }
        usleep(200_000)
    }
    return false
}

func backingBytes(_ path: String) -> Data? {
    FileManager.default.contents(atPath: path)
}

// MARK: - 1. Core: mount, statfs, enumerate

func coreTests() {
    let g = "core"

    test(g, "statfs-root", timeout: 15) {
        var st = statfs()
        try expectSuccess(statfs(env.mountRoot, &st), "statfs(\(env.mountRoot))")
        guard st.f_blocks > 0 else {
            throw fail("statfs reported f_blocks == 0; the volume claims zero capacity")
        }
        let total = UInt64(st.f_blocks) * UInt64(st.f_bsize)
        let fsType = withUnsafeBytes(of: st.f_fstypename) { raw -> String in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        guard fsType.contains("EnterSpace") else {
            throw fail("mount point is '\(fsType)', not an EnterSpace FSKit volume — refusing to run destructive tests against someone else's filesystem")
        }
        return "fstype=\(fsType) total=\(total / 1_000_000)MB free=\(UInt64(st.f_bfree) * UInt64(st.f_bsize) / 1_000_000)MB"
    }

    test(g, "enumerate-synthetic-root") {
        let entries = try FileManager.default.contentsOfDirectory(atPath: env.mountRoot)
        guard entries.contains(env.remoteA), entries.contains(env.remoteB) else {
            throw fail("root listing \(entries) is missing one of the two mounted remotes "
                     + "[\(env.remoteA), \(env.remoteB)]. A synthetic multi-remote root that "
                     + "cannot enumerate its remotes is the §8 doGetAttr bug.")
        }
        return "root lists \(entries.count) remote(s): \(entries.joined(separator: ", "))"
    }

    test(g, "getattr-synthetic-root") {
        var st = stat()
        try expectSuccess(lstat(env.mountRoot, &st), "lstat(root)")
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw fail("root is not a directory (mode \(String(st.st_mode, radix: 8)))")
        }
        return "root getattr ok, mode \(String(st.st_mode & 0o7777, radix: 8))"
    }

    // The synthetic root has no vfs.Node behind it — creating an entry there
    // would mean creating a *remote*, which is not the filesystem layer's job.
    // EPERM is the designed answer. ENOENT here is the old bug.
    test(g, "create-at-synthetic-root-refused") {
        let p = "\(env.mountRoot)/es-should-never-exist-\(env.runID)"
        let fd = open(p, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        if fd >= 0 {
            close(fd)
            unlink(p)
            throw fail("creating a file at the synthetic root SUCCEEDED — that implies a "
                     + "top-level entry was written into some remote's backing store")
        }
        let e = errno
        guard e == EPERM || e == EACCES || e == EROFS else {
            throw fail("create at synthetic root failed with \(errnoName(e)); expected EPERM. "
                     + "ENOENT specifically means the root item failed to resolve (docs §8.2).")
        }
        return "correctly refused with \(errnoName(e))"
    }

    test(g, "mkdir-at-synthetic-root-refused") {
        let p = "\(env.mountRoot)/es-dir-never-\(env.runID)"
        let rc = mkdir(p, 0o755)
        if rc == 0 { rmdir(p); throw fail("mkdir at synthetic root SUCCEEDED") }
        return try expectFailure(rc, [EPERM, EACCES, EROFS], "mkdir at synthetic root")
    }

    test(g, "lookup-nonexistent-ENOENT") {
        var st = stat()
        let rc = lstat(env.a("no-such-file-\(UUID().uuidString)"), &st)
        return try expectFailure(rc, [ENOENT], "lstat of a nonexistent path")
    }
}

// MARK: - 2. Directory operations

func directoryTests() {
    let g = "dirs"

    test(g, "mkdir-run-dir") {
        try expectSuccess(mkdir(env.dirA, 0o755), "mkdir(\(env.dirA))")
        guard waitForBacking(env.backingDirA) else {
            throw fail("directory created through the volume never appeared on remote A's "
                     + "backing store at \(env.backingDirA)")
        }
        return "created and confirmed on backing store"
    }

    test(g, "mkdir-remote-B-run-dir") {
        try expectSuccess(mkdir(env.dirB, 0o755), "mkdir(\(env.dirB))")
        guard waitForBacking(env.backingDirB) else {
            throw fail("directory created in remote B never appeared at \(env.backingDirB)")
        }
        return "created and confirmed on backing store"
    }

    test(g, "enumerate-empty-dir") {
        let p = env.a("empty")
        try expectSuccess(mkdir(p, 0o755), "mkdir(empty)")
        let entries = try FileManager.default.contentsOfDirectory(atPath: p)
        guard entries.isEmpty else { throw fail("a freshly created directory listed \(entries)") }
        return "empty directory enumerates as empty"
    }

    test(g, "mkdir-nested") {
        let p = env.a("n1/n2/n3")
        try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat(nested)")
        guard waitForBacking("\(env.backingDirA)/n1/n2/n3") else {
            throw fail("nested directories missing from backing store")
        }
        return "3 levels deep, confirmed on backing store"
    }

    // Directory listings are paged over the bridge; a large directory is where
    // an off-by-one in the readdir cookie shows up.
    test(g, "enumerate-many-entries", timeout: 90) {
        let p = env.a("many")
        try expectSuccess(mkdir(p, 0o755), "mkdir(many)")
        let count = 200
        for i in 0..<count {
            let fd = open("\(p)/f\(String(format: "%04d", i)).txt", O_CREAT | O_WRONLY, 0o644)
            guard fd >= 0 else { throw fail("create #\(i) failed: \(errnoName(errno))") }
            close(fd)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: p)
        guard entries.count == count else {
            throw fail("wrote \(count) entries, enumerated \(entries.count) — readdir is dropping "
                     + "or duplicating entries. Missing: \(Set((0..<count).map { "f\(String(format: "%04d", $0)).txt" }).subtracting(entries).sorted().prefix(5))")
        }
        return "\(count) entries written and all \(entries.count) enumerated"
    }

    test(g, "rmdir-non-empty-ENOTEMPTY") {
        let rc = rmdir(env.a("many"))
        return try expectFailure(rc, [ENOTEMPTY, EEXIST], "rmdir of a non-empty directory")
    }

    test(g, "rmdir-empty") {
        let p = env.a("empty")
        try expectSuccess(rmdir(p), "rmdir(empty)")
        var st = stat()
        guard lstat(p, &st) == -1 else { throw fail("directory still present after rmdir") }
        guard waitForBacking("\(env.backingDirA)/empty",
                             predicate: { !FileManager.default.fileExists(atPath: $0) }) else {
            throw fail("directory removed through the volume is still on the backing store")
        }
        return "removed, confirmed gone from backing store"
    }
}

// MARK: - 3. File read/write

func fileIOTests() {
    let g = "file-io"

    test(g, "create-write-read-small") {
        let p = env.a("small.bin")
        let payload = randomBytes(4096)
        let fd = open(p, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        let n = payload.withUnsafeBytes { write(fd, $0.baseAddress, payload.count) }
        close(fd)
        guard n == payload.count else { throw fail("short write: \(n) of \(payload.count)") }

        let back = FileManager.default.contents(atPath: p)
        guard back == payload else {
            throw fail("read-back mismatch through the volume (\(back?.count ?? -1) bytes)")
        }
        guard waitForBacking("\(env.backingDirA)/small.bin"),
              backingBytes("\(env.backingDirA)/small.bin") == payload else {
            throw fail("bytes do not match on remote A's backing store — the write was "
                     + "acknowledged but never durably stored (the §9.3 flush bug)")
        }
        return "4 KiB round-trip identical through volume AND on backing store"
    }

    test(g, "write-read-large-2MiB", timeout: 90) {
        let p = env.a("large.bin")
        let payload = randomBytes(2 * 1024 * 1024)
        try payload.write(to: URL(fileURLWithPath: p))
        let back = try Data(contentsOf: URL(fileURLWithPath: p))
        guard back == payload else { throw fail("2 MiB read-back mismatch (\(back.count) bytes)") }
        guard waitForBacking("\(env.backingDirA)/large.bin", timeout: 60),
              backingBytes("\(env.backingDirA)/large.bin") == payload else {
            throw fail("2 MiB payload did not land intact on the backing store")
        }
        return "2 MiB round-trip identical through volume AND on backing store"
    }

    test(g, "read-at-offset-and-EOF") {
        let p = env.a("small.bin")
        let fd = open(p, O_RDONLY)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 256)
        let n = pread(fd, &buf, 256, 1024)
        guard n == 256 else { throw fail("pread at offset 1024 returned \(n), expected 256") }
        // Past EOF must be a clean 0, not an error and not a hang.
        let eof = pread(fd, &buf, 256, 1_000_000)
        guard eof == 0 else { throw fail("pread past EOF returned \(eof), expected 0") }
        return "pread at offset ok; pread past EOF returns 0"
    }

    test(g, "append-O_APPEND") {
        let p = env.a("append.txt")
        let first = Data("first\n".utf8), second = Data("second\n".utf8)
        try first.write(to: URL(fileURLWithPath: p))
        let fd = open(p, O_WRONLY | O_APPEND)
        guard fd >= 0 else { throw fail("open O_APPEND failed: \(errnoName(errno))") }
        _ = second.withUnsafeBytes { write(fd, $0.baseAddress, second.count) }
        close(fd)
        let back = FileManager.default.contents(atPath: p)
        guard back == first + second else {
            throw fail("append produced \(String(data: back ?? Data(), encoding: .utf8) ?? "nil")")
        }
        return "append preserved existing content"
    }

    test(g, "overwrite-O_TRUNC") {
        let p = env.a("append.txt")
        let fresh = Data("replaced\n".utf8)
        let fd = open(p, O_WRONLY | O_TRUNC)
        guard fd >= 0 else { throw fail("open O_TRUNC failed: \(errnoName(errno))") }
        _ = fresh.withUnsafeBytes { write(fd, $0.baseAddress, fresh.count) }
        close(fd)
        let back = FileManager.default.contents(atPath: p)
        guard back == fresh else {
            throw fail("O_TRUNC left \(back?.count ?? -1) bytes, expected \(fresh.count) — "
                     + "truncation on open is not taking effect")
        }
        return "O_TRUNC replaced content exactly"
    }

    test(g, "exclusive-create-O_EXCL-EEXIST") {
        let p = env.a("excl.txt")
        let fd = open(p, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        guard fd >= 0 else { throw fail("first O_EXCL create failed: \(errnoName(errno))") }
        close(fd)
        // The second must be refused. Apps use O_EXCL for lock files and for
        // safe-save temp names; a volume that quietly allows a second create
        // silently breaks mutual exclusion.
        let again = open(p, O_CREAT | O_WRONLY | O_EXCL, 0o644)
        if again >= 0 { close(again); throw fail("second O_EXCL create SUCCEEDED — exclusive create is not exclusive") }
        return try expectFailure(-1, [EEXIST], "second O_EXCL create")
    }

    test(g, "truncate-shrink-and-grow") {
        let p = env.a("trunc.bin")
        try randomBytes(8192).write(to: URL(fileURLWithPath: p))
        try expectSuccess(truncate(p, 1000), "truncate to 1000")
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat after shrink")
        guard st.st_size == 1000 else { throw fail("shrink: size is \(st.st_size), expected 1000") }
        // Growing creates a hole; the tail must read back as zeroes.
        try expectSuccess(truncate(p, 5000), "truncate to 5000")
        try expectSuccess(lstat(p, &st), "lstat after grow")
        guard st.st_size == 5000 else { throw fail("grow: size is \(st.st_size), expected 5000") }
        let back = FileManager.default.contents(atPath: p) ?? Data()
        guard back.count == 5000 else { throw fail("read back \(back.count) bytes, expected 5000") }
        guard back[1000..<5000].allSatisfy({ $0 == 0 }) else {
            throw fail("the region added by truncate-grow is not zero-filled")
        }
        return "shrink to 1000 and grow to 5000 both correct, hole reads as zeroes"
    }

    test(g, "sparse-write-at-offset") {
        let p = env.a("sparse.bin")
        let fd = open(p, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        let tail = Data("TAIL".utf8)
        let n = tail.withUnsafeBytes { pwrite(fd, $0.baseAddress, tail.count, 100_000) }
        close(fd)
        guard n == tail.count else { throw fail("pwrite at 100000 returned \(n)") }
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat(sparse)")
        guard st.st_size == 100_004 else {
            throw fail("sparse file size is \(st.st_size), expected 100004")
        }
        let back = FileManager.default.contents(atPath: p) ?? Data()
        guard back.count == 100_004, back.suffix(4) == tail else {
            throw fail("sparse read-back wrong: \(back.count) bytes, tail \(Array(back.suffix(4)))")
        }
        guard back.prefix(100_000).allSatisfy({ $0 == 0 }) else {
            throw fail("the hole in a sparse file did not read back as zeroes")
        }
        return "write at offset 100000 produced a correct 100004-byte sparse file"
    }

    test(g, "unlink") {
        let p = env.a("trunc.bin")
        try expectSuccess(unlink(p), "unlink")
        var st = stat()
        guard lstat(p, &st) == -1 else { throw fail("file still visible after unlink") }
        guard waitForBacking("\(env.backingDirA)/trunc.bin",
                             predicate: { !FileManager.default.fileExists(atPath: $0) }) else {
            throw fail("unlinked file is still on the backing store")
        }
        return "removed, confirmed gone from backing store"
    }
}

// MARK: - 4. Attributes

func attributeTests() {
    let g = "attrs"

    test(g, "getattr-size-matches") {
        let p = env.a("attr.bin")
        try randomBytes(1234).write(to: URL(fileURLWithPath: p))
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat")
        guard st.st_size == 1234 else { throw fail("st_size is \(st.st_size), expected 1234") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw fail("not reported as a regular file") }
        return "size, type and mode all consistent"
    }

    // chmod may legitimately be unsupported: WebDAV has no POSIX mode. What is
    // NOT acceptable is claiming success and silently discarding it, because
    // an installer or a build script will then produce non-executable output
    // with no error anywhere.
    test(g, "setattr-chmod") {
        let p = env.a("attr.bin")
        let rc = chmod(p, 0o600)
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EPERM, EACCES, EINVAL], "chmod")
        }
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat after chmod")
        if (st.st_mode & 0o777) != 0o600 {
            throw fail("chmod returned success but mode is \(String(st.st_mode & 0o777, radix: 8)), "
                     + "not 600 — the change was silently discarded. Returning ENOTSUP would be "
                     + "correct; claiming success and doing nothing is not.")
        }
        return "chmod 600 applied and readable back"
    }

    test(g, "setattr-utimes") {
        let p = env.a("attr.bin")
        let target = Date(timeIntervalSince1970: 1_600_000_000)
        var times = [timeval(tv_sec: 1_600_000_000, tv_usec: 0),
                     timeval(tv_sec: 1_600_000_000, tv_usec: 0)]
        let rc = utimes(p, &times)
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EPERM, EACCES], "utimes")
        }
        var st = stat()
        try expectSuccess(lstat(p, &st), "lstat after utimes")
        let drift = abs(Double(st.st_mtimespec.tv_sec) - target.timeIntervalSince1970)
        if drift > 2 {
            throw fail("utimes returned success but mtime is \(st.st_mtimespec.tv_sec), "
                     + "\(Int(drift))s from the requested value — silently discarded")
        }
        return "mtime set and read back within \(Int(drift))s"
    }
}

// MARK: - 5. Application-level semantics — the ones the shell suite missed

func applicationSemanticsTests() {
    let g = "app-semantics"

    // ---------------------------------------------------------------------
    // THE test. This is the exact shape of the failure the shell suite missed.
    //
    // Cocoa's save path: write the new content to a sibling temp file named
    // `<name>.sb-<hex>-<rand>`, then atomically replace the original with it.
    // -[NSFileManager replaceItemAtURL:...] is that operation, and it is what
    // every NSDocument-based app, TextEdit, Preview and Xcode ultimately call.
    // If this fails, no GUI application can save to the volume, no matter how
    // green `cp` and `mv` are.
    // ---------------------------------------------------------------------
    test(g, "safe-save-replaceItemAt", timeout: 40) {
        let original = URL(fileURLWithPath: env.a("document.txt"))
        let v1 = Data("version one\n".utf8)
        let v2 = Data("version two — written by safe-save\n".utf8)
        try v1.write(to: original)

        // Cocoa writes the replacement as a sibling in the SAME directory, with
        // exactly this name shape. Reproduce it faithfully — a temp file in
        // /tmp would cross devices and exercise a different code path.
        let temp = URL(fileURLWithPath: env.a("document.txt.sb-\(String(format: "%08x", UInt32.random(in: 0...UInt32.max)))-\(randomSuffix())"))
        try v2.write(to: temp)

        var resulting: NSURL?
        do {
            try FileManager.default.replaceItem(at: original,
                                                withItemAt: temp,
                                                backupItemName: nil,
                                                options: [],
                                                resultingItemURL: &resulting)
        } catch {
            throw fail("replaceItemAt FAILED: \(error). This is the safe-save path — every "
                     + "Cocoa application save on this volume is broken while this fails, "
                     + "even though cp/mv/cat all work.")
        }
        let final = (resulting as URL?) ?? original
        let back = try Data(contentsOf: final)
        guard back == v2 else {
            throw fail("replaceItemAt reported success but the file contains "
                     + "\(String(data: back, encoding: .utf8) ?? "<binary>") instead of the new version")
        }
        guard !FileManager.default.fileExists(atPath: temp.path) else {
            throw fail("the .sb- temp sibling survived the replacement — it should have been consumed")
        }
        guard waitForBacking("\(env.backingDirA)/document.txt", timeout: 30,
                             predicate: { backingBytes($0) == v2 }) else {
            throw fail("safe-save succeeded through the volume but the backing store still "
                     + "holds the old content — the atomic swap did not reach storage")
        }
        return "atomic replace via .sb- sibling succeeded, new content on backing store"
    }

    test(g, "safe-save-with-backup-item", timeout: 40) {
        let original = URL(fileURLWithPath: env.a("doc-backup.txt"))
        let v1 = Data("original\n".utf8), v2 = Data("updated\n".utf8)
        try v1.write(to: original)
        let temp = URL(fileURLWithPath: env.a("doc-backup.txt.sb-\(randomSuffix())"))
        try v2.write(to: temp)
        var resulting: NSURL?
        do {
            try FileManager.default.replaceItem(at: original, withItemAt: temp,
                                                backupItemName: "doc-backup.txt~",
                                                options: [], resultingItemURL: &resulting)
        } catch {
            throw fail("replaceItemAt with a backupItemName failed: \(error)")
        }
        let back = try Data(contentsOf: (resulting as URL?) ?? original)
        guard back == v2 else { throw fail("content is not the replacement") }
        return "replace-with-backup succeeded"
    }

    // renamex_np(RENAME_SWAP) is the primitive underneath the modern safe-save
    // (exchangedata's replacement). Apps use it directly too.
    test(g, "renamex_np-RENAME_SWAP") {
        let p1 = env.a("swap-a.txt"), p2 = env.a("swap-b.txt")
        let d1 = Data("AAAA\n".utf8), d2 = Data("BBBB\n".utf8)
        try d1.write(to: URL(fileURLWithPath: p1))
        try d2.write(to: URL(fileURLWithPath: p2))
        let rc = renamex_np(p1, p2, RENAME_SWAP_FLAG)
        if rc == -1 {
            // ENOTSUP is defensible — but then Cocoa must fall back, and the
            // replaceItemAt test above is what proves the fallback works.
            return try expectFailure(rc, [ENOTSUP, EINVAL], "renamex_np(RENAME_SWAP)")
        }
        let back1 = FileManager.default.contents(atPath: p1)
        let back2 = FileManager.default.contents(atPath: p2)
        guard back1 == d2, back2 == d1 else {
            throw fail("RENAME_SWAP returned success but contents were not exchanged "
                     + "(a=\(String(data: back1 ?? Data(), encoding: .utf8) ?? "nil"), "
                     + "b=\(String(data: back2 ?? Data(), encoding: .utf8) ?? "nil"))")
        }
        return "the two files were genuinely exchanged"
    }

    test(g, "renamex_np-RENAME_EXCL") {
        let src = env.a("excl-src.txt"), dst = env.a("swap-a.txt")  // dst exists
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: src))
        let rc = renamex_np(src, dst, RENAME_EXCL_FLAG)
        if rc == 0 { throw fail("RENAME_EXCL overwrote an existing destination") }
        return try expectFailure(rc, [EEXIST, ENOTSUP, EINVAL], "renamex_np(RENAME_EXCL) onto an existing file")
    }

    // Renaming to a NEW name and renaming ONTO AN EXISTING FILE are different
    // operations in the backend. Only the former was ever tested; the latter is
    // what every atomic-write fallback does.
    test(g, "rename-to-new-name") {
        let src = env.a("rn-src.txt"), dst = env.a("rn-dst.txt")
        let payload = Data("renamed\n".utf8)
        try payload.write(to: URL(fileURLWithPath: src))
        try expectSuccess(rename(src, dst), "rename to a new name")
        guard FileManager.default.contents(atPath: dst) == payload else {
            throw fail("content changed across the rename")
        }
        var st = stat()
        guard lstat(src, &st) == -1 else { throw fail("the source still exists after rename") }
        return "renamed, source gone, content intact"
    }

    test(g, "rename-onto-existing-destination") {
        let src = env.a("ov-src.txt"), dst = env.a("ov-dst.txt")
        let newData = Data("the new content\n".utf8)
        try Data("the old content\n".utf8).write(to: URL(fileURLWithPath: dst))
        try newData.write(to: URL(fileURLWithPath: src))
        let rc = rename(src, dst)
        try expectSuccess(rc, "rename onto an existing destination")
        guard FileManager.default.contents(atPath: dst) == newData else {
            throw fail("rename onto an existing file left the OLD content in place — "
                     + "the destination was not replaced")
        }
        var st = stat()
        guard lstat(src, &st) == -1 else { throw fail("source survived the rename") }
        guard waitForBacking("\(env.backingDirA)/ov-dst.txt", timeout: 30,
                             predicate: { backingBytes($0) == newData }) else {
            throw fail("the replacement did not reach the backing store")
        }
        return "destination replaced atomically, confirmed on backing store"
    }

    test(g, "fsync-and-F_FULLFSYNC") {
        let p = env.a("fsync.bin")
        let payload = randomBytes(64 * 1024)
        let fd = open(p, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        _ = payload.withUnsafeBytes { write(fd, $0.baseAddress, payload.count) }
        var notes: [String] = []
        if fsync(fd) == -1 {
            let e = errno
            guard e == ENOTSUP || e == EINVAL else {
                close(fd); throw fail("fsync failed with \(errnoName(e))")
            }
            notes.append("fsync \(errnoName(e))")
        } else { notes.append("fsync ok") }
        // F_FULLFSYNC is what databases (and CoreData/SQLite) use for durability.
        if fcntl(fd, F_FULLFSYNC) == -1 {
            let e = errno
            guard e == ENOTSUP || e == EINVAL || e == ENOTTY else {
                close(fd); throw fail("F_FULLFSYNC failed with \(errnoName(e))")
            }
            notes.append("F_FULLFSYNC \(errnoName(e))")
        } else { notes.append("F_FULLFSYNC ok") }
        close(fd)
        // Whatever the sync primitives report, the bytes must actually land.
        guard waitForBacking("\(env.backingDirA)/fsync.bin", timeout: 40,
                             predicate: { backingBytes($0) == payload }) else {
            throw fail("after fsync/F_FULLFSYNC the bytes are still not on the backing store — "
                     + "a sync primitive that returns success without flushing is the §9.3 bug")
        }
        return notes.joined(separator: ", ") + "; bytes confirmed durable"
    }

    // copyfile(3) with COPYFILE_CLONE is what Finder's Duplicate uses. On a
    // filesystem with no clone support it must fall back to a byte copy, not
    // fail — but a clean ENOTSUP is also an answer we can live with.
    test(g, "copyfile-COPYFILE_CLONE", timeout: 60) {
        let src = env.a("clone-src.bin"), dst = env.a("clone-dst.bin")
        let payload = randomBytes(128 * 1024)
        try payload.write(to: URL(fileURLWithPath: src))
        let rc = copyfile(src, dst, nil, copyfile_flags_t(CF_CLONE | CF_ALL))
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EINVAL, EXDEV], "copyfile(COPYFILE_CLONE)")
        }
        guard FileManager.default.contents(atPath: dst) == payload else {
            throw fail("clone-copy produced different bytes at the destination")
        }
        return "clone-copy fell back correctly and produced identical bytes"
    }

    test(g, "copyfile-COPYFILE_ALL", timeout: 60) {
        let src = env.a("clone-src.bin"), dst = env.a("copy-all.bin")
        let payload = FileManager.default.contents(atPath: src)
        let rc = copyfile(src, dst, nil, copyfile_flags_t(CF_ALL))
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EINVAL], "copyfile(COPYFILE_ALL)")
        }
        guard FileManager.default.contents(atPath: dst) == payload else {
            throw fail("copyfile produced different bytes")
        }
        return "byte-identical copy"
    }

    test(g, "flock-exclusive") {
        let p = env.a("lock.txt")
        let fd = open(p, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == -1 {
            return try expectFailure(-1, [ENOTSUP, EINVAL, EOPNOTSUPP], "flock(LOCK_EX)")
        }
        // A second descriptor must not also get the exclusive lock.
        let fd2 = open(p, O_RDWR)
        guard fd2 >= 0 else { throw fail("second open failed") }
        defer { close(fd2) }
        let second = flock(fd2, LOCK_EX | LOCK_NB)
        if second == 0 {
            throw fail("two exclusive flocks were granted on the same file simultaneously — "
                     + "locking is accepted but not enforced, which is worse than ENOTSUP "
                     + "because apps will trust it")
        }
        guard errno == EWOULDBLOCK || errno == EAGAIN else {
            throw fail("second flock failed with \(errnoName(errno)), expected EWOULDBLOCK")
        }
        _ = flock(fd, LOCK_UN)
        return "exclusive lock granted once and correctly denied to a second holder"
    }

    test(g, "fcntl-F_SETLK-byte-range") {
        let p = env.a("lock.txt")
        let fd = open(p, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        defer { close(fd) }
        var fl = FileLock(l_start: 0, l_len: 128, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        let rc = fcntl(fd, F_SETLK, &fl)
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EINVAL, EOPNOTSUPP, EACCES, EAGAIN],
                                     "fcntl(F_SETLK) byte-range lock")
        }
        fl.l_type = Int16(F_UNLCK)
        _ = fcntl(fd, F_SETLK, &fl)
        return "byte-range write lock acquired and released"
    }

    test(g, "mmap-read", timeout: 40) {
        let p = env.a("mmap.bin")
        let payload = randomBytes(64 * 1024)
        try payload.write(to: URL(fileURLWithPath: p))
        let fd = open(p, O_RDONLY)
        guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
        defer { close(fd) }
        let len = payload.count
        let addr = mmap(nil, len, PROT_READ, MAP_PRIVATE, fd, 0)
        if addr == MAP_FAILED {
            return try expectFailure(-1, [ENOTSUP, ENODEV, EINVAL, EACCES], "mmap(PROT_READ)")
        }
        defer { munmap(addr, len) }
        let mapped = Data(bytes: addr!, count: len)
        guard mapped == payload else {
            throw fail("mmap'd bytes differ from the file's contents")
        }
        return "64 KiB mapping read back identical"
    }

    // NSFileCoordinator is how NSDocument, iCloud-aware apps and many editors
    // serialise access. It layers on top of the same primitives but has its own
    // failure modes (it can deadlock waiting for a presenter).
    test(g, "NSFileCoordinator-coordinated-write", timeout: 40) {
        let url = URL(fileURLWithPath: env.a("coordinated.txt"))
        let payload = Data("coordinated write\n".utf8)
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var innerError: Error?
        coordinator.coordinate(writingItemAt: url, options: .forReplacing,
                               error: &coordError) { writeURL in
            do { try payload.write(to: writeURL) } catch { innerError = error }
        }
        if let coordError {
            throw fail("NSFileCoordinator refused to coordinate the write: \(coordError)")
        }
        if let innerError { throw fail("the coordinated write itself failed: \(innerError)") }
        guard FileManager.default.contents(atPath: url.path) == payload else {
            throw fail("coordinated write did not produce the expected content")
        }
        return "coordinated write completed and content verified"
    }
}

func randomSuffix() -> String {
    let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    return String((0..<6).map { _ in alphabet.randomElement()! })
}

// MARK: - 6. Extended attributes

// The volume does not conform to FSVolume.XattrOperations. rclone has no xattr
// support, so ENOTSUP/ENOATTR is the honest and correct answer — but it must be
// RETURNED. An unimplemented operation that hangs, or that reports success and
// discards the data, breaks Finder tags, quarantine flags and resource forks in
// ways that are extremely hard to trace back here.
func xattrTests() {
    let g = "xattr"
    let p = env.a("xattr-target.txt")

    test(g, "xattr-setup") {
        try Data("xattr target\n".utf8).write(to: URL(fileURLWithPath: p))
        return "target file created"
    }

    test(g, "setxattr") {
        let value = Data("hello".utf8)
        let rc = value.withUnsafeBytes {
            setxattr(p, "com.enterspace.test", $0.baseAddress, value.count, 0, 0)
        }
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, EPERM, EACCES, EINVAL], "setxattr")
        }
        return "setxattr SUCCEEDED — the volume claims xattr support; getxattr must agree"
    }

    test(g, "getxattr") {
        var buf = [UInt8](repeating: 0, count: 256)
        let n = getxattr(p, "com.enterspace.test", &buf, 256, 0, 0)
        if n == -1 {
            let e = errno
            guard e == ENOTSUP || e == ENOATTR || e == EPERM || e == EACCES else {
                throw fail("getxattr failed with \(errnoName(e)); expected ENOTSUP or ENOATTR")
            }
            return "correctly refused with \(errnoName(e))"
        }
        let got = String(bytes: buf[0..<n], encoding: .utf8) ?? "<binary>"
        guard got == "hello" else {
            throw fail("setxattr reported success but getxattr returned '\(got)' — "
                     + "the attribute was silently discarded")
        }
        return "round-tripped the attribute value"
    }

    test(g, "listxattr") {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = listxattr(p, &buf, 4096, 0)
        if n == -1 {
            return try expectFailure(-1, [ENOTSUP, EPERM, EACCES], "listxattr")
        }
        return "listxattr returned \(n) byte(s) of names"
    }

    test(g, "removexattr") {
        let rc = removexattr(p, "com.enterspace.test", 0)
        if rc == -1 {
            return try expectFailure(rc, [ENOTSUP, ENOATTR, EPERM, EACCES], "removexattr")
        }
        return "removexattr succeeded"
    }

    // Finder writes com.apple.FinderInfo and quarantine attributes on almost
    // every file it touches, and NSDocument's safe-save copies the source's
    // xattrs onto the replacement. This is the concrete reason absent
    // XattrOperations can break saves rather than merely limiting features.
    test(g, "finder-style-xattr-does-not-block-write") {
        let target = env.a("finder-style.txt")
        let payload = Data("content\n".utf8)
        try payload.write(to: URL(fileURLWithPath: target))
        let quarantine = Data("0081;00000000;TestHarness;".utf8)
        _ = quarantine.withUnsafeBytes {
            setxattr(target, "com.apple.quarantine", $0.baseAddress, quarantine.count, 0, 0)
        }
        // Whether or not the xattr stuck, the FILE must still be intact and
        // writable. A volume that fails the write because an xattr call failed
        // is the failure mode we care about.
        guard FileManager.default.contents(atPath: target) == payload else {
            throw fail("the file's content was damaged by an attempted xattr write")
        }
        try Data("rewritten\n".utf8).write(to: URL(fileURLWithPath: target))
        guard FileManager.default.contents(atPath: target) == Data("rewritten\n".utf8) else {
            throw fail("could not rewrite a file after an xattr attempt")
        }
        return "an unsupported xattr write did not compromise the file or later writes"
    }
}

// MARK: - 7. Multi-remote semantics — the regression tests that matter most

// `doCreate`, `doRemove` and `doRename` all once resolved a path and applied it
// to `getFirstVFS()`. With two or more remotes, "first" is Go map iteration
// order, so an operation aimed at remote A could be executed against remote B —
// at a path that usually did not exist, and occasionally did. That is silent
// cross-remote data loss against real cloud storage.
//
// These tests check the BACKING STORES on disk, so the assertion is a fact
// rather than an inference.
func multiRemoteTests() {
    let g = "multi-remote"

    test(g, "create-in-A-lands-only-in-A", timeout: 60) {
        let marker = "isolation-marker-\(env.runID).txt"
        let payload = Data("this must exist only in remote A\n".utf8)
        try payload.write(to: URL(fileURLWithPath: env.a(marker)))

        guard waitForBacking("\(env.backingDirA)/\(marker)", timeout: 30) else {
            throw fail("the file never reached remote A's backing store at all")
        }
        // The whole point: scan remote B's ENTIRE served tree for the name.
        let strays = findByName(root: env.backingB, name: marker)
        guard strays.isEmpty else {
            throw fail("CROSS-REMOTE LEAK: a file created in '\(env.remoteA)' also appeared in "
                     + "'\(env.remoteB)' at \(strays). This is the getFirstVFS() bug — an "
                     + "operation aimed at one remote executed against another.")
        }
        return "present in A's backing store, absent from B's entire tree"
    }

    test(g, "remove-in-A-does-not-touch-B", timeout: 60) {
        let name = "remove-probe-\(env.runID).txt"
        let inA = env.a(name), inB = env.b(name)
        // Same filename in BOTH remotes. If removal resolves against the wrong
        // VFS, the sibling in B is what disappears.
        try Data("A\n".utf8).write(to: URL(fileURLWithPath: inA))
        try Data("B\n".utf8).write(to: URL(fileURLWithPath: inB))
        guard waitForBacking("\(env.backingDirA)/\(name)", timeout: 30),
              waitForBacking("\(env.backingDirB)/\(name)", timeout: 30) else {
            throw fail("could not stage identically named probes in both remotes")
        }
        try expectSuccess(unlink(inA), "unlink in remote A")
        guard waitForBacking("\(env.backingDirA)/\(name)", timeout: 30,
                             predicate: { !FileManager.default.fileExists(atPath: $0) }) else {
            throw fail("the file was not removed from remote A's backing store")
        }
        guard FileManager.default.fileExists(atPath: "\(env.backingDirB)/\(name)"),
              backingBytes("\(env.backingDirB)/\(name)") == Data("B\n".utf8) else {
            throw fail("CROSS-REMOTE DELETE: unlinking '\(name)' in '\(env.remoteA)' also removed "
                     + "or altered the identically named file in '\(env.remoteB)'. This is the "
                     + "doRemove/getFirstVFS() data-loss bug.")
        }
        return "A's copy removed, B's identically named copy untouched"
    }

    test(g, "rename-in-A-does-not-touch-B", timeout: 60) {
        let name = "rename-probe-\(env.runID).txt"
        let inA = env.a(name), inB = env.b(name)
        try Data("A\n".utf8).write(to: URL(fileURLWithPath: inA))
        try Data("B\n".utf8).write(to: URL(fileURLWithPath: inB))
        guard waitForBacking("\(env.backingDirA)/\(name)", timeout: 30),
              waitForBacking("\(env.backingDirB)/\(name)", timeout: 30) else {
            throw fail("could not stage identically named probes in both remotes")
        }
        try expectSuccess(rename(inA, env.a("renamed-\(name)")), "rename within remote A")
        guard FileManager.default.fileExists(atPath: "\(env.backingDirB)/\(name)") else {
            throw fail("CROSS-REMOTE RENAME: renaming in '\(env.remoteA)' removed the identically "
                     + "named file from '\(env.remoteB)' — the doRename/getFirstVFS() bug")
        }
        return "A's file renamed, B's identically named file untouched"
    }

    // Two remotes are two filesystems. A rename across them cannot be atomic,
    // so EXDEV is the correct answer — and it is what makes Finder fall back to
    // copy-then-delete instead of losing the file.
    test(g, "cross-remote-rename-EXDEV", timeout: 60) {
        let src = env.a("xdev-src.txt"), dst = env.b("xdev-dst.txt")
        try Data("cross\n".utf8).write(to: URL(fileURLWithPath: src))
        let rc = rename(src, dst)
        if rc == 0 {
            throw fail("a rename ACROSS remotes reported success. Either the file silently "
                     + "moved between two different backing stores, or it was lost. EXDEV is "
                     + "the correct answer here.")
        }
        let result = try expectFailure(rc, [EXDEV], "rename across two remotes")
        // The source must survive a refused rename.
        guard FileManager.default.fileExists(atPath: src) else {
            throw fail("the rename was refused but the SOURCE FILE IS GONE — data loss")
        }
        return result + "; source intact"
    }

    test(g, "operations-inside-remote-B-work", timeout: 60) {
        let p = env.b("b-side.txt")
        let payload = randomBytes(2048)
        try payload.write(to: URL(fileURLWithPath: p))
        guard FileManager.default.contents(atPath: p) == payload else {
            throw fail("read-back through remote B mismatched")
        }
        guard waitForBacking("\(env.backingDirB)/b-side.txt", timeout: 30,
                             predicate: { backingBytes($0) == payload }) else {
            throw fail("remote B's write did not reach its own backing store")
        }
        try expectSuccess(unlink(p), "unlink in remote B")
        return "the second remote is independently functional"
    }

    test(g, "safe-save-in-remote-B", timeout: 60) {
        // Safe-save is the operation that matters most, so prove it is not an
        // accident of whichever remote happens to be first.
        let original = URL(fileURLWithPath: env.b("doc-b.txt"))
        let v2 = Data("second version in remote B\n".utf8)
        try Data("first\n".utf8).write(to: original)
        let temp = URL(fileURLWithPath: env.b("doc-b.txt.sb-\(randomSuffix())"))
        try v2.write(to: temp)
        do {
            try FileManager.default.replaceItem(at: original, withItemAt: temp,
                                                backupItemName: nil, options: [],
                                                resultingItemURL: nil)
        } catch {
            throw fail("safe-save failed in the SECOND remote: \(error)")
        }
        guard try Data(contentsOf: original) == v2 else {
            throw fail("safe-save in remote B did not produce the new content")
        }
        return "safe-save works in the second remote too"
    }
}

/// Walk a local directory tree looking for a filename. Used only against the
/// harness's own served directories, never through the volume.
func findByName(root: String, name: String) -> [String] {
    var hits: [String] = []
    guard let e = FileManager.default.enumerator(atPath: root) else { return hits }
    for case let rel as String in e where (rel as NSString).lastPathComponent == name {
        hits.append("\(root)/\(rel)")
    }
    return hits
}

// MARK: - 7b. Upload durability — "the copy finished" has to mean "the bytes are on the remote"

/// Writes `payload` to `path` through the volume and returns the close(2) result and errno.
/// The close is the point that matters: the bridge makes it wait for this file's upload.
func writeAndClose(_ path: String, _ payload: Data) throws -> (closeResult: Int32, closeErrno: Int32) {
    let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
    guard fd >= 0 else { throw fail("open failed: \(errnoName(errno))") }
    let n = payload.withUnsafeBytes { write(fd, $0.baseAddress, payload.count) }
    guard n == payload.count else { close(fd); throw fail("short write: \(n) of \(payload.count)") }
    errno = 0
    let r = close(fd)
    return (r, errno)
}

func uploadTests() {
    let g = "uploads"

    // After close returns success the bytes must ALREADY be on the remote: no polling, no grace.
    test(g, "close-means-the-bytes-are-on-the-remote", timeout: 60) {
        let payload = randomBytes(1024 * 1024)
        let (r, e) = try writeAndClose(env.a("confirmed.bin"), payload)
        guard r == 0 else { throw fail("close failed: \(errnoName(e))") }
        guard backingBytes("\(env.backingDirA)/confirmed.bin") == payload else {
            throw fail("close(2) returned success but the file is not (fully) on remote A's backing store: "
                     + "the copy was reported finished before the upload was")
        }
        return "1 MiB on the backing store the instant close returned"
    }

    // An upload that keeps failing must fail the close (EIO), must not lose the data (it is
    // still readable through the volume), and must retry by itself once the remote is back.
    test(g, "a-failing-upload-fails-close-keeps-the-data-and-retries", timeout: 120) {
        let backing = env.backingDirA
        let payload = randomBytes(256 * 1024)
        // The served folder cannot be written to: the WebDAV PUT fails.
        guard chmod(backing, 0o555) == 0 else { throw fail("chmod \(backing): \(errnoName(errno))") }
        var repaired = false
        func repair() { if !repaired { _ = chmod(backing, 0o755); repaired = true } }
        defer { repair() }

        let started = Date()
        let (r, e) = try writeAndClose(env.a("stuck.bin"), payload)
        let took = Date().timeIntervalSince(started)
        guard r != 0 else {
            throw fail("close succeeded for a file the remote refused: the copy would have been reported finished")
        }
        guard e == EIO else { throw fail("close failed with \(errnoName(e)), expected EIO") }
        guard took < 25 else { throw fail("close took \(took)s to report the failure; FSKit gives up at about 20s") }

        // The data is not lost: still readable through the volume.
        guard FileManager.default.contents(atPath: env.a("stuck.bin")) == payload else {
            throw fail("the file that failed to upload is no longer readable through the volume")
        }
        // The remote comes back; the queued file uploads by itself.
        repair()
        guard waitForBacking("\(env.backingDirA)/stuck.bin", timeout: 90,
                             predicate: { backingBytes($0) == payload }) else {
            throw fail("the file never uploaded after the remote recovered: it was not retried")
        }
        return "close failed with EIO in \(String(format: "%.1f", took))s, data stayed readable, and it uploaded once the remote returned"
    }
}

// MARK: - 8. Cleanup

// MARK: - Group: in-place edits on a streaming remote (FSKIT.md §30)

/// The sequence Lathe 1.4 uses to rewrite an MP4's `moov` atom in place, as
/// the syscalls the kernel sends the volume: open the existing film read-write
/// WITHOUT truncating it, pwrite a block at EOF, fsync, pwrite 8 bytes at a
/// mid-file offset, fsync, ftruncate to the new length, read back, close. On a
/// remote with streaming writes on this used to fail at the open (EPERM) or
/// at the first fsync (EIO), and the tag editor fell back to re-uploading the
/// whole film. With ranged writes each step goes to the remote as exactly the
/// bytes it touches.
func latheSequence(_ p: String, original: Data, block: Data, patch: Data, patchAt: Int, newSize: Int) throws -> Data {
    let fd = open(p, O_RDWR)
    guard fd >= 0 else { throw fail("open(O_RDWR) of an existing file failed: \(errnoName(errno)) — the in-place edit is refused") }
    defer { close(fd) }
    var n = block.withUnsafeBytes { pwrite(fd, $0.baseAddress, block.count, off_t(original.count)) }
    guard n == block.count else { throw fail("append at EOF wrote \(n) of \(block.count): \(errnoName(errno))") }
    guard fsync(fd) == 0 else { throw fail("fsync after the append failed: \(errnoName(errno))") }
    if fcntl(fd, F_FULLFSYNC) == -1 {
        let e = errno
        guard e == ENOTSUP || e == EINVAL || e == ENOTTY else { throw fail("F_FULLFSYNC after the append failed: \(errnoName(e))") }
    }
    n = patch.withUnsafeBytes { pwrite(fd, $0.baseAddress, patch.count, off_t(patchAt)) }
    guard n == patch.count else { throw fail("the 8-byte patch wrote \(n): \(errnoName(errno))") }
    guard fsync(fd) == 0 else { throw fail("fsync after the patch failed: \(errnoName(errno))") }
    guard ftruncate(fd, off_t(newSize)) == 0 else { throw fail("ftruncate failed: \(errnoName(errno))") }
    var back = Data(count: patch.count)
    n = back.withUnsafeMutableBytes { pread(fd, $0.baseAddress, patch.count, off_t(patchAt)) }
    guard n == patch.count, back == patch else { throw fail("reading the patch back while the file is open gave \(n) bytes \(back.map { String(format: "%02x", $0) }.joined()), want \(patch.map { String(format: "%02x", $0) }.joined())") }
    var st = stat()
    guard fstat(fd, &st) == 0, Int(st.st_size) == newSize else { throw fail("fstat after truncate says \(st.st_size), want \(newSize)") }
    var want = original + block
    want.replaceSubrange(patchAt..<patchAt + patch.count, with: patch)
    return want.prefix(newSize)
}

func inPlaceTests() {
    let g = "in-place"
    guard env.remoteC != nil, env.backingC != nil else {
        test(g, "streaming-sftp-remote") { throw Skip(why: "the harness did not start the SFTP streaming remote (ES_FSKIT_REMOTE_C unset)") }
        return
    }

    test(g, "mkdir-on-the-streaming-remote") {
        guard mkdir(env.dirC, 0o755) == 0 else { throw fail("mkdir failed: \(errnoName(errno))") }
        guard waitForBacking(env.backingDirC) else { throw fail("the directory never appeared on the backing store") }
        return "run directory created on the streaming remote"
    }

    // The baseline on this remote: a new file streams to the remote and close means it is there.
    let original = Data((0..<(1 << 20)).map { UInt8($0 % 251) })
    test(g, "new-file-streams-whole", timeout: 60) {
        let (r, e) = try writeAndClose(env.c("film.bin"), original)
        guard r == 0 else { throw fail("close failed: \(errnoName(e))") }
        guard waitForBacking("\(env.backingDirC)/film.bin", timeout: 30, predicate: { backingBytes($0) == original }) else {
            throw fail("the new file is not on the backing store after close")
        }
        return "1 MiB streamed to the SFTP backend"
    }

    // THE test: Lathe's moov patch on a streaming SFTP remote, checked on disk.
    test(g, "lathe-moov-patch-in-place", timeout: 90) {
        let block = Data(repeating: 0x4d, count: 256 << 10)
        let patch = Data([0, 0, 0, 8, 0x66, 0x72, 0x65, 0x65]) // "free"
        let patchAt = 512 << 10
        let newSize = original.count + block.count - (56 << 10)
        let t0 = Date()
        let want = try latheSequence(env.c("film.bin"), original: original, block: block, patch: patch, patchAt: patchAt, newSize: newSize)
        let took = Date().timeIntervalSince(t0)
        var st = stat()
        guard stat(env.c("film.bin"), &st) == 0, Int(st.st_size) == newSize else {
            throw fail("after close the volume reports \(st.st_size) bytes, want \(newSize)")
        }
        guard waitForBacking("\(env.backingDirC)/film.bin", timeout: 40, predicate: { backingBytes($0) == want }) else {
            let got = backingBytes("\(env.backingDirC)/film.bin")
            throw fail("the backing store does not hold the original with the block appended, the patch applied and the tail cut: "
                     + "\(got?.count ?? -1) bytes, want \(want.count)")
        }
        return String(format: "append 256 KiB + fsync + 8-byte patch + fsync + truncate + read back in %.2fs; confirmed on the backing store", took)
    }

    // A second edit after the first closed, and a truncate with nothing open.
    test(g, "edit-again-and-truncate-without-a-handle", timeout: 60) {
        let p = env.c("film.bin")
        let fd = open(p, O_WRONLY)
        guard fd >= 0 else { throw fail("second open(O_WRONLY) failed: \(errnoName(errno))") }
        let head = Data("again".utf8)
        let n = head.withUnsafeBytes { pwrite(fd, $0.baseAddress, head.count, 0) }
        close(fd)
        guard n == head.count else { throw fail("second edit wrote \(n)") }
        guard truncate(p, 100) == 0 else { throw fail("truncate(2) with no handle open failed: \(errnoName(errno))") }
        guard waitForBacking("\(env.backingDirC)/film.bin", timeout: 40, predicate: {
            guard let d = backingBytes($0) else { return false }
            return d.count == 100 && d.prefix(5) == head
        }) else { throw fail("the backing store does not show the second edit and the truncate") }
        return "second edit and a handle-less truncate confirmed on the backing store"
    }

    // Sami's copy-beside fallback, which failed EIO on the first build with range
    // writes (FSKIT.md §30.9): a NEW file written sequentially onto the streaming
    // remote, with the two things a copier does that must not switch it off the
    // stream -- a second open for writing mid-copy, and a truncate to the final
    // size before the data -- then renamed over the existing film.
    test(g, "sequential-copy-then-rename-over-existing", timeout: 120) {
        let film = env.c("film.bin")
        let sibling = env.c(".film.bin.sami-tags")
        let payload = Data((0..<(4 << 20)).map { UInt8(($0 / 7) % 253) })
        let fd = open(sibling, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard fd >= 0 else { throw fail("create failed: \(errnoName(errno))") }
        // Preallocate, as copyfile may: refused (EPERM) or honoured, but never a failed copy.
        var notes: [String] = []
        if ftruncate(fd, off_t(payload.count)) == -1 { notes.append("ftruncate-first \(errnoName(errno))") } else { notes.append("ftruncate-first ok") }
        let chunk = 1 << 20
        var off = 0
        while off < payload.count {
            let n = payload.withUnsafeBytes { pwrite(fd, $0.baseAddress! + off, chunk, off_t(off)) }
            guard n == chunk else { close(fd); throw fail("sequential write at \(off) wrote \(n): \(errnoName(errno))") }
            off += n
            if off == 2 * chunk {
                // The second open for writing mid-copy.
                let fd2 = open(sibling, O_WRONLY)
                if fd2 >= 0 { close(fd2); notes.append("second open ok") } else { notes.append("second open \(errnoName(errno))") }
            }
        }
        guard close(fd) == 0 else { throw fail("close failed: \(errnoName(errno))") }
        guard waitForBacking("\(env.backingDirC)/.film.bin.sami-tags", timeout: 40, predicate: { backingBytes($0) == payload }) else {
            throw fail("the sequential copy is not on the backing store after close")
        }
        guard rename(sibling, film) == 0 else { throw fail("rename over the existing film failed: \(errnoName(errno))") }
        guard waitForBacking("\(env.backingDirC)/film.bin", timeout: 40, predicate: { backingBytes($0) == payload }) else {
            throw fail("after the rename the film on the backing store is not the copy")
        }
        return notes.joined(separator: ", ") + "; 4 MiB streamed and renamed over the film, confirmed on the backing store"
    }

    // The same sequence on a cached WebDAV remote still works the way it always did (through the cache).
    test(g, "lathe-sequence-on-a-cached-remote", timeout: 90) {
        let p = env.a("cached-film.bin")
        let (r, e) = try writeAndClose(p, original)
        guard r == 0 else { throw fail("close failed: \(errnoName(e))") }
        let block = Data(repeating: 0x4d, count: 64 << 10)
        let patch = Data([0, 0, 0, 8, 0x66, 0x72, 0x65, 0x65])
        let newSize = original.count + block.count - (8 << 10)
        let want = try latheSequence(p, original: original, block: block, patch: patch, patchAt: 512 << 10, newSize: newSize)
        guard waitForBacking("\(env.backingDirA)/cached-film.bin", timeout: 40, predicate: { backingBytes($0) == want }) else {
            throw fail("the cached remote's backing store does not hold the edited file")
        }
        return "cached remote unaffected: the edit lands through the cache"
    }
}

func cleanupTests() {
    let g = "cleanup"

    test(g, "remove-run-tree-A", timeout: 120) {
        try FileManager.default.removeItem(atPath: env.dirA)
        guard waitForBacking(env.backingDirA, timeout: 60,
                             predicate: { !FileManager.default.fileExists(atPath: $0) }) else {
            throw fail("the per-run directory is still on remote A's backing store after removal")
        }
        return "per-run tree removed from remote A and its backing store"
    }

    test(g, "remove-run-tree-B", timeout: 120) {
        try FileManager.default.removeItem(atPath: env.dirB)
        guard waitForBacking(env.backingDirB, timeout: 60,
                             predicate: { !FileManager.default.fileExists(atPath: $0) }) else {
            throw fail("the per-run directory is still on remote B's backing store after removal")
        }
        return "per-run tree removed from remote B and its backing store"
    }
}

// MARK: - Main

FileHandle.standardError.write("""
FSKit volume operation suite
  mount    \(env.mountRoot)
  remotes  \(env.remoteA) (backing \(env.backingA))
           \(env.remoteB) (backing \(env.backingB))
  run id   \(env.runID)

""".data(using: .utf8)!)

// Optional 7th argument: run ONE group and stop.
//
// All 52 tests used to share a single mount, which meant any test could poison
// every test after it. That is not hypothetical — one stalled `remove` produced
// 29 consecutive 10s timeouts and made remote B fail because of remote A, and a
// single wedge routinely skipped 21 tests including all of `multi-remote` and
// `xattr`, the two groups that verify a write cannot land in the wrong remote.
//
// A suite whose results depend on execution history cannot gate a release. With
// this, the harness runs each group against a FRESH mount, so a group's result
// is a measurement rather than a consequence of what ran before it — and a wedge
// costs one group instead of the rest of the run.
let onlyGroup: String? = args.count >= 8 ? args[7] : nil

let allGroups: [(name: String, run: () -> Void)] = [
    ("core", coreTests),
    ("dirs", directoryTests),
    ("file-io", fileIOTests),
    ("attrs", attributeTests),
    ("app-semantics", applicationSemanticsTests),
    ("xattr", xattrTests),
    ("multi-remote", multiRemoteTests),
    ("uploads", uploadTests),
    ("in-place", inPlaceTests),
    ("cleanup", cleanupTests),
]

for group in allGroups where onlyGroup == nil || onlyGroup == group.name {
    group.run()
}

let passed = Run.results.filter { $0.status == .pass }.count
let failed = Run.results.filter { $0.status == .fail }.count
let timedOut = Run.results.filter { $0.status == .timeout }.count
let skipped = Run.results.filter { $0.status == .skip }.count

struct Document: Codable {
    let passed: Int, failed: Int, timedOut: Int, skipped: Int
    let wedged: Bool
    let wedgedBy: String
    let results: [TestResult]
}

let doc = Document(passed: passed, failed: failed, timedOut: timedOut, skipped: skipped,
                   wedged: Run.volumeWedged, wedgedBy: Run.wedgedBy, results: Run.results)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
FileHandle.standardOutput.write(try! encoder.encode(doc))

FileHandle.standardError.write("""

\(passed) passed, \(failed) failed, \(timedOut) timed out, \(skipped) skipped

""".data(using: .utf8)!)

// exit() rather than falling off the end: if an operation timed out, its thread
// is still parked in an uninterruptible kernel call and can never be joined.
// Waiting for it is the hang we exist to contain.
exit((failed + timedOut) == 0 ? 0 : 1)
