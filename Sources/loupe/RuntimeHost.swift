// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import AppKit

/// What every host launch gets from loupe: the injected runtime, its
/// environment, the network policy, and where its socket is.
enum RuntimeHost {
    /// A newer loupe brings a newer runtime; slots pick it up without a rebuild.
    static func refreshRuntime(_ slot: SlotRecord) throws {
        let runtime = try RuntimeBuild.dylib()
        let copy = "\(slot.dir)/LoupeRuntime.dylib"
        if mtime(copy) < mtime(runtime) || (try? FileManager.default.attributesOfItem(atPath: copy)[.size] as? Int) != (try? FileManager.default.attributesOfItem(atPath: runtime)[.size] as? Int) {
            try? FileManager.default.removeItem(atPath: copy)
            try FileManager.default.copyItem(atPath: runtime, toPath: copy)
        }
    }

    /// Environment every loupe launch gets: the runtime, where it listens,
    /// and the original bundle id. `LOUPE_HOST=1` tells app code it runs in a
    /// loupe render host (to skip analytics or sync, say), with no app edits.
    static func baseEnvironment(_ slot: SlotRecord) -> [String: String] {
        var env: [String: String] = ["LOUPE_HOST": "1", "LOUPE_SLOT_ID": slot.slotID, "LOUPE_SOCKET": slot.socket]
        // The device the canvas stands for, as UIDevice.model reports it.
        if let ws = try? Workspace.load(at: slot.worktree) { env["LOUPE_DEVICE_MODEL"] = ws.config.device == "ipad" ? "iPad" : "iPhone" }
        let runtime = "\(slot.dir)/LoupeRuntime.dylib"
        if exists(runtime) { env["DYLD_INSERT_LIBRARIES"] = runtime }
        if let original = try? String(contentsOfFile: "\(slot.dir)/original-id.txt", encoding: .utf8) {
            env["LOUPE_ORIGINAL_BUNDLE_ID"] = original
        }
        // Debug switches pass through to the host.
        for key in ["LOUPE_FRAMES_CLOCK", "LOUPE_FRAMES_SPEED", "LOUPE_FRAMES_REALTIME", "LOUPE_IOS_STYLE_PARTS", "LOUPE_DYNAMIC_TYPE", "LOUPE_PERMISSIONS"] {
            if let v = ProcessInfo.processInfo.environment[key] { env[key] = v }
        }
        // A Mac host gets a home of its own; a simulator app has its container.
        if slot.isSim { env["LOUPE_SIM"] = "1" } else {
            env.merge(Native.environment(slot)) { $1 }
            env.merge(IOSStylePack.environment()) { $1 }
        }
        if let ws = try? Workspace.load(at: slot.worktree), let network = networkPolicy(ws) {
            env["LOUPE_NETWORK"] = network
        }
        return env
    }

    /// The host's network policy, as LoupeRuntime reads it (Runtime/Network.swift):
    /// the starting mode (each render sends its own), the recordings folder,
    /// hosts that always go live, and stubs.
    static func networkPolicy(_ ws: Workspace) -> String? {
        let n = ws.config.network
        var stubs: [String: String] = [:]
        for (pattern, file) in n?.stub ?? [:] { stubs[pattern] = file.hasPrefix("/") ? file : "\(ws.root)/\(file)" }
        let policy: [String: Any] = ["mode": (try? ws.networkMode(nil)) ?? "replay", "dir": ws.networkDir,
                                     "allow": n?.allow ?? [], "stub": stubs]
        return (try? JSONSerialization.data(withJSONObject: policy, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Requests the host blocked that `loupe render` hasn't reported yet, as
    /// one line: per host, the first paths. Read from the host's log, so it
    /// works in the sandbox too.
    static func newlyBlocked(_ slot: SlotRecord) -> String? {
        let log = slot.hostLog
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return nil }
        let urls = text.split(separator: "\n").compactMap { line -> URL? in
            guard let r = line.range(of: "loupe-network: blocked ") else { return nil }
            return line[r.upperBound...].split(separator: " ", maxSplits: 1).last.flatMap { URL(string: String($0)) }
        }
        // Reported already: counted per log (a relaunch starts a new one).
        let seenPath = slot.hostLog + ".reported"
        let created = (try? FileManager.default.attributesOfItem(atPath: log))?[.creationDate] as? Date
        let stamp = "\(Int((created?.timeIntervalSince1970 ?? 0) * 1000))"
        let seen = (try? String(contentsOfFile: seenPath, encoding: .utf8))?.split(separator: " ").map(String.init) ?? []
        let already = seen.count == 2 && seen[0] == stamp ? Int(seen[1]) ?? 0 : 0
        guard urls.count > already else { return nil }
        try? "\(stamp) \(urls.count)".write(toFile: seenPath, atomically: true, encoding: .utf8)
        var byHost: [(host: String, paths: [String])] = []
        for u in urls.dropFirst(already) {
            let host = u.host ?? "?", path = u.path.isEmpty ? "/" : u.path
            if let i = byHost.firstIndex(where: { $0.host == host }) {
                if !byHost[i].paths.contains(path) { byHost[i].paths.append(path) }
            } else { byHost.append((host, [path])) }
        }
        let hosts = byHost.map { h in
            h.host + " (" + h.paths.prefix(3).joined(separator: ", ") + (h.paths.count > 3 ? ", +\(h.paths.count - 3)" : "") + ")"
        }
        let n = urls.count - already
        return "network: blocked \(n) request\(n == 1 ? "" : "s"): " + hosts.joined(separator: "; ")
            + "; network: block is on (.loupe.json \"network\")"
    }

    /// Any process of the slot, answering or not.
    static func hasProcess(_ slot: SlotRecord) -> Bool {
        if slot.isSim {
            // The app may run on loupe's simulator without a pid file of ours.
            guard let s = Simulator.loadState(), Simulator.state(s.udid) == "Booted" else { return false }
            return !Native.pids(slot).isEmpty || (try? Shell.run(["xcrun", "simctl", "spawn", s.udid, "launchctl", "list"]).out.contains(slot.slotID)) == true
        }
        return !Native.pids(slot).isEmpty || !NSRunningApplication.runningApplications(withBundleIdentifier: slot.slotID).isEmpty
    }

    /// Memory and CPU of the slot's process, for `loupe status`.
    static func usage(_ slot: SlotRecord) -> (mb: Double, cpu: Double)? {
        guard let pid = Native.pids(slot).first ?? NSRunningApplication.runningApplications(withBundleIdentifier: slot.slotID).first?.processIdentifier
        else { return nil }
        let out = (try? Shell.run(["/bin/ps", "-o", "rss=,%cpu=", "-p", String(pid)]).out) ?? ""
        let parts = out.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return (parts[0] / 1024, parts[1])
    }
}
