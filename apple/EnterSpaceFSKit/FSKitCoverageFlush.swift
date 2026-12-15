//
//  FSKitCoverageFlush.swift
//  EnterSpaceFSKit (test variant only)
//
//  Line coverage from an EXTENSION process. XCTest collects coverage only from
//  its own host; this FSKit extension is launched by the system, so the QA
//  harness (Scripts/fskit-tests/run.mjs) builds the isolated test variant
//  with coverage instrumentation (Scripts/build-fskit-test-variant.sh with
//  ES_VARIANT_COVERAGE=1) and this file points the LLVM profile runtime at the
//  test App Group container and flushes every two seconds — the system kills
//  idle extensions with SIGKILL, so an at-exit write would never happen.
//
//  Zero cost otherwise: compiled only under ES_FSKIT_TEST, and a no-op unless
//  the build also defines ES_QA_COVERAGE (set by ES_VARIANT_COVERAGE=1).
//

#if ES_FSKIT_TEST
import Foundation

#if ES_QA_COVERAGE
// The profile runtime's entry points are HIDDEN symbols inside the instrumented
// image (dlsym cannot see them), so they are referenced directly — and only in
// a coverage build, where the runtime is linked in.
@_silgen_name("__llvm_profile_set_filename") func llvmProfileSetFilename(_ name: UnsafePointer<CChar>)
@_silgen_name("__llvm_profile_write_file") func llvmProfileWriteFile() -> Int32
#endif

enum FSKitCoverageFlush {
    #if ES_QA_COVERAGE
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?
    #endif

    static func start(appGroup: String) {
        #if ES_QA_COVERAGE
        guard timer == nil,
              let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
        else { return }
        let dir = group.appendingPathComponent("qa-coverage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // %p: one file per process — the system relaunches extensions freely.
        llvmProfileSetFilename(strdup(dir.appendingPathComponent("FSKit-%p.profraw").path)!)
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        source.schedule(deadline: .now() + 1, repeating: 2)
        source.setEventHandler { _ = llvmProfileWriteFile() }
        source.resume()
        timer = source
        #endif
    }
}
#endif
