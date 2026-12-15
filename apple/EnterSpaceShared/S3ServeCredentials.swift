//
//  S3ServeCredentials.swift
//  EnterSpaceShared
//
//  Credentials for `rclone serve s3`: how they are ENCODED on the wire, what
//  shapes actually work, and how we make a good pair.
//
//  ── The encoding trap ─────────────────────────────────────────────────────
//  `serve/start` takes the S3 credential list as `auth_key`, and its Go type is
//  `[]string` where each element is one `"ACCESSKEY,SECRETKEY"` pair. Passing
//  it as a FLAT comma string does not work, and the way it fails is actively
//  misleading:
//
//    rclone's rc decodes a flat []string option as CSV, so the single string
//    "KEY,SECRET" becomes the TWO elements ["KEY", "SECRET"], and then
//    cmd/serve/s3/utils.go:authlistResolver rejects each one for not
//    containing a comma —
//        "could not start serve \"s3\": parsing auth list failed:
//         \"invalid auth pair: expecting a single comma\""
//
//  Measured on rclone v1.75.0 and v1.75.1 (an encoding trap, not a version
//  bug — both behave identically):
//
//      auth_key = "KEY,SECRET"      (flat)   -> 500, the error above
//      auth_key = "KEY\,SECRET"     (flat)   -> same 500
//      auth_key = ["KEY,SECRET"]    (array)  -> serve starts, auth enforced
//      opt: { AuthKey: ["KEY,SECRET"] }      -> serve starts, auth enforced
//
//  `authKeyPairs(accessKeyID:secretAccessKey:)` below is the ONLY place in this
//  app that builds that value, and it returns `[String]`. Nothing may
//  "simplify" it back into a String.
//
//  ── Why the credentials themselves need validating ────────────────────────
//  rclone will start a server for almost any pair, including pairs that no S3
//  client can ever use. The result is a running, green, apparently healthy
//  serve whose every client fails for no visible reason. Every rule in
//  `validate` below is a measured failure mode, not a guess — see the comment
//  on each one.
//

import Foundation
import Security

// MARK: - Credentials

/// Validation, generation and wire encoding for `rclone serve s3` credentials.
public enum S3ServeCredentials {

    // MARK: Measured limits

    /// The hard protocol floor for an access key ID: gofakes3's SigV4 parser
    /// (`signature/utils.go`, `accessKeyMinLen = 3`) refuses anything shorter
    /// before it ever looks at our auth list.
    ///
    /// Measured against a real `rclone serve s3` with a hand-rolled SigV4
    /// client: a 2-character key returns `403 InvalidAccessKeyId` to every
    /// request; a 3-character key returns `200`.
    public static let accessKeyProtocolMinimumLength = 3

    /// Our own floor for an access key ID. Above the protocol floor of 3 so a
    /// LAN-exposed serve isn't identified by something trivially guessable.
    public static let accessKeyMinimumLength = 8

    /// Our own floor for a secret. There is NO protocol floor here: measured, a
    /// one-character secret serves a clean `200`, and an EMPTY secret starts a
    /// server that authenticates anyone who signs with an empty secret. So this
    /// number is a strength decision, and the empty case is rejected hardest.
    public static let secretMinimumLength = 16

    /// Upper bound on both fields. AWS caps access key IDs at 128 characters;
    /// we apply the same ceiling to the secret rather than accept unbounded input.
    public static let maximumLength = 128

    /// Length of a generated access key ID — the AWS shape.
    public static let generatedAccessKeyLength = 20

    /// Length of a generated secret access key — the AWS shape.
    public static let generatedSecretLength = 40

    // MARK: Fields

    /// Which of the two credential fields is being validated. They have
    /// different floors, so the message has to know which one it is talking about.
    public enum Field: String, Sendable {
        case accessKeyID
        case secretAccessKey

        /// The label an S3 client uses for this field. S3 has no "username" or
        /// "password" — using those words here sends people hunting for a field
        /// their client does not have.
        public var displayName: String {
            switch self {
            case .accessKeyID:     return String(localized: "Access Key ID")
            case .secretAccessKey: return String(localized: "Secret Access Key")
            }
        }

        var minimumLength: Int {
            switch self {
            case .accessKeyID:     return S3ServeCredentials.accessKeyMinimumLength
            case .secretAccessKey: return S3ServeCredentials.secretMinimumLength
            }
        }
    }

