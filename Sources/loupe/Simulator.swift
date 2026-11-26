// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import Foundation

/// loupe's one iOS Simulator device, shared by every app, worktree and agent
/// on this Mac. Rules (the owner's): exactly one device, named "loupe",
/// created once and reused; never a second one; never boot, shut down, erase
/// or install onto any other simulator; every create, boot and shutdown under
/// one machine-wide lock; booted headless (`simctl boot`, never Simulator.app);
/// shut down after it has been idle a while (20 min by default).
///
/// Its UDID is kept in ~/Library/Caches/loupe/sim.json. Apps share the device
/// as separate processes; each worktree's copy of an app is installed under
/// its own bundle id (the slot), so two worktrees of one app run side by side.
enum Simulator {
    static let deviceName = "loupe"
    static var statePath: String { "\(Paths.cache)/sim.json" }
    static var usedPath: String { "\(Paths.cache)/sim-used" }

    struct State: Codable {
        var udid: String
        var runtime: String
        var deviceType: String
        var created: Date
        var idleMinutes: Int?
    }

    // MARK: - simctl

    @discardableResult
    static func simctl(_ args: [String], what: String? = nil) throws -> String {
        try Shell.check(["xcrun", "simctl"] + args, what: what ?? "simctl \(args.first ?? "")", stdoutOnly: true)
    }

