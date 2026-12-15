//
//  iRcloneApp.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/20/25.
//


import SwiftUI
#if canImport(WebKit)
import WebKit
#endif
import Combine
#if canImport(QuickLook)
import QuickLook
#endif
import Foundation
import UniformTypeIdentifiers
import MachO
import Network
#if canImport(FileProvider)
import FileProvider
#endif

#if os(iOS) || os(tvOS)
func getFreeRAM() -> UInt64? {
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics_data_t>.size / MemoryLayout<natural_t>.size)
    var stats = vm_statistics_data_t()
    
    let result = withUnsafeMutablePointer(to: &stats) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { reboundPointer in
            host_statistics(mach_host_self(), HOST_VM_INFO, reboundPointer, &size)
        }
    }
    
    guard result == KERN_SUCCESS else {
        print("Error getting memory info: \(result)")
        return nil
    }
    
    let pageSize = UInt64(vm_kernel_page_size)
    let freeMemory = UInt64(stats.free_count) * pageSize
    return freeMemory
}
#elseif os(macOS)
func getFreeRAM() -> UInt64? {
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<natural_t>.size)
    var stats = vm_statistics64_data_t()
    
    let result = withUnsafeMutablePointer(to: &stats) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { reboundPointer in
            host_statistics64(mach_host_self(), HOST_VM_INFO64, reboundPointer, &size)
        }
    }
    
    guard result == KERN_SUCCESS else {
        print("Error getting memory info: \(result)")
        return nil
    }
    
    let pageSize = UInt64(vm_kernel_page_size)
    let freeMemory = UInt64(stats.free_count) * pageSize
    return freeMemory
}
#endif

func getMinuteIntervalString(_ interval: Int? = nil) -> String {
    // The result is an ISO 8601 (Gregorian) timestamp, so the components must be Gregorian whatever
    // calendar the user's device is set to; only the time zone follows the device.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = Calendar.current.timeZone
    let date = Date()
    var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    
    guard let year = components.year,
          let month = components.month,
          let day = components.day,
          let hour = components.hour,
          var minute = components.minute else {
        return ""
    }
    
    if let localInterval = interval {
        guard localInterval > 0 else {
            return ""
        }
        minute = (minute / localInterval) * localInterval
        // Use a new DateComponents instance to avoid modifying the original
        var adjustedComponents = DateComponents()
        adjustedComponents.year = year
        adjustedComponents.month = month
        adjustedComponents.day = day
        adjustedComponents.hour = hour
        adjustedComponents.minute = minute
        adjustedComponents.second = 0
        components = adjustedComponents
    } else {
        components.second = 0 // Only reset seconds if no interval
    }
    
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = calendar
    formatter.timeZone = TimeZone(secondsFromGMT: 0) // UTC
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    
    guard let adjustedDate = calendar.date(from: components) else {
        return ""
    }
    
    return formatter.string(from: adjustedDate)
}

class FuzzyAnchorManager {
    private static let shared = FuzzyAnchorManager()

    private var currentAnchor: String = ""
    private var expirationDate: Date = Date()
    private let queue = DispatchQueue(label: "fuzzyAnchor", qos: .utility)

    private init() {
        generateNewAnchor()
    }

    static func getAnchor() -> String {
        return shared.queue.sync {
            let now = Date()

            // Check if current anchor has expired
            if now >= shared.expirationDate {
                shared.generateNewAnchor()
                print("⏰ Anchor expired, generating new value")
            }

            return shared.currentAnchor
        }
    }

    static func checkForForcedRefresh() -> Bool {
        return shared.queue.sync {
            if SharedData.shouldRefresh {
                // Clear the flag and trigger global refresh
                SharedData.shouldRefresh = false
                shared.generateNewAnchor()
                print("🔄 [FuzzyAnchor] Global refresh triggered")
                return true
            }
            return false
        }
    }

    private func generateNewAnchor() {
        // Generate random duration with weight toward shorter durations
        let duration = generateWeightedDuration()

        // Create a new random anchor string
        currentAnchor = "anchor_\(UUID().uuidString.prefix(8))_\(Int(Date().timeIntervalSince1970))"

        // Set new expiration time
        expirationDate = Date().addingTimeInterval(duration)

        let durationMinutes = Int(duration / 60)
        print("📦 Generated new fuzzy anchor: \(currentAnchor.suffix(12)) (expires in \(durationMinutes)m)")
    }

    private func generateWeightedDuration() -> TimeInterval {
        // Use exponential distribution weighted toward shorter durations
        // Range: 15 seconds to 5 minutes (15 to 300 seconds)
        let minDuration: Double = 15
        let maxDuration: Double = 300

        // Generate random value between 0 and 1
        let random = Double.random(in: 0...1)

        // Apply exponential weighting (higher values = shorter durations)
        let exponentialRandom = pow(random, 3.0) // Power of 3 heavily weights toward shorter durations

        // Map to our duration range (inverted so smaller exponentialRandom = longer duration)
        let duration = minDuration + (maxDuration - minDuration) * (1.0 - exponentialRandom)

        return duration
    }

