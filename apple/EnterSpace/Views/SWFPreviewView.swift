//
//  SWFPreviewView.swift
//  EnterSpace
//
//  Ruffle-powered SWF Flash preview.
//
//  Design:
//  - A persistent `.flash-previewer/` directory lives in app group Documents.
//  - Only Ruffle JS/WASM files + player.html live there (nothing else).
//  - To preview: PagePreview serves player.html and the SWF's folder at one
//    address, with the SWF's own address as a query param. Same origin, no
//    CORS, no file copying.
//

import SwiftUI
import zlib

// MARK: - SWF Preview Helper

enum SWFPreviewHelper {

    /// The persistent directory for the Ruffle player site.
    private static var siteDirectory: URL? {
        appGroupUrl?.appendingPathComponent(".flash-previewer")
    }

    /// File extensions that belong in the Ruffle distribution.
    private static let ruffleExtensions: Set<String> = ["js", "wasm", "map", "gz"]

    /// Bump this when the site layout changes to force a rebuild.
    private static let siteVersion = 4

    // MARK: - Public API

    /// Ensure the persistent Ruffle player site is set up.
    /// Called lazily on first SWF preview. Returns true if ready.
    static func ensureSetup() async -> Bool {
        guard let siteDir = siteDirectory else {
            print("[SWF] App group documents directory not available")
            return false
        }

        let fm = FileManager.default
        let versionFile = siteDir.appendingPathComponent(".version")
        let currentVersion = (try? String(contentsOf: versionFile, encoding: .utf8)).flatMap { Int($0) } ?? 0
        let alreadySetUp = currentVersion == siteVersion
            && fm.fileExists(atPath: siteDir.appendingPathComponent("ruffle.js").path)
            && fm.fileExists(atPath: siteDir.appendingPathComponent("player.html").path)

        if !alreadySetUp {
            do {
                // Clean slate — remove any stale contents
                if fm.fileExists(atPath: siteDir.path) {
                    try fm.removeItem(at: siteDir)
                }
                try fm.createDirectory(at: siteDir, withIntermediateDirectories: true)
            } catch {
                print("[SWF] Failed to create site directory: \(error)")
                return false
            }

            guard let ruffleDir = findRuffleBundle() else {
                print("[SWF] Ruffle bundle not found")
                return false
            }

            do {
                // Only copy Ruffle-related files (.js, .wasm, .map, .gz)
                // WASM files may be raw (.wasm) or gzipped (.wasm.gz).
                // Gzipped files are decompressed here on first use.
                let ruffleFiles = try fm.contentsOfDirectory(at: ruffleDir, includingPropertiesForKeys: nil)
                for file in ruffleFiles {
                    let ext = file.pathExtension.lowercased()
                    guard ruffleExtensions.contains(ext) else { continue }

                    if file.lastPathComponent.hasSuffix(".wasm.gz") {
                        // Decompress gzipped WASM → .wasm
                        let wasmName = String(file.lastPathComponent.dropLast(3)) // strip ".gz"
                        let dest = siteDir.appendingPathComponent(wasmName)
                        let compressed = try Data(contentsOf: file)
                        let decompressed = try decompressGzip(compressed)
                        try decompressed.write(to: dest)
                    } else {
                        let dest = siteDir.appendingPathComponent(file.lastPathComponent)
                        try fm.copyItem(at: file, to: dest)
                    }
                }
            } catch {
                print("[SWF] Failed to copy Ruffle files: \(error)")
                return false
            }

            // Write player.html
            do {
                try buildPlayerHTML().write(to: siteDir.appendingPathComponent("player.html"), atomically: true, encoding: .utf8)
            } catch {
                print("[SWF] Failed to write player.html: \(error)")
                return false
            }

            // Write version marker
            try? String(siteVersion).write(to: versionFile, atomically: true, encoding: .utf8)
        }

        return true
    }

    /// Build the HTTP URL for the Ruffle player that loads the SWF from its
    /// original rclone remote (no file copying needed — same-origin fetch).
    ///
    /// - Parameters:
    ///   - remote: The rclone remote name the SWF lives on.
    ///   - filePath: The file path within that remote (e.g. "games/foo.swf").
    /// - Returns: The full player URL, or nil on failure.
    static func playerURL(remote: String, filePath: String) async -> URL? {
        guard await ensureSetup() else { return nil }

        guard let siteDir = siteDirectory else { return nil }
        return await PagePreview.url(remote: remote, filePath: filePath, playerDirectory: siteDir)
    }

    // MARK: - Bundle Discovery

    private static func findRuffleBundle() -> URL? {
        let fm = FileManager.default

        // 1. Folder reference: Bundle.main/ruffle/
        if let dir = Bundle.main.url(forResource: "ruffle", withExtension: nil),
           fm.fileExists(atPath: dir.appendingPathComponent("ruffle.js").path) {
            return dir
        }

        // 2. Inside Resources directory
        if let resourceURL = Bundle.main.resourceURL {
            let candidate = resourceURL.appendingPathComponent("ruffle")
            if fm.fileExists(atPath: candidate.appendingPathComponent("ruffle.js").path) {
                return candidate
            }
        }

        // 3. ruffle.js flat in bundle — return the bundle resource URL itself,
        //    but only if ruffle.js actually exists there. The copy loop filters
        //    by extension so even if this is the broad Resources dir, only
        //    .js/.wasm/.map files will be copied.
        if Bundle.main.url(forResource: "ruffle", withExtension: "js") != nil,
           let resourceURL = Bundle.main.resourceURL {
            return resourceURL
        }

        return nil
    }

    // MARK: - HTML Template

