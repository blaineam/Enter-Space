//
//  RemoteList.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/26/25.
//

import Foundation

struct RemoteList: Decodable {

    var remotes: [Remote]
    
    struct CodingKeys: CodingKey {
        var stringValue: String
        var intValue: Int?
        
        init?(stringValue: String) {
            self.stringValue = stringValue
        }
        
        init?(intValue: Int) {
            self.intValue = intValue
            self.stringValue = String(intValue)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        var remotes = [Remote]()
        for key in container.allKeys {
            if let remote = try? container.decode(Remote.self, forKey: key) {
                var rm = remote
                let remoteName = key.stringValue

                // Filter out device-specific local folder bookmarks that don't belong to this device
                if DeviceIdentifier.isDeviceSpecificRemote(remoteName) {
                    // Only include if it belongs to this device
                    if DeviceIdentifier.shared.belongsToThisDevice(remoteName) {
                        rm.name = remoteName
                        remotes.append(rm)
                    }
                    // Skip remotes that belong to other devices
                } else {
                    // Include all non-device-specific remotes
                    rm.name = remoteName
                    remotes.append(rm)
                }
            }
        }
        self.remotes = remotes.sorted(by: { $0.name! < $1.name! })
    }
}