    // Method to force immediate refresh (can be called from UI)
    static func forceRefresh() {
        shared.queue.sync {
            SharedData.shouldRefresh = true
        }
    }
}

/// Pre-configured ISO 8601 formatters for parseRcloneModTime.
/// Allocating an ISO8601DateFormatter is expensive (~0.3 ms), and rclone
/// listings parse modtimes in hot paths (sorting, pagination, the spotlight
/// crawl, gallery decode), so these are built once.
///
/// THREAD SAFETY (build-854 launch-crash fix): the previous comment claimed
/// `ISO8601DateFormatter` is "thread-safe as long as it is never mutated".
/// That is FALSE. `NSDateFormatter`/`NSISO8601DateFormatter` lazily build
/// internal ICU `udat`/`ucal` state on first parse and mutate it on
/// subsequent parses; calling `date(from:)` on the SAME instance from two
/// threads concurrently races that ICU state. The device crash log showed
/// exactly this: a watchdog hang spinning inside `udat_parseCalendar` →
/// `res_getTableItemByKey` → `_platform_strcmp` (corrupted ICU resource
/// table) reached from a pagination `_insertionSort` comparator while the
/// gallery/spotlight crawl were parsing modtimes on other queues. The fast
/// manual parser below avoids Foundation formatters entirely for the common
/// shapes; the Foundation fallbacks are serialized behind a lock so a shared
/// instance is never touched from two threads at once.
private let rcloneModTimeFormatterLock = NSLock()

private let rcloneModTimeFormatters: [ISO8601DateFormatter] = {
    let formatOptions: [ISO8601DateFormatter.Options] = [
        [.withInternetDateTime, .withFractionalSeconds, .withTimeZone], // e.g., "2025-05-27T22:41:34.911854000-07:00"
        [.withInternetDateTime, .withTimeZone],                         // e.g., "2023-08-22T05:22:21Z" or "2023-08-22T05:22:21-00:00"
        [.withInternetDateTime, .withFractionalSeconds],                // e.g., "2023-08-22T05:22:21.123Z"
        [.withInternetDateTime]                                         // Fallback for basic ISO 8601
    ]
    return formatOptions.map { options in
        let f = ISO8601DateFormatter()
        f.formatOptions = options
        return f
    }
}()

/// Lazily-built explicit DateFormatters for colon-delimited TZ offsets,
/// also guarded by `rcloneModTimeFormatterLock` (same data-race hazard).
private let rcloneModTimeFallbackFormatters: [DateFormatter] = {
    ["yyyy-MM-dd'T'HH:mm:ssXXXXX",
     "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
     "yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX"].map { fmt in
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = fmt
        return df
    }
}()

extension String {
    /// Fast, allocation-free, fully thread-safe ISO-8601 / RFC-3339 parser
    /// for the rclone modtime shapes (`yyyy-MM-ddTHH:mm:ss[.fff…][Z|±HH:MM]`).
    /// Pure arithmetic on UTF-8 bytes — no Foundation formatter, no ICU, no
    /// shared mutable state — so it can run concurrently from any queue.
    /// Returns nil for shapes it doesn't recognize; the caller then falls
    /// back to the (locked) Foundation formatters.
    private func fastParseRcloneModTime() -> Date? {
        let b = Array(self.utf8)
        // Minimum "yyyy-MM-ddTHH:mm:ss" = 19 bytes.
        guard b.count >= 19 else { return nil }
        func digit(_ i: Int) -> Int? {
            let c = b[i]; return (c >= 48 && c <= 57) ? Int(c - 48) : nil
        }
        func num(_ start: Int, _ len: Int) -> Int? {
            var v = 0
            for i in start..<(start + len) { guard let d = digit(i) else { return nil }; v = v * 10 + d }
            return v
        }
        guard b[4] == 45, b[7] == 45, b[10] == 84 || b[10] == 116,  // '-' '-' 'T'/'t'
              b[13] == 58, b[16] == 58 else { return nil }           // ':' ':'
        guard let year = num(0, 4), let month = num(5, 2), let day = num(8, 2),
              let hour = num(11, 2), let minute = num(14, 2), let second = num(17, 2) else { return nil }

        var idx = 19
        var nanos = 0
        if idx < b.count, b[idx] == 46 { // '.'
            idx += 1
            var scale = 100_000_000
            while idx < b.count, let d = digit(idx) {
                if scale > 0 { nanos += d * scale; scale /= 10 }
                idx += 1
            }
        }
        // Timezone: 'Z'/'z' or ±HH:MM / ±HHMM, else assume UTC.
        var tzOffset = 0
        if idx < b.count {
            let c = b[idx]
            if c == 90 || c == 122 { // 'Z'/'z'
                idx += 1
            } else if c == 43 || c == 45 { // '+'/'-'
                let sign = (c == 45) ? -1 : 1
                idx += 1
                guard let oh = num(idx, 2) else { return nil }
                idx += 2
                if idx < b.count, b[idx] == 58 { idx += 1 } // optional ':'
                let om = (idx + 2 <= b.count) ? (num(idx, 2) ?? 0) : 0
                tzOffset = sign * (oh * 3600 + om * 60)
            }
        }
        // Validate ranges (reject garbage that happens to be digits).
        guard month >= 1, month <= 12, day >= 1, day <= 31,
              hour <= 23, minute <= 59, second <= 60 else { return nil }

        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = hour; comps.minute = minute; comps.second = second
        comps.nanosecond = nanos
        comps.timeZone = TimeZone(identifier: "UTC")
        // `Calendar(identifier:)` is a value type — building a fresh one here
        // is cheap and avoids any shared mutable state.
        var cal = Calendar(identifier: .iso8601)
        cal.timeZone = TimeZone(identifier: "UTC")!
        guard let base = cal.date(from: comps) else { return nil }
        return base.addingTimeInterval(TimeInterval(-tzOffset))
    }

