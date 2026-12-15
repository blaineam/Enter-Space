//
//  Json2IniTests.swift
//  EnterSpaceTests
//
//  Nearly every rclone.conf write in the app is `config/dump` → `jsonToIni` →
//  write. A mistake here rewrites the user's whole config, so these pin the
//  shape rclone needs to parse it back: one section per remote, triple-quoted
//  values for anything with separators, JSON tokens left raw, and no way for a
//  remote name or value to inject an extra section or key.
//

import XCTest
@testable import EnterSpace

final class Json2IniTests: XCTestCase {

    /// Parse INI output into [section: [key: value]] with rclone's triple-quote rule.
    private func parse(_ ini: String) -> [String: [String: String]] {
        var out: [String: [String: String]] = [:]
        var current: String?
        for raw in ini.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                current = String(line.dropFirst().dropLast())
                out[current!] = [:]
                continue
            }
            guard let s = current, let eq = line.firstIndex(of: "=") else {
                XCTFail("orphan line: \(line)"); continue
            }
            var v = String(line[line.index(after: eq)...])
            if v.hasPrefix("\"\"\"") && v.hasSuffix("\"\"\"") && v.count >= 6 {
                v = String(v.dropFirst(3).dropLast(3))
            }
            out[s]![String(line[..<eq])] = v
        }
        return out
    }

    func testInvalidJSONReturnsNil() {
        XCTAssertNil(jsonToIni(jsonString: "not json"))
        XCTAssertNil(jsonToIni(jsonString: "[1,2,3]"), "top level must be an object of remotes")
    }

    func testRoundTripsATypicalConfigDump() throws {
        let dump = """
        {
          "gdrive": {"type": "drive", "scope": "drive", "token": "{\\"access_token\\":\\"abc\\",\\"expiry\\":\\"2026-01-01T00:00:00Z\\"}"},
          "nas": {"type": "sftp", "host": "192.168.1.10", "user": "blaine", "key_file": "/Users/me/.ssh/id_ed25519"},
          "secret": {"type": "crypt", "remote": "gdrive:Encrypted", "password": "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ"}
        }
        """
        let ini = try XCTUnwrap(jsonToIni(jsonString: dump))
        let parsed = parse(ini)

        XCTAssertEqual(Set(parsed.keys), ["gdrive", "nas", "secret"])
        XCTAssertEqual(parsed["gdrive"]?["type"], "drive")
        XCTAssertEqual(parsed["nas"]?["host"], "192.168.1.10")
        XCTAssertEqual(parsed["nas"]?["key_file"], "/Users/me/.ssh/id_ed25519")
        XCTAssertEqual(parsed["secret"]?["remote"], "gdrive:Encrypted")
        XCTAssertEqual(parsed["secret"]?["password"], "YWFhYWFhYWFhYWFhYWFhYXMaGgIlEQ")
    }

    func testOAuthTokenJSONIsNotTripleQuoted() throws {
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"g":{"token":"{\"a\":\"b c\"}"}}"#))
        XCTAssertTrue(ini.contains(#"token={"a":"b c"}"#),
                      "rclone expects the token JSON verbatim, got: \(ini)")
    }

    func testValuesWithSeparatorsAreTripleQuoted() throws {
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"r":{"remote":"pcloud:My Photos","plain":"abc"}}"#))
        XCTAssertTrue(ini.contains(#"remote="""pcloud:My Photos""""#), ini)
        XCTAssertTrue(ini.contains("plain=abc\n") || ini.hasSuffix("plain=abc"), ini)
    }

    func testValueNewlinesCannotInjectKeys() throws {
        // A value carrying "\ntype=local" must not become a second key.
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"r":{"type":"s3","description":"hi\ntype=local"}}"#))
        let parsed = parse(ini)
        XCTAssertEqual(parsed["r"]?["type"], "s3", "injected type must not override the real one")
        XCTAssertEqual(parsed["r"]?.count, 2)
    }

    func testSectionNameCannotInjectASection() throws {
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"evil]\n[root":{"type":"local"}}"#))
        let parsed = parse(ini)
        XCTAssertEqual(parsed.count, 1, "exactly one section must come out: \(ini)")
        XCTAssertNil(parsed["root"])
    }

    func testTripleQuoteBreakoutIsStripped() throws {
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"r":{"v":"a \"\"\" b"}}"#))
        XCTAssertTrue(ini.contains(#"v="""a  b""""#), ini)
    }

    func testNonStringScalarsAndArrays() throws {
        let ini = try XCTUnwrap(jsonToIni(jsonString: #"{"r":{"flag":true,"n":42,"list":["a","b"]}}"#))
        let parsed = parse(ini)
        XCTAssertEqual(parsed["r"]?["flag"], "true")
        XCTAssertEqual(parsed["r"]?["n"], "42")
        XCTAssertEqual(parsed["r"]?["list"], "a,b")
    }
}