    /// Player HTML reads the SWF URL from the `?swf=` query parameter.
    /// The SWF is fetched from the same preview address (same origin).
    private static func buildPlayerHTML() -> String {
        return """
        <!DOCTYPE html>
        <html>
        <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
            <meta name="color-scheme" content="light dark">
            <style>
                * { margin: 0; padding: 0; box-sizing: border-box; }
                html, body {
                    width: 100%; height: 100%;
                    overflow: hidden;
                    background: Canvas;
                }
                @media (prefers-color-scheme: dark) {
                    html, body { background-color: #1c1c1e; }
                }
                @media (prefers-color-scheme: light) {
                    html, body { background-color: #ffffff; }
                }
                #player-container {
                    width: 100%; height: 100%;
                    display: flex;
                    align-items: center;
                    justify-content: center;
                }
                ruffle-player, ruffle-embed, ruffle-object {
                    width: 100% !important; height: 100% !important;
                }
                #error {
                    color: #ff6b6b; font-family: -apple-system, system-ui, sans-serif;
                    font-size: 16px; text-align: center; padding: 40px;
                    display: none;
                }
            </style>
            <script>
                window.RufflePlayer = window.RufflePlayer || {};
                window.RufflePlayer.config = {
                    autoplay: "on",
                    letterbox: "on",
                    splashScreen: false,
                    openUrlMode: "deny",
                    polyfills: false
                };
            </script>
            <script src="ruffle.js"></script>
        </head>
        <body>
            <div id="player-container"></div>
            <div id="error"></div>
            <script>
                (function() {
                    var params = new URLSearchParams(window.location.search);
                    var swfURL = params.get('swf');
                    if (!swfURL) {
                        document.getElementById('error').style.display = 'block';
                        document.getElementById('error').textContent = 'No SWF file specified.';
                        return;
                    }

                    function initPlayer() {
                        try {
                            var ruffle = window.RufflePlayer.newest();
                            var player = ruffle.createPlayer();
                            document.getElementById('player-container').appendChild(player);
                            player.load(swfURL);
                            console.log('Ruffle player loading: ' + swfURL);
                        } catch(e) {
                            console.error('Failed to init Ruffle:', e);
                            document.getElementById('error').style.display = 'block';
                            document.getElementById('error').textContent = 'Failed to initialize Ruffle: ' + e.message;
                        }
                    }

                    if (window.RufflePlayer && window.RufflePlayer.newest) {
                        initPlayer();
                    } else {
                        window.addEventListener('load', initPlayer);
                    }
                })();
            </script>
        </body>
        </html>
        """
    }

    // MARK: - Gzip Decompression

    /// Decompress gzip data using the zlib stream API available in Foundation.
    private static func decompressGzip(_ data: Data) throws -> Data {
        // Use NSData's built-in decompression (available since iOS 13 / macOS 10.15)
        let nsData = data as NSData
        // zlib decompression via the compression framework
        return try (nsData as Data).decompressedData()
    }
}

// MARK: - Data Gzip Extension

private extension Data {
    /// Decompress gzip-encoded data using Apple's Compression framework.
    func decompressedData() throws -> Data {
        // Gzip header is 10 bytes minimum; find the start of the deflate stream
        guard self.count > 10, self[0] == 0x1f, self[1] == 0x8b else {
            throw NSError(domain: "SWFPreview", code: -1, userInfo: [NSLocalizedDescriptionKey: "Not a gzip file"])
        }

        // Skip the gzip header to get to the raw deflate stream
        var headerSize = 10
        let flags = self[3]
        if flags & 0x04 != 0 { // FEXTRA
            guard self.count > headerSize + 2 else { throw gzipError() }
            let extraLen = Int(self[headerSize]) | (Int(self[headerSize + 1]) << 8)
            headerSize += 2 + extraLen
        }
        if flags & 0x08 != 0 { // FNAME
            while headerSize < self.count && self[headerSize] != 0 { headerSize += 1 }
            headerSize += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while headerSize < self.count && self[headerSize] != 0 { headerSize += 1 }
            headerSize += 1
        }
        if flags & 0x02 != 0 { headerSize += 2 } // FHCRC

        // The last 4 bytes of gzip contain the uncompressed size (mod 2^32)
        guard self.count >= headerSize + 8 else { throw gzipError() }
        let isize = UInt32(self[self.count - 4])
            | (UInt32(self[self.count - 3]) << 8)
            | (UInt32(self[self.count - 2]) << 16)
            | (UInt32(self[self.count - 1]) << 24)

        let deflateData = self.subdata(in: headerSize..<(self.count - 8))

        // Use zlib's inflate (raw deflate, wbits = -15)
        var stream = z_stream()
        stream.next_in = UnsafeMutablePointer<Bytef>(mutating: (deflateData as NSData).bytes.bindMemory(to: Bytef.self, capacity: deflateData.count))
        stream.avail_in = uInt(deflateData.count)

        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw gzipError()
        }
        defer { inflateEnd(&stream) }

        var output = Data(count: Int(isize == 0 ? 1024 * 1024 : isize))
        let result = output.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) -> Int32 in
            stream.next_out = buf.baseAddress?.assumingMemoryBound(to: Bytef.self)
            stream.avail_out = uInt(buf.count)
            return inflate(&stream, Z_FINISH)
        }

        guard result == Z_STREAM_END else { throw gzipError() }
        output.count = Int(stream.total_out)
        return output
    }

    private func gzipError() -> NSError {
        NSError(domain: "SWFPreview", code: -2, userInfo: [NSLocalizedDescriptionKey: "Gzip decompression failed"])
    }
}