    func parseRcloneModTime() -> Date? {
        // Handle empty or invalid strings
        guard !self.isEmpty else { return nil }

        // Fast lock-free path for the overwhelmingly common rclone shapes.
        if let date = fastParseRcloneModTime() { return date }

        // Foundation fallbacks for anything exotic — serialized so the
        // shared formatter instances are never raced (the launch-crash fix).
        rcloneModTimeFormatterLock.lock()
        defer { rcloneModTimeFormatterLock.unlock() }

        for formatter in rcloneModTimeFormatters {
            if let date = formatter.date(from: self) {
                return date
            }
        }
        for df in rcloneModTimeFallbackFormatters {
            if let date = df.date(from: self) {
                return date
            }
        }

        // Log invalid date strings for debugging (but don't crash)
        print("Warning: Invalid modTime format: '\(self)'")
        return nil
    }

    var remote: String? {
        let rem = String(self.split(separator: "/").first ?? "")
        if !SharedData.enabledRemotes.contains(rem) {
            return nil
        }
        return rem
    }
    
    var path: String {
        var pat = String(self.split(separator: "/").dropFirst().joined(separator: "/"))
        if pat.isEmpty {
            pat = "/"
        }
        return pat
    }

    func isValidIPAddress() -> Bool {
        if contains(":") { return IPv6Address(self) != nil }
        // Strict dotted-quad only: IPv4Address(_:) also accepts the legacy
        // shorthand forms ("192.168.1" == 192.168.0.1), which is wrong for
        // validating user-entered hosts.
        let octets = split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({
            !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) && Int($0).map { $0 <= 255 } == true
        }) else { return false }
        return IPv4Address(self) != nil
    }
}

extension Date {
    func toRcloneModTimeString() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds, .withTimeZone]
        return formatter.string(from: self)
    }
}

extension URL {
    func fileSize() -> Double {
        var fileSize: Double = 0.0
        var fileSizeValue = 0.0
        try? fileSizeValue = (self.resourceValues(forKeys: [URLResourceKey.fileSizeKey]).allValues.first?.value as! Double?)!
        if fileSizeValue > 0.0 {
            fileSize = (Double(fileSizeValue) / (1024 * 1024))
        }
        return fileSize
    }
    
    func isReachable(timeout: TimeInterval = 5.0) async -> Bool {
        // Cleartext is permitted by ATS (see Info.plist) and refused HERE for
        // anything outside Tailscale. Unreachable is the honest answer for a
        // host this app will not speak to in the clear: reporting it as up
        // would promise a connection that every later request declines to make.
        // OFF THE MAIN THREAD, ALWAYS.
        //
        // `refusalReason` resolves the host, and `getaddrinfo` is synchronous
        // and can take seconds on a slow or unreachable name. `isReachable` is
        // a plain async function, so it runs on ITS CALLER'S executor — and
        // several callers are main-actor isolated, which put a blocking DNS
        // lookup on the main thread. That is a beachball, and it was mine.
        let refusal = await Task.detached(priority: .utility) {
            TailscaleEndpoint.refusalReason(for: self)
        }.value
        if let refusal {
            print("[ATS] \(refusal)")
            return false
        }
        do {
            var request = URLRequest(url: self, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "HEAD"
            request.timeoutInterval = timeout
            // Add authentication for local rclone server
            let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            if String(data: data, encoding: .utf8) != nil {
                //print("Response Data: \(stringOutput)")
            } else {
                print("Failed to convert data to string")
            }
            if let httpResponse = response as? HTTPURLResponse {
                //print("HTTP Status Code: \(httpResponse.statusCode)")
                return (200...399).contains(httpResponse.statusCode)
            }
            return false
        } catch {
            print("Error: \(error.localizedDescription)")
            return false
        }
    }
    
    nonisolated func isWritableFolder() -> Bool {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory) {
            return fileManager.isWritableFile(atPath: path)
        }
        if isDirectory.boolValue || pathExtension.isEmpty {
            do {
                try fileManager.createDirectory(at: self, withIntermediateDirectories: true, attributes: nil)
                return fileManager.isWritableFile(atPath: path)
            } catch {
                return false
            }
        }
        return false
    }
    
