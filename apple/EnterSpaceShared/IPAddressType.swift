import SwiftUI
import Network
import SystemConfiguration.CaptiveNetwork
import Security

extension String {
    enum IPAddressType {
        case ipv4
        case ipv6
        case both
    }
    
    static func getLocalIPAddress(type: IPAddressType = .both) -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        guard let firstAddr = ifaddr else { return nil }
        for ifptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let interface = ifptr.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            
            if (type == .ipv4 && addrFamily == UInt8(AF_INET)) ||
               (type == .ipv6 && addrFamily == UInt8(AF_INET6)) ||
               (type == .both && (addrFamily == UInt8(AF_INET) || addrFamily == UInt8(AF_INET6))) {
                
                let name = String(cString: interface.ifa_name)
                if name == "en0" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(interface.ifa_addr,
                              socklen_t(interface.ifa_addr.pointee.sa_len),
                              &hostname,
                              socklen_t(hostname.count),
                              nil,
                              socklen_t(0),
                              NI_NUMERICHOST)
                    address = String(cString: hostname)
                    
                    if addrFamily == UInt8(AF_INET6) {
                        if !address!.hasPrefix("fe80::") {
                            break
                        }
                    } else {
                        break
                    }
                }
            }
        }
        freeifaddrs(ifaddr)
        return address
    }
}

extension String {
    static func generateRandomPassword(length: Int = 12,
                                    includeUppercase: Bool = true,
                                    includeLowercase: Bool = true,
                                    includeNumbers: Bool = true,
                                    includeSymbols: Bool = true) -> String {
        guard length > 0 else { return "" }
        let uppercaseLetters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let lowercaseLetters = "abcdefghijklmnopqrstuvwxyz"
        let numbers = "0123456789"
        let symbols = "!@#$%^&*()_+-=[]{}|;:,.<>?"
        var characterSet = ""
        if includeUppercase { characterSet += uppercaseLetters }
        if includeLowercase { characterSet += lowercaseLetters }
        if includeNumbers { characterSet += numbers }
        if includeSymbols { characterSet += symbols }
        guard !characterSet.isEmpty else { return "" }
        let characters = Array(characterSet)
        // Use rejection sampling to avoid modulo bias
        let charCount = characters.count
        let limit = 256 - (256 % charCount) // largest multiple of charCount <= 256
        var password = ""
        while password.count < length {
            var byte: UInt8 = 0
            _ = SecRandomCopyBytes(kSecRandomDefault, 1, &byte)
            if Int(byte) < limit {
                password.append(characters[Int(byte) % charCount])
            }
        }
        return password
    }
}
