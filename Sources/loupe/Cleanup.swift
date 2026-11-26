// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

/// loupe cleans up after itself:
/// - every command first collects garbage left by worktrees that no longer exist
///   (agents delete their worktrees when done), or that haven't used loupe
///   for two weeks: host, slot, the app's data container, build cache;
/// - crash reports of its hosts go after a day;
/// - hosts exit on their own after 30 idle minutes;
/// - only the newest few patches are kept; the shared compile cache is capped.
enum Cleanup {
    static let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    static let keepPatches = 3
    static let compileCacheLimitGB = 8.0

    /// Stops the host, unregisters the install, deletes the slot directory.
    static func removeSlot(_ slot: SlotRecord) {
        Slots.stop(slot)
        // A simulator slot's app comes off loupe's device (only loupe's, and only when it's up).
        if slot.isSim, let sim = Simulator.loadState(), Simulator.devices()[sim.udid]?.name == Simulator.deviceName,
           Simulator.state(sim.udid) == "Booted" {
            _ = try? Shell.run(["xcrun", "simctl", "uninstall", sim.udid, slot.slotID])
        }
        removeSlotDir(slot.dir)
    }

    private static func removeSlotDir(_ dir: String) {
        // A slot's data is its home folder (deleted with the slot) and its
        // preferences domains, which cfprefsd keeps in ~/Library/Preferences.
        let id = (dir as NSString).lastPathComponent
        Native.wipePreferences(slotID: id, deleteFiles: true)
        for app in (try? FileManager.default.contentsOfDirectory(atPath: "\(dir)/Native")) ?? [] where app.hasSuffix(".app") {
            _ = try? Shell.run([lsregister, "-u", "\(dir)/Native/\(app)"], useXcode: false)
        }
        removeCrashReports(slotID: id, olderThan: 0)
        try? FileManager.default.removeItem(atPath: dir)
    }