    func streamData(to destinationFileURL: URL) async throws {
        guard destinationFileURL.isFileURL else {
            throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: "Destination URL must be a file URL"])
        }
        let session = URLSession(configuration: .default, delegate: SelfSignedCertificateTrustDelegate(), delegateQueue: nil)
        var request = URLRequest(url: self)
        // Add authentication for local rclone server
        let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
        if let loginData = loginString.data(using: .utf8) {
            let base64LoginString = loginData.base64EncodedString()
            request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
        }
        let (sourceBytes, sourceResponse) = try await session.bytes(for: request)
        guard let sourceHTTPResponse = sourceResponse as? HTTPURLResponse,
              (200...299).contains(sourceHTTPResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let fileManager = FileManager.default
        let destinationPath = destinationFileURL.path
        let directory = destinationFileURL.deletingLastPathComponent().path
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        if !fileManager.fileExists(atPath: destinationPath) {
            fileManager.createFile(atPath: destinationPath, contents: nil)
        }
        guard let fileHandle = try? FileHandle(forWritingTo: destinationFileURL) else {
            throw URLError(.cannotOpenFile)
        }
        defer { fileHandle.closeFile() }
        var buffer = [UInt8]()
        buffer.reserveCapacity(8192)
        for try await byte in sourceBytes {
            buffer.append(byte)

            if buffer.count >= 8192 {
                let data = Data(buffer)
                fileHandle.write( data)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty {
            let data = Data(buffer)
            fileHandle.write(data)
        }
        print("Successfully streamed data from \(self) to \(destinationFileURL)")
    }

    
    var fileType: fileTypes {
        // Special case for rclone config files and backups
        if self.lastPathComponent.hasPrefix("rclone.conf") {
            return .document
        }

        if let utType = UTType(filenameExtension: self.pathExtension) {
            if utType.conforms(to: .directory) { return .directory }
            if utType.conforms(to: .movie) { return .video }
            if utType.conforms(to: .image) { return .image }
            if utType.conforms(to: .audio) { return .audio }
            if utType.conforms(to: .text) || utType.conforms(to: .pdf) || ["conf", "key", "cert"].contains(self.pathExtension) { return .document }
        }
        guard let typeID = try? resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier else { return .unknown }
        if UTType(typeID)?.conforms(to: .directory) ?? false { return .directory }
        if UTType(typeID)?.conforms(to: .movie) ?? false { return .video }
        if UTType(typeID)?.conforms(to: .image) ?? false { return .image }
        if UTType(typeID)?.conforms(to: .audio) ?? false { return .audio }
        if UTType(typeID)?.conforms(to: .text) ?? false { return .document }
        return .unknown
    }
    
    func streamData(to destinationFileURL: URL, progress: Progress) async throws {
        guard destinationFileURL.isFileURL else {
            throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: "Destination URL must be a file URL"])
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: SelfSignedCertificateTrustDelegate(), delegateQueue: nil)
        var request = URLRequest(url: self)
        // Add authentication for local rclone server
        let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
        if let loginData = loginString.data(using: .utf8) {
            let base64LoginString = loginData.base64EncodedString()
            request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")
        progress.kind = .file
        progress.fileOperationKind = .downloading
        for try await status in try await session.download(for: request) {
          switch status {
            case .downloading(let percent):
              progress.totalUnitCount = 100;
              progress.completedUnitCount = Int64(100.0 * percent);
            case let .finished(tempURL, response):
                guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                if let contentLength = httpResponse.value(forHTTPHeaderField: "Content-Length"), let totalBytes = Int64(contentLength) {
                    progress.totalUnitCount = totalBytes
                    progress.completedUnitCount = totalBytes
                }
                let fileManager = FileManager.default
                let directory = destinationFileURL.deletingLastPathComponent().path
                try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
                let attributes = try fileManager.attributesOfFileSystem(forPath: directory)
                #if canImport(FileProvider)
                if let freeSpace = attributes[.systemFreeSize] as? Int64,
                   let totalBytes = Int64(httpResponse.value(forHTTPHeaderField: "Content-Length") ?? "0"),
                   freeSpace < totalBytes {
                    throw NSFileProviderError(.insufficientQuota)
                }
                #endif
                try fileManager.moveItem(at: tempURL, to: destinationFileURL)
                print("Successfully downloaded data from \(self) to \(destinationFileURL)")
          }
        }
    }
    
    // Optimized streaming for images with better memory management
    func streamImageData(to destinationFileURL: URL, progress: Progress) async throws {
        guard destinationFileURL.isFileURL else {
            throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: "Destination URL must be a file URL"])
        }
        
        // Optimized configuration for images
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30  // Shorter timeout for images
        config.timeoutIntervalForResource = 300 // 5 minutes max for images
        config.waitsForConnectivity = true
        config.networkServiceType = .responsiveData // Prioritize responsiveness
        
        let session = URLSession(configuration: config, delegate: SelfSignedCertificateTrustDelegate(), delegateQueue: nil)
        var request = URLRequest(url: self)
        // Add authentication for local rclone server
        let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
        if let loginData = loginString.data(using: .utf8) {
            let base64LoginString = loginData.base64EncodedString()
            request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
        }

        progress.kind = .file
        progress.fileOperationKind = .downloading
        progress.localizedDescription = "Loading image..."

        // Use streaming bytes for better memory efficiency with images
        let (bytes, response) = try await session.bytes(for: request)
        
        guard let httpResponse = response as? HTTPURLResponse, 
              (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }
        
        let expectedSize = httpResponse.expectedContentLength
        if expectedSize > 0 {
            progress.totalUnitCount = expectedSize
        }
        
        // Create directory if needed
        let fileManager = FileManager.default
        let directory = destinationFileURL.deletingLastPathComponent().path
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        
        // Check available space
        #if canImport(FileProvider)
        let attributes = try fileManager.attributesOfFileSystem(forPath: directory)
        if let freeSpace = attributes[.systemFreeSize] as? Int64,
           expectedSize > 0 && freeSpace < expectedSize {
            throw NSFileProviderError(.insufficientQuota)
        }
        #endif

        // Stream to file with efficient buffering for images
        let bufferSize = 32 * 1024 // 32KB buffer for images
        var buffer = Data()
        buffer.reserveCapacity(bufferSize)
        
        if !fileManager.createFile(atPath: destinationFileURL.path, contents: nil) {
            throw URLError(.cannotCreateFile)
        }
        
        let fileHandle = try FileHandle(forWritingTo: destinationFileURL)
        defer { fileHandle.closeFile() }
        
        var totalBytesWritten: Int64 = 0
        
        for try await byte in bytes {
            buffer.append(byte)
            
            if buffer.count >= bufferSize {
                fileHandle.write(buffer)
                totalBytesWritten += Int64(buffer.count)
                
                // Update progress more frequently for images
                if expectedSize > 0 {
                    progress.completedUnitCount = totalBytesWritten
                } else {
                    progress.completedUnitCount = Int64(Double(totalBytesWritten) / 1024.0) // Show KB
                }
                
                buffer.removeAll(keepingCapacity: true)
            }
        }
        
        // Write remaining buffer
        if !buffer.isEmpty {
            fileHandle.write(buffer)
            totalBytesWritten += Int64(buffer.count)
        }
        
        // Final progress update
        progress.completedUnitCount = expectedSize > 0 ? expectedSize : totalBytesWritten
        print("✅ Successfully streamed image: \(totalBytesWritten) bytes to \(destinationFileURL)")
    }
    
    // Memory-efficient chunked streaming for large files
    func streamLargeFileData(to destinationFileURL: URL, progress: Progress, chunkSize: Int = 1024 * 1024) async throws {
        guard destinationFileURL.isFileURL else {
            throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: "Destination URL must be a file URL"])
        }
        
        // Configuration optimized for large files
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7200 // 2 hours for large files
        config.waitsForConnectivity = true
        config.networkServiceType = .background // Optimize for throughput over latency
        
        let session = URLSession(configuration: config, delegate: SelfSignedCertificateTrustDelegate(), delegateQueue: nil)
        var request = URLRequest(url: self)
        // Add authentication for local rclone server
        let loginString = "\(defaultUser):\(Rclone.getInstance().sharedPassword)"
        if let loginData = loginString.data(using: .utf8) {
            let base64LoginString = loginData.base64EncodedString()
            request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
        }

        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("keep-alive", forHTTPHeaderField: "Connection")

        let (bytes, response) = try await session.bytes(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        progress.kind = .file
        
        let expectedSize = httpResponse.expectedContentLength
        if expectedSize > 0 {
            progress.totalUnitCount = expectedSize
        }
        
        // Create directory and check space
        let fileManager = FileManager.default
        let directory = destinationFileURL.deletingLastPathComponent().path
        try fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        
        #if canImport(FileProvider)
        let attributes = try fileManager.attributesOfFileSystem(forPath: directory)
        if let freeSpace = attributes[.systemFreeSize] as? Int64,
           expectedSize > 0 && freeSpace < expectedSize {
            throw NSFileProviderError(.insufficientQuota)
        }
        #endif

        // Create file and handle
        if !fileManager.createFile(atPath: destinationFileURL.path, contents: nil) {
            throw URLError(.cannotCreateFile)
        }
        
        let fileHandle = try FileHandle(forWritingTo: destinationFileURL)
        defer { fileHandle.closeFile() }
        
        // Use larger buffer for big files
        var buffer = Data()
        buffer.reserveCapacity(chunkSize)
        var totalBytesWritten: Int64 = 0
        var lastProgressUpdate = Date()
        
        for try await byte in bytes {
            buffer.append(byte)
            
            if buffer.count >= chunkSize {
                fileHandle.write(buffer)
                totalBytesWritten += Int64(buffer.count)
                
                // Update progress less frequently to avoid UI spam
                let now = Date()
                if now.timeIntervalSince(lastProgressUpdate) >= 0.1 { // Update every 100ms
                    progress.completedUnitCount = totalBytesWritten
                    lastProgressUpdate = now
                }
                
                buffer.removeAll(keepingCapacity: true)
            }
        }
        
        // Write remaining buffer
        if !buffer.isEmpty {
            fileHandle.write(buffer)
            totalBytesWritten += Int64(buffer.count)
        }
        
        progress.completedUnitCount = expectedSize > 0 ? expectedSize : totalBytesWritten
        print("✅ Successfully streamed large file: \(totalBytesWritten) bytes to \(destinationFileURL)")
    }
}
class ProgressObserver: NSObject, URLSessionTaskDelegate {
  var observation: NSKeyValueObservation? = nil
  let changeHandler: (Progress) -> Void
  init(changeHandler: @escaping (Progress) -> Void) {
    self.changeHandler = changeHandler
  }
  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    observation = task.progress.observe(\.fractionCompleted) { progress, change in
      self.changeHandler(progress)
    }
  }
}

