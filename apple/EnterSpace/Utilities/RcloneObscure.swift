//
//  RcloneObscure.swift
//  Enter Space
//
//  Swift port of rclone's `fs/config/obscure/obscure.go` reveal function.
//  rclone stores `password` and `password2` fields in `rclone.conf` after
//  passing them through `obscure`, which AES-256-CTR-encrypts the
//  plaintext with a *hardcoded* key and a *random* 16-byte nonce that is
//  prepended to the ciphertext. Because the nonce is random, two crypts
//  created with the same plaintext password store two different obscured
//  strings — meaning the values returned by `config/get` are not
//  comparable across remotes without first decrypting.
//
//  `reveal()` inverts that process so we can compare plaintext passwords.
//

import Foundation
import CommonCrypto

enum RcloneObscure {

    /// The 32-byte AES-256 key from rclone source.
    /// See: https://github.com/rclone/rclone/blob/master/fs/config/obscure/obscure.go
    private static let key: [UInt8] = [
        0x9c, 0x93, 0x5b, 0x48, 0x73, 0x0a, 0x55, 0x4d,
        0x6b, 0xfd, 0x7c, 0x63, 0xc8, 0x86, 0xa9, 0x2b,
        0xd3, 0x90, 0x19, 0x8e, 0xb8, 0x12, 0x8a, 0xfb,
        0xf4, 0xde, 0x16, 0x2b, 0x8b, 0x95, 0xf6, 0x38
    ]

    /// Decrypt an obscured password string back to its plaintext form.
    /// Returns nil if the input is not a valid obscured password (bad
    /// base64, too short, or AES setup fails).
    static func reveal(_ obscured: String) -> String? {
        guard let ciphertext = decodeRawURLBase64(obscured), ciphertext.count >= kCCBlockSizeAES128 else {
            return nil
        }

        // First 16 bytes = nonce/IV, remainder = ciphertext.
        let ivBytes = Array(ciphertext.prefix(kCCBlockSizeAES128))
        let payload = Array(ciphertext.suffix(from: kCCBlockSizeAES128))

        var cryptor: CCCryptorRef?
        let createStatus: CCCryptorStatus = key.withUnsafeBufferPointer { keyPtr in
            ivBytes.withUnsafeBufferPointer { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress, keyPtr.count,
                    nil, 0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == CCCryptorStatus(kCCSuccess), let crypt = cryptor else { return nil }
        defer { CCCryptorRelease(crypt) }

        var output = [UInt8](repeating: 0, count: payload.count)
        var bytesOut = 0
        let updateStatus: CCCryptorStatus = output.withUnsafeMutableBufferPointer { outPtr in
            payload.withUnsafeBufferPointer { inPtr in
                CCCryptorUpdate(
                    crypt,
                    inPtr.baseAddress, inPtr.count,
                    outPtr.baseAddress, outPtr.count,
                    &bytesOut
                )
            }
        }
        guard updateStatus == CCCryptorStatus(kCCSuccess) else { return nil }

        let plaintextBytes = Array(output.prefix(bytesOut))
        return String(bytes: plaintextBytes, encoding: .utf8)
    }

    /// True iff both inputs reveal to the same plaintext. Empty obscured
    /// strings (both sides) count as a match (both crypts have no
    /// `password2`, for example). One-sided emptiness is *not* a match.
    static func revealedEqual(_ a: String?, _ b: String?) -> Bool {
        let aIsEmpty = (a ?? "").isEmpty
        let bIsEmpty = (b ?? "").isEmpty
        if aIsEmpty && bIsEmpty { return true }
        if aIsEmpty || bIsEmpty { return false }
        guard let pa = reveal(a!), let pb = reveal(b!) else { return false }
        return pa == pb
    }

    /// Decode rclone's base64-RawURLEncoding (URL-safe, no padding).
    private static func decodeRawURLBase64(_ s: String) -> Data? {
        var t = s
        t = t.replacingOccurrences(of: "-", with: "+")
        t = t.replacingOccurrences(of: "_", with: "/")
        let rem = t.count % 4
        if rem != 0 { t.append(String(repeating: "=", count: 4 - rem)) }
        return Data(base64Encoded: t)
    }
}