    private static func json(_ args: [String]) -> [String: Any] {
        guard let out = try? simctl(args + ["-j"]),
              let o = try? JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any] else { return [:] }
        return o
    }

    /// The newest available iOS runtime: (identifier, version).
    static func latestRuntime() -> (id: String, version: String)? {
        let runtimes = json(["list", "runtimes"])["runtimes"] as? [[String: Any]] ?? []
        return runtimes.filter { $0["isAvailable"] as? Bool == true && ($0["platform"] as? String ?? $0["name"] as? String ?? "").contains("iOS") }
            .compactMap { r -> (String, String)? in
                guard let id = r["identifier"] as? String, let v = r["version"] as? String else { return nil }
                return (id, v)
            }
            .max { $0.1.compare($1.1, options: .numeric) == .orderedAscending }
    }

    nonisolated(unsafe) private static var runtimeCache: Bool?
    /// Whether an iOS simulator runtime is installed (asked once an hour: every
    /// command decides its default backend with it).
    static var runtimeAvailable: Bool {
        if let r = runtimeCache { return r }
        let cache = "\(Paths.cache)/sim-runtime"
        if Date().timeIntervalSinceReferenceDate - mtime(cache) < 3600, let v = try? String(contentsOfFile: cache, encoding: .utf8) {
            runtimeCache = v == "1"
            return v == "1"
        }
        let r = latestRuntime() != nil
        try? mkdirp(Paths.cache)
        try? (r ? "1" : "0").write(toFile: cache, atomically: true, encoding: .utf8)
        runtimeCache = r
        return r
    }

    /// The newest "iPhone NN Pro" device type the runtime supports.
    static func deviceType(runtime: String) throws -> String {
        let r = (json(["list", "runtimes"])["runtimes"] as? [[String: Any]] ?? []).first { $0["identifier"] as? String == runtime }
        let supported = (r?["supportedDeviceTypes"] as? [[String: Any]] ?? []).compactMap { t -> (String, String)? in
            guard let name = t["name"] as? String, let id = t["identifier"] as? String else { return nil }
            return (name, id)
        }
        let pros = supported.filter { $0.0.range(of: #"^iPhone \d+ Pro$"#, options: .regularExpression) != nil }
        guard let best = pros.max(by: { $0.0.compare($1.0, options: .numeric) == .orderedAscending }) ?? supported.first(where: { $0.0.hasPrefix("iPhone") }) else {
            throw LoupeError("the iOS runtime \(runtime) supports no iPhone device type")
        }
        return best.1
    }

    /// Every device simctl knows: udid -> (name, state).
    static func devices() -> [String: (name: String, state: String, type: String)] {
        var out: [String: (String, String, String)] = [:]
        for (_, list) in json(["list", "devices"])["devices"] as? [String: [[String: Any]]] ?? [:] {
            for d in list {
                if let udid = d["udid"] as? String {
                    out[udid] = (d["name"] as? String ?? "?", d["state"] as? String ?? "?", d["deviceTypeIdentifier"] as? String ?? "?")
                }
            }
        }
        return out
    }

    static func loadState() -> State? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return FileManager.default.contents(atPath: statePath).flatMap { try? dec.decode(State.self, from: $0) }
    }

    private static func save(_ s: State) throws {
        try mkdirp(Paths.cache)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(s).write(to: URL(fileURLWithPath: statePath), options: .atomic)
    }

    // MARK: - The device

    /// loupe's device, created once (under the lock) when there is none.
    static func device() throws -> String {
        try withLock("simctl") {
            let all = devices()
            if var s = loadState(), let d = all[s.udid], d.name == deviceName {
                if s.deviceType == "?" { s.deviceType = d.type; try? save(s) }
                return s.udid
            }
            // sim.json was lost: a device named "loupe" is loupe's own.
            if let (udid, d) = all.first(where: { $0.value.name == deviceName }) {
                let runtime = latestRuntime()?.id ?? "?"
                try save(State(udid: udid, runtime: runtime, deviceType: d.type, created: Date()))
                return udid
            }
            guard let runtime = latestRuntime() else {
                throw LoupeError("no iOS Simulator runtime is installed (Xcode > Settings > Components); use --backend mac")
            }
            let type = try deviceType(runtime: runtime.id)
            Log.step("creating loupe's simulator (\(type.split(separator: ".").last ?? ""), iOS \(runtime.version)); every app and agent shares it")
            let udid = try simctl(["create", deviceName, type, runtime.id], what: "simctl create").trimmingCharacters(in: .whitespacesAndNewlines)
            try save(State(udid: udid, runtime: runtime.id, deviceType: type, created: Date()))
            return udid
        }
    }

    static func state(_ udid: String) -> String { devices()[udid]?.state ?? "missing" }

    /// Boots loupe's device headless if it isn't booted, and waits for it.
    @discardableResult
    static func boot(idleMinutes: Int? = nil) throws -> String {
        let udid = try device()
        touch()
        if state(udid) != "Booted" {
            try withLock("simctl") {
                guard state(udid) != "Booted" else { return }
                let t = now()
                Log.step("booting loupe's simulator (headless)")
                let r = try Shell.run(["xcrun", "simctl", "boot", udid])
                if r.code != 0, !r.out.contains("current state: Booted") { throw LoupeError("simctl boot failed: \(r.out.suffix(400))") }
                try simctl(["bootstatus", udid], what: "simctl bootstatus")
                Log.step("simulator booted in \(secs(t))")
            }
        }
        if var s = loadState(), let idleMinutes, s.idleMinutes != idleMinutes { s.idleMinutes = idleMinutes; try? save(s) }
        startWatchdog()
        return udid
    }

    static func shutdown() throws {
        guard let s = loadState(), devices()[s.udid]?.name == deviceName else { print("loupe has no simulator yet"); return }
        try withLock("simctl") {
            if state(s.udid) == "Booted" {
                let r = try Shell.run(["xcrun", "simctl", "shutdown", s.udid])
                if r.code != 0, !r.out.contains("current state: Shutdown") { throw LoupeError("simctl shutdown failed: \(r.out.suffix(400))") }
            }
        }
        // Hosts on it are gone: forget their pid files and sockets.
        for slot in GlobalState.load().slots where slot.backend == Backend.sim.rawValue {
            try? FileManager.default.removeItem(atPath: "\(slot.dir)/hosts")
        }
    }

    /// Erases loupe's own device (never another): its apps and data go.
    static func reset() throws {
        guard let s = loadState(), devices()[s.udid]?.name == deviceName else { print("loupe has no simulator yet"); return }
        try shutdown()
        try withLock("simctl") { try simctl(["erase", s.udid], what: "simctl erase") }
        // Every slot must install again.
        for slot in GlobalState.load().slots where slot.backend == Backend.sim.rawValue {
            try? FileManager.default.removeItem(atPath: SimHost.marker(slot))
        }
    }

    static func touch() {
        try? mkdirp(Paths.cache)
        FileManager.default.createFile(atPath: usedPath, contents: nil)
    }

    static var idleMinutes: Int {
        ProcessInfo.processInfo.environment["LOUPE_SIM_IDLE_MINUTES"].flatMap(Int.init) ?? loadState()?.idleMinutes ?? 20
    }

    /// Memory of the booted device's processes (launchd_sim and its children), in MB.
    static func memoryMB(_ udid: String) -> Int? {
        guard let out = try? Shell.run(["/bin/ps", "-axo", "pid=,ppid=,rss=,command="]).out else { return nil }
        var children: [Int: [Int]] = [:], rss: [Int: Int] = [:], root: Int?
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = Int(parts[0]), let ppid = Int(parts[1]), let kb = Int(parts[2]) else { continue }
            children[ppid, default: []].append(pid)
            rss[pid] = kb
            if parts[3].contains("launchd_sim"), parts[3].contains(udid) { root = pid }
        }
        guard let root else { return nil }
        var total = 0, stack = [root], pids: [Int] = []
        while let p = stack.popLast() { total += rss[p] ?? 0; pids.append(p); stack += children[p] ?? [] }
        // footprint(1) counts dirty memory without double-counting shared pages; RSS overcounts.
        if let f = try? Shell.run(["/usr/bin/footprint"] + pids.flatMap { ["-p", String($0)] }, stdoutOnly: true).out,
           let line = f.split(separator: "\n").first(where: { $0.contains("Summary Footprint") }),
           let mb = line.split(separator: " ").compactMap({ Double($0) }).first {
            return Int(mb)
        }
        return total / 1024
    }

    // MARK: - Idle shutdown

    static var watchdogLock: String { "\(Paths.locks)/sim-watchdog.lock" }

    /// A detached `loupe sim watchdog` (not a service: it exits once the
    /// device is down), unless one runs already.
    static func startWatchdog() {
        try? mkdirp(Paths.locks)
        let fd = open(watchdogLock, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }   // one is running
        flock(fd, LOCK_UN)
        guard let exe = Bundle.main.executablePath else { return }
        _ = try? Native.spawn(exe, args: ["sim", "watchdog"], env: ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("LOUPE_") || ["PATH", "HOME", "USER", "DEVELOPER_DIR"].contains($0.key) },
                              log: "\(Paths.cache)/sim-watchdog.log")
    }

    /// Shuts loupe's device down after `idleMinutes` without a loupe command.
    static func watchdog() {
        let fd = open(watchdogLock, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        while true {
            Thread.sleep(forTimeInterval: 30)
            guard let s = loadState(), state(s.udid) == "Booted" else { return }
            let idle = Date().timeIntervalSinceReferenceDate - mtime(usedPath)
            if idle > Double(idleMinutes * 60) {
                Log.info("\(Date()): loupe's simulator idle for \(Int(idle / 60)) min; shutting it down")
                try? shutdown()
                return
            }
        }
    }
}