    /// Everything that can be wrong with a typed credential, and nothing that
    /// can't. Tests assert on these cases; the UI renders `message(for:)`.
    public enum Problem: Equatable, Sendable {
        /// Empty. For a secret this is the dangerous one: rclone accepts it and
        /// serves anyone who signs with an empty secret.
        case empty
        /// Shorter than this field's minimum.
        case tooShort(minimum: Int)
        /// Longer than `maximumLength`.
        case tooLong(maximum: Int)
        /// Contains a space, tab, newline or any other whitespace.
        case containsWhitespace
        /// Contains a comma — the character rclone splits the pair on.
        case containsComma
        /// Contains something outside printable ASCII.
        case notPrintableASCII
    }

    // MARK: Validation

    /// Validates one credential field. Returns `nil` when the value is usable.
    ///
    /// Every rule is a measured failure mode against a real `rclone serve s3`
    /// (v1.75.1) probed with an independent SigV4 client:
    ///
    /// * **empty** — an empty ACCESS KEY is `403 InvalidAccessKeyId` for every
    ///   client. An empty SECRET is worse: the serve starts and returns `200`
    ///   to anyone who signs with an empty secret, so the "secret" is public.
    /// * **too short** — a 1- or 2-character access key is
    ///   `403 InvalidAccessKeyId` for every client (gofakes3 `accessKeyMinLen`);
    ///   3 works. The secret has no protocol floor at all, so its minimum is
    ///   ours.
    /// * **whitespace** — a leading, interior or trailing SPACE in the access
    ///   key is `403 InvalidAccessKeyId` for every client: the `Credential=`
    ///   token in the `Authorization` header ends at the space, so the server
    ///   never sees the whole key. A tab happens to survive the wire and a
    ///   space in the SECRET happens to work with a correctly-signing client,
    ///   but neither survives a copy/paste into a real S3 client's config, and
    ///   both are invisible in a text field. All whitespace is refused.
    /// * **comma** — a comma in EITHER field makes `serve/start` fail outright
    ///   ("parsing auth list failed: invalid auth pair: expecting a single
    ///   comma"), because rclone splits the pair on the comma. There is no
    ///   escape for it.
    /// * **non-ASCII** — accepted by rclone, but credential fields in S3
    ///   clients, environment variables and config files are byte-oriented and
    ///   disagree about encoding. Refused so a pair that works here works there.
    public static func validate(_ value: String, as field: Field) -> Problem? {
        if value.isEmpty { return .empty }
        if value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
            return .containsWhitespace
        }
        if value.contains(",") { return .containsComma }
        if value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value > 0x7E }) {
            return .notPrintableASCII
        }
        if value.count < field.minimumLength { return .tooShort(minimum: field.minimumLength) }
        if value.count > maximumLength { return .tooLong(maximum: maximumLength) }
        return nil
    }

    /// True when the pair is usable, i.e. neither field has a problem.
    public static func isValidPair(accessKeyID: String, secretAccessKey: String) -> Bool {
        validate(accessKeyID, as: .accessKeyID) == nil
            && validate(secretAccessKey, as: .secretAccessKey) == nil
    }

    /// What went wrong and what to do about it, in one sentence.
    ///
    /// Written out per field rather than interpolating the field name, so each
    /// sentence can be translated as a sentence.
    public static func message(for problem: Problem, field: Field) -> String {
        switch (field, problem) {
        case (.accessKeyID, .empty):
            return String(localized: "Enter an Access Key ID, or tap Generate. Without one the server refuses every client.")
        case (.secretAccessKey, .empty):
            return String(localized: "Enter a Secret Access Key, or tap Generate. An empty secret lets in anyone who knows the key.")
        case (.accessKeyID, .tooShort(let minimum)):
            return String(localized: "Access Key ID must be at least \(minimum) characters. Tap Generate for a key S3 clients accept.")
        case (.secretAccessKey, .tooShort(let minimum)):
            return String(localized: "Secret Access Key must be at least \(minimum) characters. Tap Generate for a strong one.")
        case (.accessKeyID, .tooLong(let maximum)):
            return String(localized: "Access Key ID must be \(maximum) characters or fewer.")
        case (.secretAccessKey, .tooLong(let maximum)):
            return String(localized: "Secret Access Key must be \(maximum) characters or fewer.")
        case (.accessKeyID, .containsWhitespace):
            return String(localized: "Access Key ID cannot contain spaces or tabs — S3 clients cut the key at the space and every request is refused. Remove them, or tap Generate.")
        case (.secretAccessKey, .containsWhitespace):
            return String(localized: "Secret Access Key cannot contain spaces or tabs — they are invisible and do not survive a paste into an S3 client. Remove them, or tap Generate.")
        case (.accessKeyID, .containsComma):
            return String(localized: "Access Key ID cannot contain a comma — rclone splits the key from the secret on it, and the server will not start. Remove it, or tap Generate.")
        case (.secretAccessKey, .containsComma):
            return String(localized: "Secret Access Key cannot contain a comma — rclone splits the key from the secret on it, and the server will not start. Remove it, or tap Generate.")
        case (.accessKeyID, .notPrintableASCII):
            return String(localized: "Access Key ID must use plain letters, digits and punctuation. Tap Generate for a key S3 clients accept.")
        case (.secretAccessKey, .notPrintableASCII):
            return String(localized: "Secret Access Key must use plain letters, digits and punctuation. Tap Generate for one S3 clients accept.")
        }
    }

    /// The first problem with either field, ready to show, or `nil` if the pair is good.
    public static func firstMessage(accessKeyID: String, secretAccessKey: String) -> String? {
        if let p = validate(accessKeyID, as: .accessKeyID) { return message(for: p, field: .accessKeyID) }
        if let p = validate(secretAccessKey, as: .secretAccessKey) { return message(for: p, field: .secretAccessKey) }
        return nil
    }

    // MARK: Generation

    /// Alphabet for a generated access key ID: uppercase letters and digits,
    /// minus the four characters people misread off a screen (I, O, 0, 1).
    /// 32 symbols = 5 bits each = 100 bits over the AWS-shaped 20 characters.
    private static let accessKeyAlphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")

    /// Alphabet for a generated secret: unpadded alphanumerics only. No `+`,
    /// `/` or `=` — those work on the wire but need escaping in URLs and in
    /// some clients' config files, and a secret that has to be escaped is a
    /// secret that gets pasted wrong. 62 symbols over 40 characters ≈ 238 bits.
    private static let secretAlphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

    /// A fresh AWS-shaped access key ID (20 characters).
    public static func generateAccessKeyID() -> String {
        randomString(length: generatedAccessKeyLength, from: accessKeyAlphabet)
    }

    /// A fresh AWS-shaped secret access key (40 characters).
    public static func generateSecretAccessKey() -> String {
        randomString(length: generatedSecretLength, from: secretAlphabet)
    }

    /// A fresh, valid pair.
    public static func generatePair() -> (accessKeyID: String, secretAccessKey: String) {
        (generateAccessKeyID(), generateSecretAccessKey())
    }

    /// Uniform random string over `alphabet`, drawn from the system CSPRNG.
    ///
    /// Bytes come from `SecRandomCopyBytes`, and each byte is mapped with
    /// REJECTION SAMPLING rather than a bare `%`: for a 62-symbol alphabet a
    /// plain `byte % 62` would make the first eight symbols measurably more
    /// likely than the rest. Bytes at or above the largest multiple of the
    /// alphabet size are thrown away and redrawn instead.
    private static func randomString(length: Int, from alphabet: [Character]) -> String {
        precondition(length > 0 && !alphabet.isEmpty)
        let n = alphabet.count
        // Largest byte value that still maps uniformly onto `n` symbols.
        let limit = UInt8(truncatingIfNeeded: (256 / n) * n - 1)
        var out = String()
        out.reserveCapacity(length)
        while out.count < length {
            for byte in randomBytes(count: (length - out.count) * 2 + 8) {
                if byte > limit { continue }    // biased tail — throw it away
                out.append(alphabet[Int(byte) % n])
                if out.count == length { break }
            }
        }
        return out
    }

    /// `count` bytes from the system CSPRNG.
    private static func randomBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            // The Security framework declined. `SystemRandomNumberGenerator` is
            // the same cryptographic source on Apple platforms, so fill from it
            // rather than fall back to anything weaker.
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max, using: &rng) }
            return bytes
        }
        return bytes
    }

    // MARK: Wire encoding

    /// The value for `serve/start`'s `auth_key` parameter.
    ///
    /// ALWAYS an array of `"ACCESSKEY,SECRETKEY"` strings — never a flat comma
    /// string. rclone's rc decodes a flat `[]string` option as CSV, so a flat
    /// `"KEY,SECRET"` splits into two elements and `authlistResolver` rejects
    /// each of them for "expecting a single comma". See the file header.
    ///
    /// The comma inside the element is the pair separator and cannot be
    /// escaped, which is why `validate` refuses a comma in either field.
    public static func authKeyPairs(accessKeyID: String, secretAccessKey: String) -> [String] {
        ["\(accessKeyID),\(secretAccessKey)"]
    }
}
