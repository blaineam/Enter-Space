//
//  htpasswd.swift
//  EnterSpace
//
//  Created by Blaine Miller on 6/17/25.
//


import Foundation
// Assuming a Swift package for bcrypt hashing

/// Adds or updates a user/password pair in an .htpasswd file.
/// - Parameters:
///   - username: The username to add or update.
///   - password: The plain-text password to hash and store.
///   - filePath: The path to the .htpasswd file.
/// - Throws: An error if file operations or hashing fail.
func updateHtpasswdFile(_ username: String, _ password: String, _ filePath: String) throws {
    // Validate inputs
    guard !username.isEmpty, !password.isEmpty else {
        throw NSError(domain: "HtpasswdError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Username or password cannot be empty"])
    }
    
    // Generate bcrypt hash at MINIMUM cost (4). rclone bcrypt-verifies the
    // Authorization header on EVERY request to the loopback RC/serve server;
    // at the default cost 10 that's 1024 blowfish key expansions per request,
    // which dominated whole-app CPU during photo backups (thousands of
    // per-asset requests). The password is a machine-generated high-entropy
    // secret guarding 127.0.0.1 only — bcrypt's work factor exists to slow
    // guessing of weak human passwords and buys nothing here, so the minimum
    // (64× cheaper per verification) is the correct setting.
    guard let hashedPassword = try? Bcrypt.hash(password: password, cost: 4) else {
        throw NSError(domain: "HtpasswdError", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to hash password"])
    }
    
    // Prepare the new entry
    let newEntry = "\(username):\(hashedPassword)\n"
    var entries: [String] = []
    
    // Read existing file if it exists
    let fileURL = URL(fileURLWithPath: filePath)
    if FileManager.default.fileExists(atPath: filePath) {
        do {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            entries = content.components(separatedBy: .newlines).filter { !$0.isEmpty }
            
            // Update existing user or prepare to append
            if let index = entries.firstIndex(where: { $0.starts(with: "\(username):") }) {
                entries[index] = newEntry.trimmingCharacters(in: .newlines)
            } else {
                entries.append(newEntry.trimmingCharacters(in: .newlines))
            }
        } catch {
            throw NSError(domain: "HtpasswdError", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to read .htpasswd file: \(error)"])
        }
    } else {
        // File doesn't exist, create new entry
        entries.append(newEntry.trimmingCharacters(in: .newlines))
    }
    
    // Write updated content back to file
    let updatedContent = entries.joined(separator: "\n") + "\n"
    do {
        try updatedContent.write(to: fileURL, atomically: true, encoding: .utf8)
        // Restrict htpasswd to owner-only (contains bcrypt hashes)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
    } catch {
        throw NSError(domain: "HtpasswdError", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to write to .htpasswd file: \(error)"])
    }
}
