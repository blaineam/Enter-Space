//
//  Base64FileNameHelper.swift
//  Enter Space
//
//  Created by Claude on 2/21/26.
//

import Foundation

struct Base64FileNameHelper {

    /// Separates stem from extension. Directories have no extension.
    static func splitExtension(_ name: String, isDir: Bool) -> (stem: String, ext: String?) {
        guard !isDir else { return (name, nil) }
        let nsName = name as NSString
        let ext = nsName.pathExtension
        guard !ext.isEmpty else { return (name, nil) }
        let stem = nsName.deletingPathExtension
        return (stem, ext)
    }

    /// Multi-step validation to determine if a stem is base64-encoded.
    static func isBase64Encoded(_ stem: String) -> Bool {
        // 1. Minimum 4 chars
        guard stem.count >= 4 else { return false }

        // 2. Only valid base64 characters
        let base64CharSet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        guard stem.unicodeScalars.allSatisfy({ base64CharSet.contains($0) }) else { return false }

        // 3. Padding only at end, max 2
        let paddingCount = stem.reversed().prefix(while: { $0 == "=" }).count
        guard paddingCount <= 2 else { return false }
        if paddingCount > 0 {
            let withoutTrailingPadding = stem.dropLast(paddingCount)
            guard !withoutTrailingPadding.contains("=") else { return false }
        }

        // 4. Length is multiple of 4 (standard padded base64)
        guard stem.count % 4 == 0 else { return false }

        // 5. Data(base64Encoded:) succeeds
        guard let data = Data(base64Encoded: stem) else { return false }

        // 6. Decoded bytes are valid UTF-8
        guard let decoded = String(data: data, encoding: .utf8) else { return false }

        // 7. Decoded string is non-empty and contains no control characters
        guard !decoded.isEmpty else { return false }
        let controlChars = CharacterSet.controlCharacters.subtracting(CharacterSet.whitespacesAndNewlines)
        guard decoded.unicodeScalars.allSatisfy({ !controlChars.contains($0) }) else { return false }

        return true
    }

    /// Decode if valid, else nil.
    static func decodeStem(_ stem: String) -> String? {
        guard isBase64Encoded(stem),
              let data = Data(base64Encoded: stem),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        return decoded
    }

    /// Encode to standard base64 (no line breaks).
    static func encodeStem(_ plainText: String) -> String {
        Data(plainText.utf8).base64EncodedString()
    }

    /// Split ext, decode stem if base64, reattach ext. Falls back to original name.
    static func displayName(for name: String, isDir: Bool) -> String {
        let (stem, ext) = splitExtension(name, isDir: isDir)
        guard let decoded = decodeStem(stem) else { return name }
        if let ext = ext {
            return "\(decoded).\(ext)"
        }
        return decoded
    }

    /// Split ext, encode stem, reattach ext. For create operations.
    static func encodedName(from displayName: String, isDir: Bool) -> String {
        let (stem, ext) = splitExtension(displayName, isDir: isDir)
        let encoded = encodeStem(stem)
        if let ext = ext {
            return "\(encoded).\(ext)"
        }
        return encoded
    }

    /// Only encodes if the original name was base64-encoded.
    /// Prevents accidentally encoding non-base64 files and double-encoding.
    static func remoteNameForRename(newDisplayName: String, originalRawName: String, isDir: Bool) -> String {
        let (originalStem, _) = splitExtension(originalRawName, isDir: isDir)
        guard isBase64Encoded(originalStem) else {
            // Original wasn't base64, return the new name as-is
            return newDisplayName
        }
        // Original was base64, encode the new display name
        return encodedName(from: newDisplayName, isDir: isDir)
    }
}
