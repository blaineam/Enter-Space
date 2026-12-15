//
//  File.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation

protocol File {
    var path: String { get }
    var name: String { get }
    var isDir: Bool { get }
    var size: Int64 { get }
    var fileType: fileTypes { get }
    func delete(remote: String?, completion: @escaping (NSError?) -> Void)
    func rename(remote: String?, newName: String, completion: @escaping (NSError?) -> Void)
}

enum fileTypes: CodingKey, CaseIterable {
    case video
    case image
    case audio
    case document
    case directory
    case unknown
}

