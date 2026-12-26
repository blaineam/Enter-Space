//
//  CertificateGenerator.swift
//  Enter Space
//
//  Self-signed SSL certificate generation utility
//

import Foundation
import Security

class CertificateGenerator {

    enum CertificateError: Error {
        case keyGenerationFailed
        case certificateGenerationFailed
        case fileWriteFailed(String)
        case invalidParameters
    }

    /// Generate a self-signed SSL certificate and private key
    /// - Parameters:
    ///   - commonName: Common name for the certificate (e.g., "localhost" or device IP)
    ///   - validityDays: Number of days the certificate should be valid (default: 365)
    ///   - keySize: RSA key size in bits (default: 2048)
    /// - Returns: Tuple containing paths to the certificate and private key PEM files
    /// Sanitize a common name to only contain safe characters for use in OpenSSL configs.
    private static func sanitizeCommonName(_ input: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let sanitized = String(input.unicodeScalars.filter { allowed.contains($0) })
        return sanitized.isEmpty ? "localhost" : sanitized
    }

    static func generateSelfSignedCertificate(
        commonName: String = "localhost",
        validityDays: Int = 365,
        keySize: Int = 2048
    ) throws -> (certPath: String, keyPath: String) {

        #if os(tvOS)
        // The app's own Caches: the App Group container refuses new folders
        // on a real Apple TV.
        let certsDir = TVStorage.url(.certificates)
        #else
        // Get the app group directory for storing certificates, under
        // Library/Caches/Certificates.
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            throw CertificateError.fileWriteFailed("Could not access app group container")
        }

        let certsDir = appGroupUrl
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("Certificates", isDirectory: true)
        #endif

        // Create certificates directory if it doesn't exist (owner-only access).
        // Use try (not try?) so a real failure surfaces instead of silently
        // continuing into a non-existent directory.
        do {
            try FileManager.default.createDirectory(
                at: certsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw CertificateError.fileWriteFailed("Could not create certificate directory: \(error.localizedDescription)")
        }

        // Generate timestamp for unique filenames
        // Unique per generation, not just per second: two processes making a
        // pair in the same second used to write the same two files, and one's
        // certificate could end up beside the other's key.
        let timestamp = Int(Date().timeIntervalSince1970)
        let stamp = "\(timestamp)_\(UUID().uuidString.prefix(8))"
        let certPath = certsDir.appendingPathComponent("cert_\(stamp).pem").path
        let keyPath = certsDir.appendingPathComponent("key_\(stamp).pem").path

        // Use OpenSSL command-line tool to generate certificate
        // This is more reliable than trying to use Security framework which has limitations on iOS
        _ = try generateCertificateUsingOpenSSL(
            commonName: commonName,
            validityDays: validityDays,
            keySize: keySize,
            certPath: certPath,
            keyPath: keyPath
        )

        return (certPath: certPath, keyPath: keyPath)
    }

