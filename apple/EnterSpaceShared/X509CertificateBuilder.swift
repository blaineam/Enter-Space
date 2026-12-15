//
//  X509CertificateBuilder.swift
//  Enter Space
//
//  Pure Swift X.509 certificate builder for iOS/macOS without OpenSSL dependency
//

import Foundation
import Security
import CryptoKit

#if canImport(Darwin)
import Darwin
#endif

/// Builds a minimal valid X.509 self-signed certificate using ASN.1 DER encoding
class X509CertificateBuilder {

    /// Generate a self-signed X.509 certificate and private key
    static func generateSelfSignedCertificate(
        commonName: String,
        validityDays: Int,
        keySize: Int = 2048
    ) throws -> (certificatePEM: String, privateKeyPEM: String) {

        // Generate RSA key pair
        let parameters: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: keySize
        ]

        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(parameters as CFDictionary, &error) else {
            throw NSError(domain: "X509Builder", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to generate private key"])
        }

        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw NSError(domain: "X509Builder", code: -2, userInfo: [NSLocalizedDescriptionKey: "Failed to extract public key"])
        }

        // Export private key
        guard let privateKeyData = SecKeyCopyExternalRepresentation(privateKey, &error) as Data? else {
            throw NSError(domain: "X509Builder", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to export private key"])
        }

        // Export public key
        guard let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw NSError(domain: "X509Builder", code: -4, userInfo: [NSLocalizedDescriptionKey: "Failed to export public key"])
        }

        // Build X.509 certificate DER structure
        let certificateDER = try buildX509Certificate(
            commonName: commonName,
            publicKeyData: publicKeyData,
            privateKey: privateKey,
            validityDays: validityDays
        )

        // Convert to PEM format
        let certificatePEM = convertToPEM(data: certificateDER, type: "CERTIFICATE")
        let privateKeyPEM = convertRSAKeyToPEM(data: privateKeyData)