extension URLSession {
  enum DownloadStatus {
    case downloading(Double)
    case finished(URL, URLResponse)
  }
  /// Download with progress, ON THIS SESSION.
  ///
  /// This is an extension on URLSession and it must use `self`. It previously
  /// called `URLSession.shared`, silently discarding the caller's session —
  /// and with it the `SelfSignedCertificateTrustDelegate` that is the ONLY
  /// thing that trusts the rclone RC server's pinned self-signed certificate.
  /// The task delegate passed here is `ProgressObserver`, which implements
  /// only `didCreateTask`, so no auth-challenge handler existed anywhere in
  /// the chain and every request to https://127.0.0.1:<rc-port> failed with
  ///
  ///     NSURLErrorDomain -1202 "The certificate for this server is invalid."
  ///
  /// `RemoteFiles.download` then mapped that (like every other error) onto
  /// `.noSuchItem`, so the user saw "The file doesn't exist" — which is why
  /// Quick Look was broken for every file type on every remote while
  /// drag-to-Finder and open-in-browser, which don't use this path, worked.
  ///
  /// `self.download(for:delegate:)` is the stock two-argument API, not this
  /// one-argument extension, so there is no recursion.
  func download(for request: URLRequest) async throws -> AsyncThrowingStream<DownloadStatus, Error> {
    AsyncThrowingStream { continuation in
      Task {
        do {
          let (url, response) = try await self.download(
            for: request,
            delegate: ProgressObserver { continuation.yield(.downloading($0.fractionCompleted)) }
          )
          continuation.yield(.finished(url, response))
          continuation.finish()
        }
        catch {
          continuation.finish(throwing: error)
        }
      }
    }
  }
}

