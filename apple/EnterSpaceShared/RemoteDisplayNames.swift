//
//  RemoteDisplayNames.swift
//  Enter Space
//
//  Translation between internal rclone remote names and the names a user sees
//  for them in a filesystem listing.
//
//  Locally-backed remotes are stored device-scoped as `__device_<uuid>__<name>`
//  (see `DeviceIdentifier.prefix`), and a crypt remote layered on one inherits
//  the prefix. Every UI surface strips it — the File Provider extension via
//  `FileProviderItem.filename`, the app via `DeviceIdentifier.displayName` — but
//  the FSKit volume's root is built by the vfsbridge from the raw remote names,
//  so it showed `/Volumes/Enter Space/__device_A97A…__Securely-Encrypted`.
//
//  This file is deliberately dependency-free (Foundation only, no App Group,
//  no `DeviceIdentifier` singleton) because it is compiled into the
//  `EnterSpaceFSKit` extension as well as the app. It is the only
//  `EnterSpaceShared` file that target includes — see the pbxproj exception set.
//

import Foundation

nonisolated enum RemoteDisplayNames {
    /// Leading marker of a device-scoped remote name: `__device_<uuid>__<name>`.
    static let devicePrefixMarker = "__device_"

    /// Split a device-scoped remote name into its device id and display name.
    /// Returns nil for anything that is not `__device_<id>__<name>`.
    ///
    /// Same parse as `DeviceIdentifier.stripAnyDevicePrefix` (the closing `__`
    /// is the first one after the marker); `RemoteDisplayNamesTests` pins the two
    /// to each other.
    static func splitDevicePrefix(_ remoteName: String) -> (deviceID: String, name: String)? {
        guard remoteName.hasPrefix(devicePrefixMarker) else { return nil }
        let afterMarker = remoteName.index(remoteName.startIndex, offsetBy: devicePrefixMarker.count)
        guard let closing = remoteName.range(of: "__", range: afterMarker..<remoteName.endIndex) else {
            return nil
        }
        return (String(remoteName[afterMarker..<closing.lowerBound]),
                String(remoteName[closing.upperBound...]))
    }

    /// The remote's name with any `__device_<id>__` prefix removed.
    static func stripDevicePrefix(_ remoteName: String) -> String {
        splitDevicePrefix(remoteName)?.name ?? remoteName
    }

    /// A bijective internal ↔ display name table for one set of remotes.
    nonisolated struct Mapping: Equatable {
        /// internal remote name → name shown in the listing
        let displayByInternal: [String: String]
        /// name shown in the listing → internal remote name
        let internalByDisplay: [String: String]

        static let empty = Mapping(displayByInternal: [:], internalByDisplay: [:])

        /// The name to show for an internal remote name. Names the table does
        /// not know (e.g. a remote added since it was built) fall back to the
        /// stripped name — never worse than the raw prefix it replaces.
        func displayName(for internalName: String) -> String {
            displayByInternal[internalName] ?? RemoteDisplayNames.stripDevicePrefix(internalName)
        }

        /// The internal remote name for a name looked up in the listing, or nil
        /// if the name is not one this table shows.
        func internalName(for displayName: String) -> String? {
            internalByDisplay[displayName]
        }

        /// True when `name` is a raw internal name that the listing shows under
        /// a DIFFERENT name. Looking such a name up must fail: otherwise the same
        /// directory would be reachable under two names, and the kernel would
        /// cache two vnodes for one item.
        func isHiddenInternalName(_ name: String) -> Bool {
            if let shown = displayByInternal[name] { return shown != name }
            return false
        }
    }


    /// Build the display-name table for a set of internal remote names.
    ///
    /// Rules, chosen so the result is deterministic (independent of input
    /// order) and every display name is unique and a legal path component:
    ///   1. A remote without a device prefix keeps its own name — it is already
    ///      what the user named it, and it can never be renamed out of the way.
    ///   2. A device-scoped remote shows its stripped name (the name the app's
    ///      storage list shows), made folder-safe by `folderSafeName` — unless
    ///      that is empty / not a legal component, or is shared with another
    ///      remote.
    ///   3. On a clash, each clashing device-scoped remote is shown as
    ///      `<name> (<first 8 of device id>)`, which is what tells two Macs'
    ///      same-named folders apart.
    ///   4. If even that is taken, the raw internal name (unique by
    ///      construction), then `<name> (n)` as a last resort.
    static func mapping(for internalNames: [String]) -> Mapping {
        let names = Array(Set(internalNames)).sorted()
        var display: [String: String] = [:]
        var taken = Set<String>()

        // Rule 1: plain remotes whose name is already a legal folder name claim
        // it first. One that is not (it cannot be in practice — rclone refuses
        // `/` and `:` in a remote name) goes through the same path as a
        // device-scoped one, with its sanitised name as the base.
        var pending: [(internalName: String, deviceID: String?, base: String)] = []
        for n in names {
            if let split = splitDevicePrefix(n) {
                pending.append((n, split.deviceID, folderSafeName(split.name)))
            } else if isLegalComponent(n) && folderSafeName(n) == n {
                display[n] = n
                taken.insert(n)
            } else {
                pending.append((n, nil, folderSafeName(n)))
            }
        }

        // How many pending remotes want each base name.
        var demand: [String: Int] = [:]
        for p in pending { demand[p.base, default: 0] += 1 }

        for p in pending {
            var candidates: [String] = []
            if isLegalComponent(p.base) {
                if demand[p.base] == 1 && !taken.contains(p.base) {
                    candidates.append(p.base)
                }
                if let shortID = p.deviceID.map({ folderSafeName(String($0.prefix(8))) }),
                   !shortID.isEmpty {
                    candidates.append("\(p.base) (\(shortID))")
                }
            }
            candidates.append(p.internalName)

            let chosen: String
            if let free = candidates.first(where: { isLegalComponent($0) && !taken.contains($0) }) {
                chosen = free
            } else {
                let stem = isLegalComponent(p.base) ? p.base : folderSafeName(p.internalName)
                let safeStem = isLegalComponent(stem) ? stem : "Remote"
                var n = 2
                while taken.contains("\(safeStem) (\(n))") { n += 1 }
                chosen = "\(safeStem) (\(n))"
            }
            display[p.internalName] = chosen
            taken.insert(chosen)
        }

        var reverse: [String: String] = [:]
        for (internalName, shown) in display { reverse[shown] = internalName }
        return Mapping(displayByInternal: display, internalByDisplay: reverse)
    }

    /// A display name made safe to use as one folder name.
    ///
    /// `/` is the path separator, so it can never appear in a component. `:` is
    /// legal to POSIX but is how the Finder spells `/` (the two are swapped
    /// between the POSIX and Carbon layers), so a `:` would show up in Finder as
    /// a `/` the user never typed. Both become `-`. NUL and other control
    /// characters are dropped; surrounding whitespace is trimmed.
    static func folderSafeName(_ name: String) -> String {
        var out = ""
        out.unicodeScalars.reserveCapacity(name.unicodeScalars.count)
        for scalar in name.unicodeScalars {
            switch scalar {
            case "/", ":":
                out.unicodeScalars.append("-")
            default:
                if CharacterSet.controlCharacters.contains(scalar) { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Non-empty, no separator or NUL, not a self/parent link.
    static func isLegalComponent(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.contains("\0")
    }
}
