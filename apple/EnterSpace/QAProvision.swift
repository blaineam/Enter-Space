//
//  QAProvision.swift
//  EnterSpace (macOS, DEBUG + ES_FSKIT_TEST only)
//
//  Lets the QA harnesses (Scripts/fskit-tests/run.mjs, Scripts/fpe-tests/run.mjs)
//  point the isolated "Enter Space FSKit Test" variant at their loopback
//  `rclone serve webdav` backends WITHOUT touching the variant's App Group
//  container from outside.
//
//  Why: since macOS 15 another app's group container is protected — a harness
//  writing ~/Library/Group Containers/group.com.blainemiller.ReSpace.fskittest
//  gets EPERM, or makes the owner approve "access data from other apps" for
//  his terminal, which he will not do (and should not have to). The variant
//  owns that container, so the harness hands it the spec on the command line
//  and the variant writes its own config:
//
//    -ESQAProvision <base64 JSON {"remotes":[{"name","url"}],"fskit":[…],"fpe":[…]}>
//      a remote may instead be {"name","type":"sftp","host","port","user","pass"}
//      or {"name","type":"crypt","remote","pass","pass2","filenames"} (both passwords obscured)
//      (pass already obscured, as `rclone obscure` prints it), and "streaming":[…] names the
//      remotes whose FSKit writes stream straight to the remote (FSKitStreamingWrites)
//    -ESQARestore        strip every harness remote, then exit (no UI)
//
//  Only remote names starting with `fskittest_` / `fpetest_` are ever written or
//  removed; anything else in the variant's config is left exactly as it was.
//  Never compiled into a shipping build.
//

#if os(macOS) && DEBUG && ES_FSKIT_TEST
import Foundation

enum QAProvision {
    struct Spec: Codable {
        struct Remote: Codable {
            let name: String
            // webdav (the default): url. sftp: host, port, user, pass.
            var type: String? = nil
            var url: String? = nil
            var host: String? = nil
            var port: Int? = nil
            var user: String? = nil
            var pass: String? = nil
            // crypt: `remote` is the wrapped remote ("fpetest_sftp:crypt"), `pass` / `pass2` are
            // obscured, `filenames` is rclone's filename_encryption (default standard).
            var remote: String? = nil
            var pass2: String? = nil
            var filenames: String? = nil

            /// The rclone.conf section for this remote.
            var section: String {
                switch type ?? "webdav" {
                case "sftp":
                    return "\n[\(name)]\ntype = sftp\nhost = \(host ?? "127.0.0.1")\nport = \(port ?? 22)\n"
                        + "user = \(user ?? "")\npass = \(pass ?? "")\nknown_hosts_file = none\nshell_type = none\n"
                case "crypt":
                    return "\n[\(name)]\ntype = crypt\nremote = \(remote ?? "")\n"
                        + "filename_encryption = \(filenames ?? "standard")\ndirectory_name_encryption = true\n"
                        + "password = \(pass ?? "")\npassword2 = \(pass2 ?? "")\n"
                default:
                    return "\n[\(name)]\ntype = webdav\nurl = \(url ?? "")\nvendor = other\n"
                }
            }
        }
        let remotes: [Remote]
        let fskit: [String]
        let fpe: [String]
        /// Remotes whose FSKit writes stream straight to the remote (off for the rest).
        var streaming: [String]? = nil
    }

    static let harnessPrefixes = ["fskittest_", "fpetest_"]
    static func isHarnessRemote(_ name: String) -> Bool { harnessPrefixes.contains { name.hasPrefix($0) } }

    /// Runs first thing in `EnterSpaceApp.init`, before anything reads the config.
    static func applyFromLaunchArguments() {
        let args = CommandLine.arguments
        if args.contains("-ESQARestore") {
            apply(Spec(remotes: [], fskit: [], fpe: []), label: "restore")
            if let i = args.firstIndex(of: "-ESQACoverageURL"), i + 1 < args.count,
               let url = URL(string: args[i + 1]), url.host == "127.0.0.1" {
                shipCoverage(to: url)
            }
            exit(0)
        }
        guard let i = args.firstIndex(of: "-ESQAProvision"), i + 1 < args.count,
              let data = Data(base64Encoded: args[i + 1]),
              let spec = try? JSONDecoder().decode(Spec.self, from: data) else { return }
        apply(spec, label: "provision")
    }

    static func apply(_ spec: Spec, label: String) {
        guard spec.remotes.allSatisfy({ isHarnessRemote($0.name) }),
              (spec.fskit + spec.fpe + (spec.streaming ?? [])).allSatisfy(isHarnessRemote) else {
            fputs("[QAProvision] refusing: only fskittest_/fpetest_ remotes may be provisioned\n", stderr)
            exit(70)
        }
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            fputs("[QAProvision] no App Group container for \(ESAppGroup.id)\n", stderr)
            exit(71)
        }
        let conf = group.appendingPathComponent("rclone.conf")
        let genURL = group.appendingPathComponent("rclone.conf.gen")
        let tombURL = group.appendingPathComponent("rclone.conf.tombstones")