// MARK: - Shared Text Input Styles

/// Constants for consistent text input styling across the app
public enum TextInputStyle {
    /// Standard corner radius for capsule-style text inputs
    public static let cornerRadius: CGFloat = 20
    /// Standard horizontal padding inside text inputs
    public static let horizontalPadding: CGFloat = 12
    /// Standard vertical padding inside text inputs
    public static let verticalPadding: CGFloat = 10
    /// Standard height for capsule text fields (matches circle button diameter)
    public static let height: CGFloat = 36
}

/// Capsule-style text field modifier for consistent styling across the app
public struct CapsuleTextFieldStyle: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, TextInputStyle.horizontalPadding)
            .padding(.vertical, TextInputStyle.verticalPadding)
            #if os(macOS)
            .background(Color(NSColor.textBackgroundColor).opacity(0.5))
            #elseif os(tvOS)
            .background(Color.secondary.opacity(0.2))
            #else
            .background(Color(UIColor.secondarySystemBackground))
            #endif
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
            )
    }
}

public extension View {
    /// Applies capsule-style text field appearance
    func capsuleTextFieldStyle() -> some View {
        modifier(CapsuleTextFieldStyle())
    }
}

/// Custom TextFieldStyle for capsule appearance
public struct CapsuleInputStyle: TextFieldStyle {
    public init() {}

    public func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .padding(.horizontal, TextInputStyle.horizontalPadding)
            .padding(.vertical, TextInputStyle.verticalPadding)
            #if os(macOS)
            .background(Color.primary.opacity(0.05))
            #elseif os(tvOS)
            .background(Color.secondary.opacity(0.2))
            #else
            .background(Color(UIColor.secondarySystemBackground))
            #endif
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
            )
    }
}

/// A TextField with capsule styling that properly shows placeholders on macOS
/// Use this instead of TextField + CapsuleInputStyle when you need placeholder support
public struct CapsuleTextField: View {
    let placeholder: String
    @Binding var text: String
    var onSubmit: (() -> Void)? = nil

    public init(_ placeholder: String, text: Binding<String>, onSubmit: (() -> Void)? = nil) {
        self.placeholder = placeholder
        self._text = text
        self.onSubmit = onSubmit
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            // Placeholder shown when text is empty
            if text.isEmpty {
                Text(verbatim: NSLocalizedString(placeholder, tableName: "Localizable", bundle: .main, value: placeholder, comment: ""))
                    .foregroundColor(.secondary.opacity(0.6))
                    .padding(.horizontal, TextInputStyle.horizontalPadding)
            }

            // Actual text field
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .padding(.horizontal, TextInputStyle.horizontalPadding)
                .padding(.vertical, TextInputStyle.verticalPadding)
                .onSubmit {
                    onSubmit?()
                }
        }
        #if os(macOS)
        .background(Color.primary.opacity(0.05))
        #elseif os(tvOS)
        .background(Color.secondary.opacity(0.2))
        #else
        .background(Color(UIColor.secondarySystemBackground))
        #endif
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
        )
    }
}