    /// Crash reports macOS wrote for loupe hosts (a slot's, or every slot's),
    /// older than `age` seconds.
    static func removeCrashReports(slotID: String? = nil, olderThan age: TimeInterval) {
        let dir = "\(Paths.home)/Library/Logs/DiagnosticReports"
        for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".ips") {
            let path = "\(dir)/\(file)"
            guard Date().timeIntervalSinceReferenceDate - mtime(path) > age,
                  let handle = FileHandle(forReadingAtPath: path) else { continue }
            let head = String(decoding: handle.readData(ofLength: 600), as: UTF8.self)
            try? handle.close()
            guard let r = head.range(of: #""bundleID":"([^"]+)""#, options: .regularExpression) else { continue }
            let id = head[r].dropFirst("\"bundleID\":\"".count).dropLast()
            let ours = slotID.map { id == $0 } ?? (id.range(of: #"\.loupe\d+$"#, options: .regularExpression) != nil)
            if ours { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// How long a worktree's .loupe.json must stay missing before its slots
    /// and builds go. A build machine that re-extracts a project's sources on
    /// every sync (rm -rf, then untar) would otherwise lose them to another
    /// project's command running inside that window.
    static var missingGrace: TimeInterval { env("LOUPE_GONE_MINUTES").map { $0 * 60 } ?? 600 }

    /// Days without a loupe command after which a worktree's hosts, slots and builds go.
    static var unusedDays: Double { env("LOUPE_UNUSED_DAYS") ?? 14 }

    private static func env(_ name: String) -> Double? { ProcessInfo.processInfo.environment[name].flatMap(Double.init) }

    /// Whether `worktree` has been gone (no .loupe.json) for longer than the grace period.
    /// The first time it's seen missing is recorded in its build folder.
    static func goneForGood(_ worktree: String) -> Bool {
        let marker = "\(Paths.workDir(forWorktree: worktree))/missing-since"
        if exists("\(worktree)/\(Workspace.configName)") {
            try? FileManager.default.removeItem(atPath: marker)
            return false
        }
        if !exists(marker) {
            try? mkdirp((marker as NSString).deletingLastPathComponent)
            FileManager.default.createFile(atPath: marker, contents: nil)
            return false
        }
        return Date().timeIntervalSinceReferenceDate - mtime(marker) > missingGrace
    }

    /// Cheap enough to run on every invocation.
    static func collectGarbage() {
        _ = try? withLock("state") {
            var state = GlobalState.load()
            let gone = state.slots.filter { goneForGood($0.worktree) }
            for slot in gone {
                Log.step("cleaning up \(slot.slotID): worktree \(slot.worktree) no longer exists")
                removeSlot(slot)
                try? FileManager.default.removeItem(atPath: Paths.workDir(forWorktree: slot.worktree))
            }
            state.slots.removeAll { s in gone.contains { $0.slotID == s.slotID } }
            if !gone.isEmpty { try state.save() }

            // Slot dirs no record points at (e.g. after a crash mid-`loupe up`).
            let known = Set(state.slots.map { ($0.dir as NSString).lastPathComponent })
            for dir in (try? FileManager.default.contentsOfDirectory(atPath: Paths.slots)) ?? [] where !known.contains(dir) {
                removeSlotDir("\(Paths.slots)/\(dir)")
            }
            // Worktrees that exist but haven't used loupe for two weeks: their
            // hosts, slots and builds go (`loupe up` makes them again).
            let stale = state.slots.filter { slot in
                let work = Paths.workDir(forWorktree: slot.worktree)
                let used = exists("\(work)/last-used") ? mtime("\(work)/last-used") : mtime(work)
                return used > 0 && Date().timeIntervalSinceReferenceDate - used > unusedDays * 86_400
            }
            for slot in stale {
                Log.step("cleaning up \(slot.slotID): \(slot.worktree) hasn't used loupe for \(Int(unusedDays)) days")
                removeSlot(slot)
                try? FileManager.default.removeItem(atPath: Paths.workDir(forWorktree: slot.worktree))
            }
            if !stale.isEmpty {
                state.slots.removeAll { s in stale.contains { $0.slotID == s.slotID } }
                try state.save()
            }
            // Crash reports of loupe hosts, after a day.
            removeCrashReports(olderThan: 86_400)
            Native.removeOrphanPreferences(known: Set(state.slots.map(\.slotID)))
            // Build caches of worktrees that no longer exist.
            let work = "\(Paths.cache)/work"
            for dir in (try? FileManager.default.contentsOfDirectory(atPath: work)) ?? [] {
                let owner = try? String(contentsOfFile: "\(work)/\(dir)/worktree.txt", encoding: .utf8)
                // Unmarked and recent: possibly being created right now.
                let recent = Date().timeIntervalSinceReferenceDate - mtime("\(work)/\(dir)") < 1800
                if owner.map({ goneForGood($0) }) ?? !recent {
                    try? FileManager.default.removeItem(atPath: "\(work)/\(dir)")
                }
            }
        }
    }

    /// Keeps the newest patches of this worktree (the newest one is re-applied on relaunch).
    static func prunePatches(ws: Workspace) {
        let dir = "\(ws.work)/patches\(Backend.current.suffix)"
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        let modules = files.filter { $0.hasSuffix(".dylib") }
            .sorted { mtime("\(dir)/\($0)") > mtime("\(dir)/\($1)") }
            .map { String($0.dropLast(".dylib".count)) }
        for old in modules.dropFirst(keepPatches) {
            for f in files where f == "\(old).dylib" || f.hasPrefix("\(old)_") || f == "\(old).json" {
                try? fm.removeItem(atPath: "\(dir)/\(f)")
            }
        }
    }

    /// Runs a build, and if it failed on a damaged compilation cache (an
    /// entry left half-written, by a full disk for one), clears the cache and
    /// builds once more.
    static func retryingPoisonedCache(_ build: () throws -> Shell.Result) rethrows -> Shell.Result {
        let r = try build()
        guard r.code != 0, r.out.contains("cache poisoned") || r.out.contains("caching backend error") else { return r }
        Log.step("the shared compilation cache is damaged; clearing it and building again")
        try? FileManager.default.removeItem(atPath: "\(Paths.cache)/CompilationCache")
        return try build()
    }

    /// Everything loupe keeps, across worktrees, in GB: LOUPE_DISK_LIMIT_GB,
    /// then the project's `diskLimitGB`, then 25.
    static func diskLimitGB(_ ws: Workspace? = nil) -> Double {
        env("LOUPE_DISK_LIMIT_GB") ?? (ws ?? (try? Workspace.load()))?.config.diskLimitGB ?? 25
    }

    static func sizeGB(_ path: String) -> Double {
        guard exists(path), let out = try? Shell.run(["/usr/bin/du", "-sk", path], useXcode: false).out,
              let kb = Double(out.split(separator: "\t").first ?? "") else { return 0 }
        return kb / 1_048_576
    }

    /// Keeps the whole cache under the limit: the builds and slots of the
    /// worktrees that used loupe least recently go first (`loupe up` there
    /// makes them again), then the shared compilation cache. The current
    /// worktree's are kept.
    static func enforceDiskLimit(keeping current: Workspace) {
        let limit = diskLimitGB(current)
        var total = sizeGB(Paths.cache)
        guard total > limit else { return }
        _ = try? withLock("state") {
            var state = GlobalState.load()
            let work = "\(Paths.cache)/work"
            let dirs = ((try? FileManager.default.contentsOfDirectory(atPath: work)) ?? []).map { "\(work)/\($0)" }
                // Not one in use: another session may be rendering there right now.
                .filter { $0 != current.work && Date().timeIntervalSinceReferenceDate - lastUsed($0) > 3600 }
                .sorted { lastUsed($0) < lastUsed($1) }
            for dir in dirs where total > limit {
                let owner = (try? String(contentsOfFile: "\(dir)/worktree.txt", encoding: .utf8)) ?? dir
                let slots = state.slots.filter { Paths.workDir(forWorktree: $0.worktree) == dir }
                let freed = sizeGB(dir) + slots.reduce(0) { $0 + sizeGB("\(Paths.slots)/\($1.slotID)") }
                for slot in slots { removeSlot(slot) }
                state.slots.removeAll { s in slots.contains { $0.slotID == s.slotID } }
                try? FileManager.default.removeItem(atPath: dir)
                total -= freed
                Log.step(String(format: "disk: loupe was over %.0f GB, freed %.1f GB of builds for %@ (used least recently)", limit, freed, owner))
            }
            try state.save()
        }
        if total > limit {
            let freed = sizeGB("\(Paths.cache)/CompilationCache")
            try? FileManager.default.removeItem(atPath: "\(Paths.cache)/CompilationCache")
            Log.step(String(format: "disk: loupe was over %.0f GB, cleared the shared compilation cache (%.1f GB)", limit, freed))
        }
    }

    private static func lastUsed(_ workDir: String) -> Double {
        exists("\(workDir)/last-used") ? mtime("\(workDir)/last-used") : mtime(workDir)
    }

    /// The shared compile cache only speeds up first builds; drop it when large.
    static func capCompileCache() {
        let path = "\(Paths.cache)/CompilationCache"
        guard exists(path), let out = try? Shell.run(["/usr/bin/du", "-sk", path], useXcode: false).out,
              let kb = Double(out.split(separator: "\t").first ?? "") else { return }
        if kb / 1_048_576 > compileCacheLimitGB {
            Log.step(String(format: "shared compile cache is %.1f GB; clearing it", kb / 1_048_576))
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// `loupe clean`: this worktree. `loupe clean --all`: everything loupe created except
    /// the files in your repos (fixtures, config).
    static func clean(all: Bool) throws {
        if all {
            let state = GlobalState.load()
            for slot in state.slots { removeSlot(slot) }
            removeCrashReports(olderThan: 0)
            let fm = FileManager.default
            for item in (try? fm.contentsOfDirectory(atPath: Paths.cache)) ?? [] {
                try? fm.removeItem(atPath: "\(Paths.cache)/\(item)")
            }
            print("removed all loupe hosts, slots and caches (\(Paths.cache))")
        } else {
            let ws = try Workspace.load()
            let settings = try? ws.settings()
            for slot in GlobalState.load().slots where settings.map({ $0.bundleID == slot.bundleBase }) ?? false && slot.worktree == ws.root {
                removeSlot(slot)
                try GlobalState.release(slot)
            }
            try? FileManager.default.removeItem(atPath: ws.work)
            print("removed this worktree's host, slot and build cache")
        }
    }
}
