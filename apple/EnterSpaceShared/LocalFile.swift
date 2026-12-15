//
//  LocalFile.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation

struct LocalFile : File {
    func delete(remote: String?, completion: @escaping (NSError?) -> Void) {
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: self.path, isDirectory: self.isDir))
        } catch let error as NSError {
            completion(error)
        }
        completion(nil)
    }
    
    func rename(remote: String?, newName: String, completion: @escaping (NSError?) -> Void) {
        do {
            let f = URL(fileURLWithPath: self.path, isDirectory: self.isDir)
            try FileManager.default.moveItem(at: f, to: f.deletingLastPathComponent().appendingPathComponent(newName, isDirectory: self.isDir))
        } catch let error as NSError {
            completion(error)
        }
        completion(nil)
    }
    
    var isDir: Bool
    let path: String
    let name: String
    let size: Int64
    
    var fileType: fileTypes {
        URL(string: path)?.fileType ?? .unknown
    }
    
    init(file: URL) {
        self.isDir = file.hasDirectoryPath
        self.name = file.lastPathComponent
        self.path = file.path
        if !isDir {
            let attributes = try? file.resourceValues(forKeys:[.fileSizeKey])
            self.size = Int64(attributes?.fileSize ?? -1)
        } else {
            self.size = -1
        }
        
    }
}
