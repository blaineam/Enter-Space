//
//  TVStreamDiagnosticsLog.swift
//  EnterSpaceTV
//
//  While the Theater player's stream info readout is on, the streaming
//  engine's event log (every request, window and fetch, with timing) and the
//  player's buffer every half second go to Library/Caches/
//  stream-diagnostics.log. With a development build it can be copied off the
//  Apple TV (`devicectl device copy from --domain-type appDataContainer`) to
//  see why playback paused. Off with the readout; kept under 8 MB.
//

import Foundation
import MediaStream

enum TVStreamDiagnosticsLog {
    static let fileURL: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("stream-diagnostics.log")

    private static let queue = DispatchQueue(label: "com.enterspace.stream-diagnostics", qos: .utility)
    private static let maxBytes: UInt64 = 8 << 20
    private static let started = Date()

    static func setEnabled(_ enabled: Bool) {
        if enabled {
            RCStreamDiagnostics.handler = { line in append(line) }
            append("--- stream diagnostics on \(Date())")
        } else {
            RCStreamDiagnostics.handler = nil
        }
    }

    static func append(_ line: String) {
        let stamped = String(format: "%.2f ", Date().timeIntervalSince(started)) + line + "\n"
        queue.async {
            guard let url = fileURL, let data = stamped.data(using: .utf8) else { return }
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            if let size = try? handle.seekToEnd(), size > maxBytes {
                try? handle.truncate(atOffset: 0)
            }
            try? handle.write(contentsOf: data)
        }
    }
}