// MARK: - Shared Button Styles

/// Constants for consistent button styling across the app
public enum ButtonStyleConstants {
    /// Standard size for circle icon buttons (matches capsule text field height)
    public static let circleButtonSize: CGFloat = TextInputStyle.height
    /// Standard horizontal padding for capsule buttons
    public static let capsuleHorizontalPadding: CGFloat = 12
    /// Standard vertical padding for capsule buttons
    public static let capsuleVerticalPadding: CGFloat = 8
}

/// Modifier for circle icon buttons with glass effect
public struct GlassCircleButtonStyle: ViewModifier {
    public var interactive: Bool

    public init(interactive: Bool = false) {
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        content
            .font(.body)
            .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
            .contentShape(Circle())
            .foregroundColor(.white)
            .buttonStyle(.plain)
            #if os(tvOS)
            .background(Color.secondary.opacity(0.3))
            .clipShape(Circle())
            #else
            .glassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
            #endif
    }
}

/// Modifier for capsule buttons with glass effect
public struct GlassCapsuleButtonStyle: ViewModifier {
    public var interactive: Bool

    public init(interactive: Bool = false) {
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        content
            .padding(.horizontal, ButtonStyleConstants.capsuleHorizontalPadding)
            .padding(.vertical, ButtonStyleConstants.capsuleVerticalPadding)
            .contentShape(Capsule())
            .buttonStyle(.plain)
            #if os(tvOS)
            .background(Color.secondary.opacity(0.3))
            .clipShape(Capsule())
            #else
            .glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
            #endif
    }
}

/// A plain button style with proper hit area for the full frame on macOS
/// Use this instead of .buttonStyle(.plain) when you need the full button area to be clickable
public struct PlainButtonWithFullHitArea: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}

public extension View {
    /// Applies glass circle button styling - use on Button labels or Image views
    func glassCircleButton(interactive: Bool = false) -> some View {
        modifier(GlassCircleButtonStyle(interactive: interactive))
    }

    /// Applies glass capsule button styling - use on Button labels
    func glassCapsuleButton(interactive: Bool = false) -> some View {
        modifier(GlassCapsuleButtonStyle(interactive: interactive))
    }
}

// MARK: - Tailscale endpoints
//
// INLINED HERE, not given its own file, for the reason Rclone.swift states
// about RCCertificateBootstrap: Xcode's synchronized file groups only refresh
// when the project is reopened, so a new file in EnterSpaceShared compiles
// into the test target and NOT into the app's. A new source file that the app
// cannot see is worse than a long file.
//
//  Deciding whether a host is inside the user's Tailscale network, so that
//  plain HTTP to it can be permitted while cleartext everywhere else stays
//  refused.
//
//  WHY THIS EXISTS
//  ---------------
//  A Tailscale network is already authenticated and encrypted at the transport
//  layer: WireGuard between the two devices, with keys neither end shares. TLS on
//  top of that is not adding secrecy, and demanding it forces a self-hosted
//  server behind a `100.x` address to obtain a certificate for a name that
//  resolves to a private address — which public CAs will not issue and which
//  is the reason people give up and expose the service publicly instead.
//
//  So: cleartext is allowed to Tailscale addresses and to nothing else. The
//  narrowness is the point. This is not "allow HTTP", it is "recognise a
//  network that already provides what HTTPS would have provided".
//
//  WHAT COUNTS
//  -----------
//   • 100.64.0.0/10 — the CGNAT range Tailscale assigns to every node. This is
//     the same range carriers use for their own NAT, which is worth knowing:
//     an address in it is not PROOF of Tailscale, it is proof of a private
//     range that cannot be routed from the public internet. That is the
//     property being relied on.
//   • fd7a:115c:a1e0::/48 — Tailscale's IPv6 ULA prefix, which IS specific to
//     Tailscale.
//   • *.ts.net — MagicDNS names.
//
//  A public DNS name (the owner's `fort.wemiller.com`) is common and fully
//  supported: it is classified by what it RESOLVES to, not by its spelling, so
//  an A record pointing into `100.64/10` is recognised while the same name
//  pointing at a public address is not.
//