/// A slot's app in loupe's simulator: built for iphonesimulator, cloned into
/// the slot under the slot's bundle id, installed on the device, launched
/// with LoupeRuntime injected (SIMCTL_CHILD_DYLD_INSERT_LIBRARIES).
enum SimHost {
    static func appDir(_ slot: SlotRecord) -> String { "\(slot.dir)/Sim" }
    static func marker(_ slot: SlotRecord) -> String { "\(appDir(slot))/.installed" }
    static func isPrepared(_ slot: SlotRecord) -> Bool { exists(marker(slot)) }

    static func app(_ slot: SlotRecord) throws -> String {
        let dir = appDir(slot)
        guard let app = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.first(where: { $0.hasSuffix(".app") }) else {
            throw LoupeError("\(slot.slotID) is not prepared for the simulator; run `loupe up`")
        }
        return "\(dir)/\(app)"
    }

    static func prepare(_ slot: SlotRecord, ws: Workspace, settings: Workspace.Settings, embedded: Bool) throws {
        let t = now()
        let fm = FileManager.default
        Slots.stop(slot)
        let dir = appDir(slot)
        try? fm.removeItem(atPath: dir)
        try mkdirp(dir)
        let app = "\(dir)/\(settings.wrapperName)"
        try cloneWritable("\(ws.productsIphoneos)/\(settings.wrapperName)", to: app, what: "clone app")
        for bundle in Slots.embeddedBundles(in: app) {
            if embedded { try Slots.reidentify("\(bundle)/Info.plist", from: settings.bundleID, to: slot.slotID) }
            else { try? fm.removeItem(atPath: bundle) }
        }
        let info = "\(app)/Info.plist"
        guard let data = fm.contents(atPath: info),
              var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw LoupeError("could not read \(info)")
        }
        plist["CFBundleIdentifier"] = slot.slotID
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: URL(fileURLWithPath: info))
        // Built unsigned: signed ad hoc, nested code first.
        try Native.signInsideOut(MachO.binaries(in: app))
        let udid = try Simulator.boot(idleMinutes: ws.config.simIdleMinutes)
        try Simulator.simctl(["install", udid, app], what: "simctl install")
        try settings.bundleID.write(toFile: "\(slot.dir)/original-id.txt", atomically: true, encoding: .utf8)
        fm.createFile(atPath: marker(slot), contents: nil)
        Log.step("slot \(slot.slotID) installed in loupe's simulator in \(secs(t))")
    }

    /// Launches the slot's app on the device; returns its pid. One process per
    /// bundle id there: a host for another language is replaced.
    static func launch(_ slot: SlotRecord, env: [String: String], args: [String], log: String) throws -> pid_t {
        let udid = try Simulator.boot()
        try? FileManager.default.removeItem(atPath: log)
        try mkdirp((log as NSString).deletingLastPathComponent)
        var childEnv: [String: String] = [:]
        for (k, v) in env { childEnv["SIMCTL_CHILD_\(k)"] = v }
        let cmd = ["xcrun", "simctl", "launch", "--terminate-running-process", "--stdout=\(log)", "--stderr=\(log)", udid, slot.slotID] + args
        let r = try Shell.run(cmd, env: childEnv, stdoutOnly: true)
        guard r.code == 0, let pid = r.out.split(separator: ":").last.flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else {
            throw LoupeError("simctl launch \(slot.slotID) failed: \(r.out.suffix(300))")
        }
        let hosts = "\(slot.dir)/hosts"
        try? FileManager.default.removeItem(atPath: hosts)   // the previous language's host is gone
        try mkdirp(hosts)
        try "\(pid)".write(toFile: Native.pidFile(slot), atomically: true, encoding: .utf8)
        return pid
    }

    static func terminate(_ slot: SlotRecord) {
        guard let s = Simulator.loadState(), Simulator.state(s.udid) == "Booted" else { return }
        _ = try? Shell.run(["xcrun", "simctl", "terminate", s.udid, slot.slotID])
        if slot.locale != nil { try? FileManager.default.removeItem(atPath: slot.socket) }
        if let pid = Native.pid(slot) ?? (slot.locale == nil ? Native.pids(slot).first : nil) {
            for _ in 0..<30 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.05) }
        }
    }
}
