// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import AppKit

/// A slot is one prepared copy of the app under its own bundle id
/// (<bundle id>.loupe<N>), so several agents can each run a render host of the
/// same app at once (macOS runs one instance per bundle id).
enum Slots {

    static func prepare(_ slot: SlotRecord, ws: Workspace, settings: Workspace.Settings, embedded: Bool = true) throws {
        if slot.isSim { return try SimHost.prepare(slot, ws: ws, settings: settings, embedded: embedded) }
        try Native.prepare(slot, ws: ws, settings: settings, embedded: embedded)
    }

    /// App extensions and watch apps (with their own extensions).
    static func embeddedBundles(in app: String) -> [String] {
        var found: [String] = []
        guard let e = FileManager.default.enumerator(atPath: app) else { return [] }
        while let rel = e.nextObject() as? String {
            let ext = (rel as NSString).pathExtension
            if ["appex", "app"].contains(ext) { found.append("\(app)/\(rel)") }
        }
        return found.sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
    }

    /// Rewrites every id in a nested bundle's Info.plist that is the app's id or
    /// within it (CFBundleIdentifier, WKCompanionAppBundleIdentifier, ...).
    static func reidentify(_ infoPlist: String, from old: String, to new: String) throws {
        guard let d = FileManager.default.contents(atPath: infoPlist),
              let plist = try PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return }
        func map(_ v: Any) -> Any {
            if let s = v as? String, s == old || s.hasPrefix(old + ".") { return new + s.dropFirst(old.count) }
            if let a = v as? [Any] { return a.map(map) }
            if let dict = v as? [String: Any] { return dict.mapValues(map) }
            return v
        }
        let out = try PropertyListSerialization.data(fromPropertyList: map(plist), format: .binary, options: 0)
        try out.write(to: URL(fileURLWithPath: infoPlist))
    }

    /// Hosts of one slot kept running at once (one per language).
    static let maxHosts = 2

    /// Launches the slot's host for `slot.locale` (the workspace's language
    /// when nil) headless and waits until it answers, then loads its fixtures
    /// (and previews, and the newest patch). Another language's host keeps
    /// running, up to `maxHosts`; the least recently used one goes first.
    /// A start that doesn't answer is retried with growing patience.
    static func launch(_ slot: SlotRecord, idleMinutes: Int = 30, locale: String? = nil) throws {
        let ws = try? Workspace.load(at: slot.worktree)
        let language = locale ?? slot.locale ?? ws?.locale(nil) ?? "en"
        let slot = slot.host(language)
        try RuntimeHost.refreshRuntime(slot)
        if !slot.isSim { try Native.makeHome(slot) }
        // Another language's host is kept, idling out sooner.
        let primary = ws.map { $0.locale(nil) == language } ?? true
        let idle = primary ? idleMinutes : min(idleMinutes, 10)
        var args = ["--loupe-idle", String(idle * 60), "--loupe-locale", language, "-AppleLanguages", "(\(language))"]
        var appleLocale = language.replacingOccurrences(of: "-", with: "_")
        if let region = ws?.config.region, !region.isEmpty, !appleLocale.contains("_") { appleLocale += "_\(region)" }
        args += ["-AppleLocale", appleLocale]
        if !slot.isSim { args += IOSStylePack.launchArguments }
        let t = now()
        if slot.stats() == nil { terminateAll(slot) }
        let others = Native.runningHosts(slot).filter { $0 != language }
        // In the simulator one process runs per bundle id: the launch replaces another language's.
        for old in others.prefix(max(0, others.count - (slot.isSim ? 0 : maxHosts - 1))) {
            Log.debug("stopping the \(old) host (least recently used)")
            stop(slot.host(old))
        }
        // A simulator's first launch after a boot or an install can take 20 s
        // or more (dyld cache, accessibility bundles); restarting it at 10 s
        // only starts the wait over, so the simulator gets longer patience.
        let deadline = now() + (slot.isSim ? 150 : 60)
        let patience: [Double] = slot.isSim ? [40, 45, 60] : [10, 20, 30]
        var restarts = 0
        var started = 0.0
        var pid: pid_t = 0
        var exits = 0
        while now() < deadline {
            let alive = pid > 0 && kill(pid, 0) == 0
            if !alive, started > 0 {
                exits += 1
                // Exiting at every start is a crash in the app's startup, not load.
                if exits == 3 { break }
            }
            if started == 0 || !alive || now() - started > patience[min(restarts, patience.count - 1)] {
                if started > 0 {
                    Log.debug(alive ? "host process not serving after \(Int(now() - started))s; restarting it" : "host exited while starting; starting it again")
                    terminateAll(slot)
                    restarts += 1
                }
                started = now()
                try? FileManager.default.removeItem(atPath: slot.socket)
                pid = slot.isSim ? try SimHost.launch(slot, env: RuntimeHost.baseEnvironment(slot), args: args, log: slot.hostLog)
                                 : try Native.launch(slot, env: RuntimeHost.baseEnvironment(slot), args: args, log: slot.hostLog)
            }
            if let stats = slot.stats() {
                Log.step("host \(slot.slotID) (\(language)) up in \(secs(t))")
                Native.touch(slot)
                try loadCode(slot, hostPatch: stats["patch"] as? Int ?? 0)
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw LoupeError("host \(slot.slotID) (\(language)) did not start\(CrashReport.hostTrap(slot).map { ": \($0)" } ?? ""); log: \(slot.hostLog)")
    }

    /// A fresh host has no fixtures: the previews' dylib first, then the
    /// newest patch, or the build's fixtures when nothing was patched since.
    private static func loadCode(_ slot: SlotRecord, hostPatch: Int) throws {
        guard hostPatch == 0 else { return }
        Previews.load(slot)
        if slot.patch > 0, let dylib = slot.lastPatch, exists(dylib) {
            if let why = try Patch.live(dylib: dylib, slot: slot) {
                Log.info("  warning: could not re-apply the latest patch (\(why)); host shows the last full build. Run `loupe reload`.")
            } else {
                Log.step("re-applied patch \(slot.patch)")
                return
            }
        }
        if let dylib = slot.fixtures, exists(dylib) {
            if let why = try Patch.live(dylib: dylib, slot: slot, generation: 0) {
                Log.info("  warning: could not load the fixtures (\(why))")
            }
        }
    }

    /// Terminates the host (`slot.locale`'s), or every process of the slot
    /// when the locale is nil, escalating to SIGKILL.
    static func terminateAll(_ slot: SlotRecord) {
        if slot.isSim { return SimHost.terminate(slot) }
        Native.terminate(slot)
        if slot.locale != nil { return }
        var apps = NSRunningApplication.runningApplications(withBundleIdentifier: slot.slotID)
        guard !apps.isEmpty else { return }
        apps.forEach { $0.forceTerminate() }
        let deadline = now() + 5
        while now() < deadline {
            apps = NSRunningApplication.runningApplications(withBundleIdentifier: slot.slotID)
            if apps.isEmpty { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        apps.forEach { kill($0.processIdentifier, SIGKILL) }
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// Stops the host: asked nicely first, then its process. A slot without a
    /// locale stops all its hosts.
    static func stop(_ slot: SlotRecord) {
        let hosts = slot.locale.map { [$0] } ?? Native.runningHosts(slot)
        for locale in hosts {
            let host = slot.host(locale)
            if let stats = host.stats() {
                _ = try? host.client(timeout: 2).call(["cmd": "stop"])
                if let pid = stats["pid"] as? Int {
                    for _ in 0..<30 where kill(pid_t(pid), 0) == 0 { Thread.sleep(forTimeInterval: 0.1) }
                }
            }
            try? FileManager.default.removeItem(atPath: host.socket)
            try? FileManager.default.removeItem(atPath: Native.pidFile(host))
        }
        terminateAll(slot)
    }

    /// The slot's other running hosts (other languages), for loading a patch into them too.
    static func otherHosts(_ slot: SlotRecord) -> [SlotRecord] {
        Native.runningHosts(slot).filter { $0 != slot.locale }.map { slot.host($0) }
    }
}
