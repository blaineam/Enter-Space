//
//  X509CertificateBuilderTests.swift
//  EnterSpaceTests
//
//  The serve feature (WebDAV/FTP/S3 over TLS) hands rclone a self-signed cert
//  built by a hand-rolled DER encoder. A single wrong length byte produces a
//  certificate that every client rejects, so these parse the output back with
//  Security.framework and check the self-signature actually verifies.
//

import XCTest
import Security
@testable import EnterSpace

final class X509CertificateBuilderTests: XCTestCase {

    private func der(fromPEM pem: String, type: String) throws -> Data {
        let body = pem
            .replacingOccurrences(of: "-----BEGIN \(type)-----", with: "")
            .replacingOccurrences(of: "-----END \(type)-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()
        return try XCTUnwrap(Data(base64Encoded: body), "PEM body must be valid base64")
    }

    func testCertificateParsesWithSubjectAndSelfSignatureVerifies() throws {
        let (certPEM, keyPEM) = try X509CertificateBuilder.generateSelfSignedCertificate(
            commonName: "enter-space.local", validityDays: 30)

        XCTAssertTrue(certPEM.hasPrefix("-----BEGIN CERTIFICATE-----"))
        XCTAssertTrue(keyPEM.contains("PRIVATE KEY-----"))

        let certDER = try der(fromPEM: certPEM, type: "CERTIFICATE")
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, certDER as CFData),
                                 "Security.framework must accept the DER")
        XCTAssertEqual(SecCertificateCopySubjectSummary(cert) as String?, "enter-space.local")

        // Trust the cert as its own anchor: evaluation only passes if the RSA
        // self-signature over the TBS bytes is valid and the cert is in date.
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        let t = try XCTUnwrap(trust)
        SecTrustSetAnchorCertificates(t, [cert] as CFArray)
        SecTrustSetAnchorCertificatesOnly(t, true)
        var error: CFError?
        XCTAssertTrue(SecTrustEvaluateWithError(t, &error), "self-signature must verify: \(String(describing: error))")
    }

    func testCertificateIsNotYetValidInThePastAndExpiresAfterValidity() throws {
        let (certPEM, _) = try X509CertificateBuilder.generateSelfSignedCertificate(
            commonName: "x", validityDays: 2)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, try der(fromPEM: certPEM, type: "CERTIFICATE") as CFData))

        func trusted(at date: Date) -> Bool {
            var trust: SecTrust?
            SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust)
            SecTrustSetAnchorCertificates(trust!, [cert] as CFArray)
            SecTrustSetVerifyDate(trust!, date as CFDate)
            return SecTrustEvaluateWithError(trust!, nil)
        }
        XCTAssertTrue(trusted(at: Date().addingTimeInterval(86_400)))
        XCTAssertFalse(trusted(at: Date().addingTimeInterval(5 * 86_400)), "must expire after validityDays")
    }

    func testPrivateKeyMatchesCertificatePublicKey() throws {
        let (certPEM, keyPEM) = try X509CertificateBuilder.generateSelfSignedCertificate(
            commonName: "match", validityDays: 1)
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, try der(fromPEM: certPEM, type: "CERTIFICATE") as CFData))
        let pub = try XCTUnwrap(SecCertificateCopyKey(cert))

        // rclone's Go TLS loader accepts "RSA PRIVATE KEY" (PKCS#1) PEM.
        XCTAssertTrue(keyPEM.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"))
        let keyDER = try der(fromPEM: keyPEM, type: "RSA PRIVATE KEY")
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        var err: Unmanaged<CFError>?
        let priv = try XCTUnwrap(SecKeyCreateWithData(keyDER as CFData, attrs as CFDictionary, &err),
                                 "private key PEM must import: \(String(describing: err?.takeRetainedValue()))")

        let msg = Data("serve".utf8)
        let sig = try XCTUnwrap(SecKeyCreateSignature(priv, .rsaSignatureMessagePKCS1v15SHA256, msg as CFData, nil))
        XCTAssertTrue(SecKeyVerifySignature(pub, .rsaSignatureMessagePKCS1v15SHA256, msg as CFData, sig, nil),
                      "key in the PEM must be the one the certificate certifies")
    }

    /// Regression: asn1UTCTime force-unwrapped an ASCII conversion of a
    /// locale-formatted string, so devices whose locale uses non-ASCII digits
    /// (or a non-Gregorian calendar) trapped while rotating the serve cert.
    /// Writing AppleLocale does not change this process's Locale.current, so this
    /// only goes red on the old code when the run itself uses such a locale:
    /// xcodebuild ... -testLanguage ar -testRegion SA
    func testUTCTimeIsGregorianAsciiRegardlessOfLocale() throws {
        let date = Date(timeIntervalSince1970: 1_791_000_000) // 2026-10-03 04:00:00 UTC
        let key = "AppleLocale"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        for id in ["en_US", "ar_EG@numbers=arab", "fa_IR@numbers=arabext", "th_TH@calendar=buddhist", "ja_JP@calendar=japanese", "hi_IN@numbers=deva"] {
            UserDefaults.standard.set(id, forKey: key)
            let out = X509CertificateBuilder.asn1UTCTime(date)
            XCTAssertEqual(out, Data([0x17, 0x0d]) + Data("261003040000Z".utf8), "locale \(id)")
        }
    }

    func testUTCTimeIgnoresDefaultTimeZone() {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        let date = Date(timeIntervalSince1970: 1_792_315_080) // 2026-10-18 09:18:00 UTC
        for tz in ["Asia/Singapore", "America/Los_Angeles", "Pacific/Kiritimati"] {
            NSTimeZone.default = TimeZone(identifier: tz)!
            XCTAssertEqual(X509CertificateBuilder.asn1UTCTime(date),
                           Data([0x17, 0x0d]) + Data("261018091800Z".utf8), tz)
        }
    }

    func testUTCTimeYearBoundaries() {
        // RFC 5280: UTCTime covers 1950-2049; YY >= 50 means 19YY.
        XCTAssertEqual(X509CertificateBuilder.asn1UTCTime(Date(timeIntervalSince1970: 2_524_607_999)),
                       Data([0x17, 0x0d]) + Data("491231235959Z".utf8)) // 2049-12-31
        XCTAssertEqual(X509CertificateBuilder.asn1UTCTime(Date(timeIntervalSince1970: 0)),
                       Data([0x17, 0x0d]) + Data("700101000000Z".utf8))
    }
}