// `nonisolated`: the tvOS target compiles with default MainActor isolation
// (SWIFT_DEFAULT_ACTOR_ISOLATION), which would otherwise infer @MainActor onto
// these statics — they are pure, synchronous classification helpers called from
// nonisolated contexts, and stable Xcode (26.6) rejects that. Opt the whole
// namespace out of any default isolation.
nonisolated public enum TailscaleEndpoint {

    /// Hosts inside Tailscale's own DNS namespace.
    private static let magicDNSSuffix = ".ts.net"

    /// Tailscale's IPv6 ULA prefix, `fd7a:115c:a1e0::/48`.
    private static let ipv6Prefix: [UInt8] = [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]

    /// True for an address Tailscale would have assigned.
    ///
    /// Pure and synchronous: takes an address, never a name, and never touches
    /// the network. Name resolution is `resolvesIntoTailscale(host:)`.
    public static func isTailscaleAddress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        // STRICT DOTTED-QUAD. `IPv4Address(_:)` also accepts the legacy
        // shorthand forms, so "100.64" parses — as 100.0.0.64 — and a
        // half-typed address would have been classified as Tailscale and
        // granted a cleartext exception. Four real octets or nothing.
        let octets = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4,
           octets.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) }),
           let v4 = IPv4Address(trimmed) {
            // 100.64.0.0/10 — the first two octets run 100.64 … 100.127.
            let bytes = v4.rawValue
            return bytes.count == 4 && bytes[0] == 100 && (bytes[1] & 0b1100_0000) == 0b0100_0000
        }
        if octets.count > 1 { return false }
        if let v6 = IPv6Address(trimmed) {
            let bytes = Array(v6.rawValue)
            guard bytes.count == 16 else { return false }
            return Array(bytes.prefix(ipv6Prefix.count)) == ipv6Prefix
        }
        return false
    }

    /// True for a MagicDNS name, which needs no lookup to recognise.
    public static func isMagicDNSName(_ host: String) -> Bool {
        let lowered = host.lowercased()
        return lowered.hasSuffix(magicDNSSuffix) || lowered == "ts.net"
    }

    /// True when `host` is a Tailscale address, a MagicDNS name, or a name that
    /// RESOLVES to a Tailscale address.
    ///
    /// The resolution arm is what makes a public DNS record usable: the owner
    /// publishes `fort.wemiller.com` pointing at their `100.x` node, and this
    /// recognises it by where it leads rather than by what it is called.
    ///
    /// Every returned address must be inside Tailscale. A name that resolves to
    /// both a Tailscale address and a public one is NOT treated as Tailscale —
    /// which of the two a connection would reach is not something this can
    /// promise, and a cleartext exception must never rest on a coin flip.
    public static func resolvesIntoTailscale(host: String,
                                             resolver: (String) -> [String] = systemResolve) -> Bool {
        if isTailscaleAddress(host) || isMagicDNSName(host) { return true }
        let addresses = resolver(host)
        guard !addresses.isEmpty else { return false }
        return addresses.allSatisfy(isTailscaleAddress)
    }

    /// True when this URL may be fetched over cleartext HTTP.
    ///
    /// `https` is always fine and answers true without a lookup. Anything that
    /// is not `http` — a file URL, an rclone `sftp://` — is not this function's
    /// business and answers false.
    public static func allowsCleartext(_ url: URL,
                                       resolver: (String) -> [String] = systemResolve) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        guard scheme == "http", let host = url.host else { return false }
        // Loopback is already exempt from ATS and from this question.
        if host == "localhost" || host == "127.0.0.1" || host == "::1" { return true }
        return resolvesIntoTailscale(host: host, resolver: resolver)
    }

    /// The gate the app applies to its OWN outbound requests.
    ///
    /// `NSAllowsArbitraryLoads` is set in Info.plist, and on its own that would
    /// be a blanket weakening — exactly what the narrow policy exists to avoid.
    /// ATS cannot express this rule: its exceptions key on a name's spelling,
    /// and this one depends on where a name RESOLVES. So the plist stops being
    /// the gate and this becomes it.
    ///
    /// Returns nil when the request may proceed, and otherwise a sentence the
    /// caller can show — because "it didn't work" is the worst possible outcome
    /// for someone trying to reach their own server.
    public static func refusalReason(for url: URL,
                                     resolver: (String) -> [String] = systemResolve) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        if allowsCleartext(url, resolver: resolver) { return nil }
        let host = url.host ?? url.absoluteString
        return "‘\(host)’ was asked for over plain HTTP, and it is not inside your Tailscale "
            + "network. Enter Space allows unencrypted connections only to Tailscale addresses "
            + "(100.64.0.0/10, fd7a:115c:a1e0::/48, or a .ts.net name), where the tunnel already "
            + "provides the encryption TLS would have. Use https:// for this host, or point it at "
            + "its Tailscale address."
    }

    /// Resolve a name to its addresses, synchronously and briefly.
    ///
    /// Injected in tests so the classification above can be asserted without a
    /// network or a DNS server that might answer differently tomorrow.
    public static func systemResolve(_ host: String) -> [String] {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else { return [] }
        defer { freeaddrinfo(head) }

        var out: [String] = []
        var node: UnsafeMutablePointer<addrinfo>? = head
        while let current = node {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(current.pointee.ai_addr, socklen_t(current.pointee.ai_addrlen),
                           &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                // Strip any scope id ("fe80::1%en0") before classifying.
                out.append(text.components(separatedBy: "%").first ?? text)
            }
            node = current.pointee.ai_next
        }
        return out
    }
}
