//
//  Verifier.swift
//  EnterSpace
//
//  Created by Blaine Miller on 6/18/25.
//


extension Bcrypt {
    /// Verifies a password against a hash.
    /// - Parameters:
    ///   - password: the password to verify.
    ///   - hash: the hash to verify against.
    /// - Throws: ``BcryptError``
    /// - Returns: `true` if the password matches the hash, `false` otherwise.
    @inlinable
    public static func verify(password: String, hash: String) throws -> Bool {
        try verify(password: Array(password.utf8), hash: Array(hash.utf8))
    }

    /// Verifies a password against a hash.
    /// - Parameters:
    ///   - password: the password to verify.
    ///   - hash: the hash to verify against.
    /// - Throws: ``BcryptError``
    /// - Returns: `true` if the password matches the hash, `false` otherwise.
    @inlinable
    public static func verify(password: [UInt8], hash goodHash: [UInt8]) throws -> Bool {
        // Reject anything that is not a well-formed `$2a$NN$` / `$2b$NN$`
        // 60-byte hash BEFORE slicing it: callers feed this whatever is on
        // disk (an htpasswd line), and the slices/initialisers below trap on
        // short input, non-digit costs and unsupported versions ($2y$ from
        // Apache's htpasswd). A malformed hash simply does not verify.
        guard goodHash.count == 60,
              goodHash[0] == 0x24, goodHash[3] == 0x24, goodHash[6] == 0x24,  // "$"
              goodHash[1] == 0x32, goodHash[2] == 0x61 || goodHash[2] == 0x62,
              (0x30...0x39).contains(goodHash[4]), (0x30...0x39).contains(goodHash[5])
        else {
            throw BcryptError.invalidSalt
        }

        let prefix = goodHash.prefix(7)

        let version = BcryptVersion(identifier: Array(prefix[1...2]))
        let cost = prefix[4...5].reduce(0) { $0 * 10 + Int($1 - 48) }

        let salt = Array(goodHash[7...28])

        let newHash = try Bcrypt.hash(password: password, cost: cost, salt: salt, version: version)

        return newHash == goodHash
    }
}