        return (certificatePEM: certificatePEM, privateKeyPEM: privateKeyPEM)
    }

    /// Build a minimal X.509 certificate in DER format
    private static func buildX509Certificate(
        commonName: String,
        publicKeyData: Data,
        privateKey: SecKey,
        validityDays: Int
    ) throws -> Data {

        // Build TBSCertificate (To Be Signed) structure
        let tbsCertificate = try buildTBSCertificate(
            commonName: commonName,
            publicKeyData: publicKeyData,
            validityDays: validityDays
        )

        // Sign the TBS certificate
        let signature = try signData(tbsCertificate, with: privateKey)

        // Build complete certificate: SEQUENCE { tbsCertificate, signatureAlgorithm, signature }
        var certificate = Data()

        // Signature algorithm identifier (SHA256withRSA)
        let signatureAlgorithmOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]) // rsaEncryption with SHA-256
        let signatureAlgorithm = asn1Sequence([
            signatureAlgorithmOID,
            Data([0x05, 0x00]) // NULL
        ])

        // Signature as BIT STRING
        let signatureBitString = asn1BitString(signature)

        // Complete certificate
        certificate = asn1Sequence([
            tbsCertificate,
            signatureAlgorithm,
            signatureBitString
        ])

        return certificate
    }

    /// Build the TBSCertificate structure
    private static func buildTBSCertificate(
        commonName: String,
        publicKeyData: Data,
        validityDays: Int
    ) throws -> Data {

        // Version: v3 (explicit tag [0])
        let version = asn1ExplicitTag(0, asn1Integer(Data([0x02]))) // Version 3 = 2

        // Serial number (random 64-bit integer)
        let serialNumber = asn1Integer(Data(randomBytes: 8))

        // Signature algorithm
        let signatureAlgorithmOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b])
        let signatureAlgorithm = asn1Sequence([
            signatureAlgorithmOID,
            Data([0x05, 0x00]) // NULL
        ])

        // Issuer and Subject (same for self-signed)
        let dn = buildDistinguishedName(commonName: commonName)

        // Validity
        let notBefore = Date()
        let notAfter = Calendar.current.date(byAdding: .day, value: validityDays, to: notBefore)!
        let validity = asn1Sequence([
            asn1UTCTime(notBefore),
            asn1UTCTime(notAfter)
        ])

        // Subject Public Key Info
        let subjectPublicKeyInfo = try buildSubjectPublicKeyInfo(publicKeyData: publicKeyData)

        // Extensions (optional but recommended for modern certificates)
        let extensions = buildExtensions(commonName: commonName)

        // Build TBS Certificate
        let tbsCertificate = asn1Sequence([
            version,
            serialNumber,
            signatureAlgorithm,
            dn,              // Issuer
            validity,
            dn,              // Subject
            subjectPublicKeyInfo,
            extensions
        ])

        return tbsCertificate
    }

    /// Build Distinguished Name
    private static func buildDistinguishedName(commonName: String) -> Data {
        // CN attribute
        let cnOID = Data([0x06, 0x03, 0x55, 0x04, 0x03]) // id-at-commonName
        let cnValue = asn1UTF8String(commonName)
        let cnSet = asn1Set([asn1Sequence([cnOID, cnValue])])

        return asn1Sequence([cnSet])
    }

    /// Build Subject Public Key Info
    private static func buildSubjectPublicKeyInfo(publicKeyData: Data) throws -> Data {
        // RSA algorithm identifier
        let rsaOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]) // rsaEncryption
        let algorithm = asn1Sequence([rsaOID, Data([0x05, 0x00])]) // NULL

        // Public key as BIT STRING
        // The public key data from SecKey needs to be wrapped in an RSA public key structure
        let rsaPublicKey = try buildRSAPublicKeyStructure(publicKeyData: publicKeyData)
        let publicKeyBitString = asn1BitString(rsaPublicKey)

        return asn1Sequence([algorithm, publicKeyBitString])
    }

    /// Build RSA public key structure (SEQUENCE { modulus, exponent })
    private static func buildRSAPublicKeyStructure(publicKeyData: Data) throws -> Data {
        // Check if first byte indicates this is already ASN.1 encoded
        if publicKeyData[0] == 0x30 {
            // Already a SEQUENCE, use it directly
            return publicKeyData
        }

        // Otherwise, parse raw modulus and exponent
        // For 2048-bit RSA, we expect ~256 bytes modulus + 3 bytes exponent
        let keySize = 2048 / 8 // 256 bytes

        guard publicKeyData.count >= keySize + 1 else {
            throw NSError(domain: "X509Builder", code: -5, userInfo: [NSLocalizedDescriptionKey: "Invalid public key data size: \(publicKeyData.count)"])
        }

        // Extract modulus and exponent
        let modulus = publicKeyData.prefix(keySize)
        let exponent = publicKeyData.suffix(from: keySize)

        // Validate exponent
        if exponent.count < 1 || exponent.count > 8 {
            throw NSError(domain: "X509Builder", code: -5, userInfo: [NSLocalizedDescriptionKey: "Invalid exponent size: \(exponent.count)"])
        }

        // Build SEQUENCE { modulus INTEGER, exponent INTEGER }
        let result = asn1Sequence([
            asn1Integer(Data(modulus)),
            asn1Integer(Data(exponent))
        ])

        return result
    }

    /// Build extensions
    private static func buildExtensions(commonName: String) -> Data {
        var extensions: [Data] = []

        // Subject Alternative Name extension
        let sanOID = Data([0x06, 0x03, 0x55, 0x1d, 0x11]) // id-ce-subjectAltName
        var sanValues: [Data] = []

        // DNS names
        let dnsNames = [
            "localhost",
            "*.local",
            "127.0.0.1",
            commonName
        ]

        for dnsName in dnsNames {
            if !dnsName.isEmpty {
                sanValues.append(asn1ContextTag(2, dnsName.data(using: .utf8)!))
            }
        }

        // IP addresses
        var ipAddresses: [Data] = []

        // IPv4 localhost (127.0.0.1)
        ipAddresses.append(Data([127, 0, 0, 1]))

        // IPv6 localhost (::1)
        ipAddresses.append(Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]))

        // Current device IP if it's a valid IPv4 address
        if let deviceIP = parseIPv4Address(commonName) {
            ipAddresses.append(deviceIP)
        }

        // Get all network interface IPs
        let allIPs = getAllNetworkInterfaceIPs()
        for ip in allIPs {
            if !ipAddresses.contains(ip) {
                ipAddresses.append(ip)
            }
        }

        // Add all IP addresses to SAN
        for ipData in ipAddresses {
            sanValues.append(asn1ContextTag(7, ipData))
        }

        let sanExtension = asn1Sequence([
            sanOID,
            asn1OctetString(asn1Sequence(sanValues))
        ])
        extensions.append(sanExtension)

        return asn1ExplicitTag(3, asn1Sequence(extensions))
    }

    /// Parse an IPv4 address string into binary Data
    private static func parseIPv4Address(_ ipString: String) -> Data? {
        let components = ipString.split(separator: ".").compactMap { UInt8($0) }
        guard components.count == 4 else { return nil }
        return Data(components)
    }

    /// Get all network interface IP addresses
    private static func getAllNetworkInterfaceIPs() -> [Data] {
        var addresses: [Data] = []

        // Get list of all network interfaces
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return addresses
        }
        defer { freeifaddrs(ifaddr) }

        // Iterate through linked list of interfaces
        var ptr = firstAddr
        while true {
            let interface = ptr.pointee

            // Check for IPv4 address (AF_INET)
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                var addr = interface.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                if let ip = withUnsafePointer(to: &addr.sin_addr, { (ptr) -> Data? in
                    let bytes = ptr.withMemoryRebound(to: UInt8.self, capacity: 4) { bytePtr in
                        Data(bytes: bytePtr, count: 4)
                    }
                    return bytes
                }) {
                    // Skip loopback addresses (already added)
                    if ip != Data([127, 0, 0, 1]) && ip != Data([0, 0, 0, 0]) {
                        addresses.append(ip)
                    }
                }
            }
            // Check for IPv6 address (AF_INET6)
            else if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET6) {
                var addr = interface.ifa_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                if let ip = withUnsafePointer(to: &addr.sin6_addr, { (ptr) -> Data? in
                    let bytes = ptr.withMemoryRebound(to: UInt8.self, capacity: 16) { bytePtr in
                        Data(bytes: bytePtr, count: 16)
                    }
                    return bytes
                }) {
                    // Skip loopback and link-local addresses
                    let isLoopback = ip == Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
                    let isLinkLocal = ip[0] == 0xfe && (ip[1] & 0xc0) == 0x80
                    if !isLoopback && !isLinkLocal {
                        addresses.append(ip)
                    }
                }
            }

            // Move to next interface
            guard let next = interface.ifa_next else { break }
            ptr = next
        }

        return addresses
    }

    /// Sign data with private key
    private static func signData(_ data: Data, with privateKey: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            data as CFData,
            &error
        ) as Data? else {
            throw NSError(domain: "X509Builder", code: -6, userInfo: [NSLocalizedDescriptionKey: "Failed to sign certificate"])
        }
        return signature
    }

    // MARK: - ASN.1 Encoding Helpers

    private static func asn1Length(_ length: Int) -> Data {
        if length < 128 {
            return Data([UInt8(length)])
        } else if length < 256 {
            return Data([0x81, UInt8(length)])
        } else {
            let high = UInt8((length >> 8) & 0xFF)
            let low = UInt8(length & 0xFF)
            return Data([0x82, high, low])
        }
    }

    private static func asn1Sequence(_ items: [Data]) -> Data {
        let content = items.reduce(Data()) { $0 + $1 }
        return Data([0x30]) + asn1Length(content.count) + content
    }

    private static func asn1Set(_ items: [Data]) -> Data {
        let content = items.reduce(Data()) { $0 + $1 }
        return Data([0x31]) + asn1Length(content.count) + content
    }

    private static func asn1Integer(_ data: Data) -> Data {
        var value = data
        // Add 0x00 padding if MSB is set (to indicate positive number)
        if let first = value.first, first & 0x80 != 0 {
            value = Data([0x00]) + value
        }
        return Data([0x02]) + asn1Length(value.count) + value
    }

    private static func asn1BitString(_ data: Data) -> Data {
        let unusedBits = Data([0x00]) // No unused bits
        let content = unusedBits + data
        return Data([0x03]) + asn1Length(content.count) + content
    }

    private static func asn1OctetString(_ data: Data) -> Data {
        return Data([0x04]) + asn1Length(data.count) + data
    }

    private static func asn1UTF8String(_ string: String) -> Data {
        let data = string.data(using: .utf8)!
        return Data([0x0c]) + asn1Length(data.count) + data
    }

    static func asn1UTCTime(_ date: Date) -> Data {
        // DER needs ASCII digits from the Gregorian calendar in UTC. The user's
        // locale can supply other digits (ar, fa, hi) or calendars (th, ja), which
        // made the ASCII conversion return nil and trap.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let timeString = String(format: "%02ld%02ld%02ld%02ld%02ld%02ldZ",
                                (c.year ?? 1970) % 100, c.month ?? 1, c.day ?? 1,
                                c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let data = Data(timeString.utf8)
        return Data([0x17]) + asn1Length(data.count) + data
    }

    private static func asn1ExplicitTag(_ tag: UInt8, _ data: Data) -> Data {
        let tagByte = 0xA0 | tag
        return Data([tagByte]) + asn1Length(data.count) + data
    }

    private static func asn1ContextTag(_ tag: UInt8, _ data: Data) -> Data {
        let tagByte = 0x80 | tag
        return Data([tagByte]) + asn1Length(data.count) + data
    }

    // MARK: - PEM Conversion

    private static func convertToPEM(data: Data, type: String) -> String {
        // Convert to base64 with line wrapping at 64 characters
        let base64String = data.base64EncodedString()
        let lines = base64String.chunks(ofCount: 64).joined(separator: "\n")
        return "-----BEGIN \(type)-----\n\(lines)\n-----END \(type)-----\n"
    }

    private static func convertRSAKeyToPEM(data: Data) -> String {
        // Check if the data is already in PKCS#1 format (starts with SEQUENCE tag 0x30)
        if data[0] == 0x30 {
            return convertToPEM(data: data, type: "RSA PRIVATE KEY")
        }

        // Otherwise, use the raw data (should already be in correct format from SecKey)
        return convertToPEM(data: data, type: "RSA PRIVATE KEY")
    }

    private static func buildPKCS8PrivateKey(rsaKeyData: Data) -> Data {
        // PKCS#8 PrivateKeyInfo structure
        let version = asn1Integer(Data([0x00]))
        let rsaOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01])
        let algorithm = asn1Sequence([rsaOID, Data([0x05, 0x00])])

        // The private key needs to be in PKCS#1 format, then wrapped in OCTET STRING
        let pkcs1Key = rsaKeyData  // Raw key data
        let privateKey = asn1OctetString(pkcs1Key)

        return asn1Sequence([version, algorithm, privateKey])
    }
}

// MARK: - Data Extension for Random Bytes

extension Data {
    init(randomBytes count: Int) {
        var data = Data(count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        self = data
    }
}

// MARK: - String Extension for Chunking

extension String {
    func chunks(ofCount count: Int) -> [String] {
        var chunks: [String] = []
        var currentIndex = startIndex

        while currentIndex < endIndex {
            let nextIndex = index(currentIndex, offsetBy: count, limitedBy: endIndex) ?? endIndex
            chunks.append(String(self[currentIndex..<nextIndex]))
            currentIndex = nextIndex
        }

        return chunks
    }
}