        // rclone.conf: drop every harness section, append this run's.
        var text = (try? String(contentsOf: conf, encoding: .utf8)) ?? ""
        let previous = harnessSections(in: text)
        text = stripHarnessSections(text)
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        for r in spec.remotes {
            text += r.section
        }
        try? text.write(to: conf, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: conf.path)

        // Generation: wall-clock seconds, so this disk tier beats any older
        // tier (Keychain) in the newest-wins merge — see run.mjs provision().
        let oldGen = Int64((try? String(contentsOf: genURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        let gen = max(oldGen + 1000, Int64(Date().timeIntervalSince1970))
        try? String(gen).write(to: genURL, atomically: true, encoding: .utf8)

        // Tombstones: present for this run's remotes, DELETED for harness
        // remotes that are going away (absence is not deletion to the merge).
        var tomb = ((try? Data(contentsOf: tombURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }) ?? [:]
        let current = Set(spec.remotes.map(\.name))
        for name in Set(previous).union(tomb.keys.filter(isHarnessRemote)) where !current.contains(name) {
            tomb[name] = ["d": true, "g": gen]
        }
        for name in current { tomb[name] = ["d": false, "g": gen] }
        if let data = try? JSONSerialization.data(withJSONObject: tomb) { try? data.write(to: tombURL) }

        // Which remotes get an FSKit volume / a File Provider folder.
        let keep = SharedData.remoteFilesystemConfigs.filter { !isHarnessRemote($0.remoteName) }
        SharedData.remoteFilesystemConfigs = keep
            + spec.fskit.map { RemoteFilesystemIntegrationConfig(remoteName: $0, mode: spec.fpe.contains($0) ? .both : .fskit) }
            + spec.fpe.filter { !spec.fskit.contains($0) }.map { RemoteFilesystemIntegrationConfig(remoteName: $0, mode: .fpe) }
        SharedData.enabledRemotes = SharedData.enabledRemotes.filter { !isHarnessRemote($0) } + spec.fpe

        // Streaming writes: stored only. The launch mount pushes each remote's
        // choice to the bridge before starting it (FSKitStreamingWrites.pushToBridge).
        for name in Set(previous).union(current) {
            FSKitStreamingWrites.store(spec.streaming?.contains(name) == true, for: name)
        }

        // rclone's VFS cache is keyed by remote NAME; every run reuses the names
        // against a fresh backend, so a previous run's cache must not survive.
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            for sub in ["rclone/vfs", "rclone/vfsMeta"] {
                for name in Set(previous).union(current) {
                    try? FileManager.default.removeItem(at: caches.appendingPathComponent(sub).appendingPathComponent(name))
                }
            }
        }
        SharedData.defaultsGroup?.synchronize()
        fputs("[QAProvision] \(label): remotes=\(current.sorted()) fskit=\(spec.fskit) fpe=\(spec.fpe) streaming=\(spec.streaming ?? []) gen=\(gen)\n", stderr)
    }

    /// Instrumented extensions (ES_VARIANT_COVERAGE=1) leave `.profraw` files
    /// in the App Group's qa-coverage/ folder; the harness may not read that
    /// container, so they are POSTed to its loopback receiver and removed.
    static func shipCoverage(to base: URL) {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return }
        let dir = group.appendingPathComponent("qa-coverage", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "profraw" {
            guard let data = try? Data(contentsOf: file) else { continue }
            var request = URLRequest(url: base.appendingPathComponent(file.lastPathComponent))
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            let done = DispatchSemaphore(value: 0)
            var sent = false
            URLSession.shared.uploadTask(with: request, from: data) { _, response, _ in
                sent = (response as? HTTPURLResponse)?.statusCode == 200
                done.signal()
            }.resume()
            _ = done.wait(timeout: .now() + 25)
            if sent { try? FileManager.default.removeItem(at: file) }
        }
    }

    static func harnessSections(in text: String) -> [String] {
        text.split(separator: "\n").compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("["), t.hasSuffix("]") else { return nil }
            let name = String(t.dropFirst().dropLast())
            return isHarnessRemote(name) ? name : nil
        }
    }

    static func stripHarnessSections(_ text: String) -> String {
        var out: [Substring] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("["), t.hasSuffix("]") {
                skipping = isHarnessRemote(String(t.dropFirst().dropLast()))
            }
            if !skipping { out.append(line) }
        }
        var result = out.joined(separator: "\n")
        while result.hasSuffix("\n\n") { result.removeLast() }
        return result
    }
}
#endif