    /// Generate certificate using OpenSSL-compatible approach
    private static func generateCertificateUsingOpenSSL(
        commonName: String,
        validityDays: Int,
        keySize: Int,
        certPath: String,
        keyPath: String
    ) throws -> Bool {

        #if os(macOS)
        // Try multiple possible OpenSSL locations
        let possibleOpenSSLPaths = [
            "/usr/bin/openssl",           // System OpenSSL (older macOS)
            "/opt/homebrew/bin/openssl",  // Homebrew on Apple Silicon
            "/usr/local/bin/openssl"      // Homebrew on Intel
        ]

        var opensslPath: String?
        for path in possibleOpenSSLPaths {
            if FileManager.default.fileExists(atPath: path) {
                opensslPath = path
                break
            }
        }

        if let openssl = opensslPath {
            // Generate private key
            let keyGenProcess = Process()
            keyGenProcess.executableURL = URL(fileURLWithPath: openssl)
            keyGenProcess.arguments = [
                "genrsa",
                "-out", keyPath,
                "\(keySize)"
            ]

            let keyErrorPipe = Pipe()
            keyGenProcess.standardError = keyErrorPipe

            try keyGenProcess.run()
            keyGenProcess.waitUntilExit()

            if keyGenProcess.terminationStatus != 0 {
                throw CertificateError.keyGenerationFailed
            }

            // Generate self-signed certificate with Subject Alternative Names
            let certGenProcess = Process()
            certGenProcess.executableURL = URL(fileURLWithPath: openssl)

            // Create a config file for SAN (Subject Alternative Names)
            let safeCN = sanitizeCommonName(commonName)
            let configContent = """
            [req]
            default_bits = \(keySize)
            prompt = no
            default_md = sha256
            distinguished_name = dn
            req_extensions = v3_req

            [dn]
            CN = \(safeCN)

            [v3_req]
            subjectAltName = @alt_names

            [alt_names]
            DNS.1 = localhost
            DNS.2 = \(safeCN)
            IP.1 = 127.0.0.1
            """

            let configPath = keyPath.replacingOccurrences(of: ".pem", with: "_config.cnf")
            try configContent.write(toFile: configPath, atomically: true, encoding: .utf8)
            defer {
                try? FileManager.default.removeItem(atPath: configPath)
            }

            certGenProcess.arguments = [
                "req",
                "-new",
                "-x509",
                "-key", keyPath,
                "-out", certPath,
                "-days", "\(validityDays)",
                "-config", configPath,
                "-extensions", "v3_req"
            ]

            let certErrorPipe = Pipe()
            certGenProcess.standardError = certErrorPipe

            try certGenProcess.run()
            certGenProcess.waitUntilExit()

            if certGenProcess.terminationStatus != 0 {
                throw CertificateError.certificateGenerationFailed
            }

            print("Generated SSL certificate for \(commonName)")
            return true
        } else {
            // Fallback to pure Swift implementation
            return try generateCertificateUsingSwift(
                commonName: commonName,
                validityDays: validityDays,
                keySize: keySize,
                certPath: certPath,
                keyPath: keyPath
            )
        }
        #else
        // iOS: Use pure Swift implementation
        return try generateCertificateUsingSwift(
            commonName: commonName,
            validityDays: validityDays,
            keySize: keySize,
            certPath: certPath,
            keyPath: keyPath
        )
        #endif
    }

    /// Generate certificate using pure Swift X509 builder
    private static func generateCertificateUsingSwift(
        commonName: String,
        validityDays: Int,
        keySize: Int,
        certPath: String,
        keyPath: String
    ) throws -> Bool {

        // Generate certificate and private key
        let (certificatePEM, privateKeyPEM) = try X509CertificateBuilder.generateSelfSignedCertificate(
            commonName: commonName,
            validityDays: validityDays,
            keySize: keySize
        )

        // Write files
        do {
            try certificatePEM.write(toFile: certPath, atomically: true, encoding: .utf8)
            try privateKeyPEM.write(toFile: keyPath, atomically: true, encoding: .utf8)
            // Restrict private key to owner-only read/write
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath)
            print("Generated SSL certificate for \(commonName)")
            return true
        } catch {
            print("Failed to write certificate files: \(error)")
            throw CertificateError.fileWriteFailed(error.localizedDescription)
        }
    }


    /// Get paths to the most recently generated certificate files
    static func getMostRecentCertificate() -> (certPath: String, keyPath: String)? {
        #if os(tvOS)
        let certsDir = TVStorage.url(.certificates)
        #else
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            return nil
        }

        let certsDir = appGroupUrl
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("Certificates", isDirectory: true)
        #endif

        guard let files = try? FileManager.default.contentsOfDirectory(atPath: certsDir.path) else {
            return nil
        }

        // The newest generation that has BOTH files: the newest certificate
        // and the newest key, picked separately, can be from different pairs.
        let keyFiles = Set(files.filter { $0.hasPrefix("key_") && $0.hasSuffix(".pem") })
        guard let latestCert = files
                .filter({ $0.hasPrefix("cert_") && $0.hasSuffix(".pem") })
                .sorted()
                .last(where: { keyFiles.contains("key_" + $0.dropFirst("cert_".count)) }) else {
            return nil
        }
        let latestKey = "key_" + latestCert.dropFirst("cert_".count)

        return (
            certPath: certsDir.appendingPathComponent(latestCert).path,
            keyPath: certsDir.appendingPathComponent(latestKey).path
        )
    }

    /// Delete all generated certificates
    static func deleteAllCertificates() throws {
        #if os(tvOS)
        let certsDir = TVStorage.url(.certificates)
        #else
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            return
        }

        let certsDir = appGroupUrl.appendingPathComponent("Certificates", isDirectory: true)
        #endif

        if FileManager.default.fileExists(atPath: certsDir.path) {
            try FileManager.default.removeItem(at: certsDir)
        }
    }
}
