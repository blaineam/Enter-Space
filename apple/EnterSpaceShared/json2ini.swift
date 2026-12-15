//
//  json2ini.swift
//  EnterSpace
//
//  Created by Blaine Miller on 6/18/25.
//


import Foundation

/// Sanitize an INI section name or key by removing characters that could inject structure.
private func sanitizeIniToken(_ token: String) -> String {
    token.replacingOccurrences(of: "[", with: "_")
         .replacingOccurrences(of: "]", with: "_")
         .replacingOccurrences(of: "\n", with: "")
         .replacingOccurrences(of: "\r", with: "")
         .replacingOccurrences(of: "=", with: "_")
}

func jsonToIni(jsonString: String) -> String? {
    // Convert JSON string to dictionary
    guard let data = jsonString.data(using: .utf8),
          let jsonObject = try? JSONSerialization.jsonObject(with: data),
          let jsonDict = jsonObject as? [String: Any] else {
        return nil
    }

    var iniString = ""

    // Process top-level sections
    for (section, value) in jsonDict {
        let safeSection = sanitizeIniToken(section)
        // Add section header
        iniString += "[\(safeSection)]\n"

        // Handle different value types
        switch value {
        case let nestedDict as [String: Any]:
            // Process nested dictionary as key-value pairs
            for (key, val) in nestedDict {
                let safeKey = sanitizeIniToken(key)
                let formattedValue = formatValue(val)
                iniString += "\(safeKey)=\(formattedValue)\n"
            }
        case let array as [Any]:
            // Process array values
            for (index, val) in array.enumerated() {
                let formattedValue = formatValue(val)
                iniString += "\(safeSection)_\(index)=\(formattedValue)\n"
            }
        default:
            // Process single value
            let formattedValue = formatValue(value)
            iniString += "\(safeSection)=\(formattedValue)\n"
        }

        iniString += "\n" // Add blank line between sections
    }

    // Remove trailing newline if present
    return iniString.trimmingCharacters(in: .newlines)
}

// Helper function to format values for INI
private func formatValue(_ value: Any) -> String {
    switch value {
    case let stringValue as String:
        // Strip newlines from values to prevent INI injection
        let safeValue = stringValue
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        // Check if this is a JSON object (like OAuth tokens) - don't triple-quote these
        let trimmed = safeValue.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            return safeValue
        }
        // Quote strings that contain spaces or special characters (like file paths)
        // Include colon (:) because rclone interprets it as remote separator
        // Include forward slash (/) to properly quote local filesystem paths
        if safeValue.contains(" ") || safeValue.contains("=") || safeValue.contains(":") || safeValue.contains("/") {
            // Strip all double-quote characters to prevent triple-quote escape
            let stripped = safeValue.replacingOccurrences(of: "\"", with: "")
            return "\"\"\"\(stripped)\"\"\""
        }
        return safeValue
    case let boolValue as Bool:
        return boolValue ? "true" : "false"
    case let number as NSNumber:
        return number.stringValue
    case let array as [Any]:
        return array.map { formatValue($0) }.joined(separator: ",")
    case let dict as [String: Any]:
        // Convert nested dictionary to JSON string
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let jsonString = String(data: data, encoding: .utf8) {
            return jsonString
        }
        return String(describing: dict)
    default:
        return String(describing: value)
    }
}
