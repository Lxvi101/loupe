// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import AppKit

/// How loupe runs an app: its iOS device build is retagged for Mac Catalyst
/// (MachO) and signed ad hoc, then started directly as a process: no
/// certificate, provisioning profile, install or Full Disk Access, and it runs
/// in a VM or without a login session too.
///
/// The app runs outside the app sandbox, so loupe gives it what the sandbox
/// gave it: its own home folder in the slot (documents, caches, tmp),
/// preferences under the slot's id, and a keychain of its own (the runtime
/// does those; see Runtime/Native.swift).
enum Native {

    /// Whether the slot has a prepared app.
    static func isPrepared(_ slot: SlotRecord) -> Bool { slot.isSim ? SimHost.isPrepared(slot) : exists(marker(slot)) }

    static func appDir(_ slot: SlotRecord) -> String { "\(slot.dir)/Native" }
    static func home(_ slot: SlotRecord) -> String { "\(slot.dir)/home\(slot.locale.map { "-" + $0 } ?? "")" }
    static func pidFile(_ slot: SlotRecord) -> String { "\(slot.dir)/hosts/\(slot.locale ?? "default").pid" }
    private static func marker(_ slot: SlotRecord) -> String { "\(appDir(slot))/.prepared" }

    /// The slot's app bundle.
    static func app(_ slot: SlotRecord) throws -> String {
        let dir = appDir(slot)
        guard isPrepared(slot), let app = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.first(where: { $0.hasSuffix(".app") }) else {
            throw LoupeError("\(slot.slotID) is not prepared; run `loupe up`")
        }
        return "\(dir)/\(app)"
    }

    static func executable(_ app: String) -> String {
        let info = NSDictionary(contentsOfFile: "\(app)/Info.plist")
        let fallback = ((app as NSString).lastPathComponent as NSString).deletingPathExtension
        let wanted = info?["CFBundleExecutable"] as? String ?? fallback
        // A file directly in the bundle, never a path the Info.plist makes up.
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: app)) ?? []
        let name = entries.first { $0 == wanted } ?? fallback
        return "\(app)/\(name)"
    }

    // MARK: - Preparing a slot

    /// Clones the fresh build into the slot, renames it to the slot's id,
    /// retags its iOS binaries for Mac Catalyst and signs them ad hoc.
    static func prepare(_ slot: SlotRecord, ws: Workspace, settings: Workspace.Settings, embedded: Bool) throws {
        let t = now()
        let fm = FileManager.default
        // A host still running the previous build would keep the socket and answer
        // for the new one (an install stops it in the dfi mode).
        Slots.stop(slot)
        let dir = appDir(slot)
        try? fm.removeItem(atPath: dir)
        try mkdirp(dir)
        let app = "\(dir)/\(settings.wrapperName)"
        // APFS clone: near-free, and retagging rewrites only a few header bytes.
        try cloneWritable("\(ws.productsIphoneos)/\(settings.wrapperName)", to: app, what: "clone app")
        try? fm.removeItem(atPath: "\(app)/embedded.mobileprovision")

        // Extensions and the watch app are never launched; they stay (code may
        // look them up) under ids within the slot's.
        for bundle in Slots.embeddedBundles(in: app) {
            if embedded { try Slots.reidentify("\(bundle)/Info.plist", from: settings.bundleID, to: slot.slotID) }
            else { try? fm.removeItem(atPath: bundle) }
        }
        if !embedded { try? fm.removeItem(atPath: "\(app)/Watch") }

        try editInfo("\(app)/Info.plist") { info in
            info["CFBundleIdentifier"] = slot.slotID
            // Never a Dock icon or a window, whoever launches the slot's copy.
            info["LSUIElement"] = true
            info["LSBackgroundOnly"] = true
            // An iPhone-only app would get the phone idiom on the Mac, under which
            // SwiftUI's Stepper overflows the stack while the app's own window
            // draws, so the host dies at launch. With the iPad family too it gets
            // the iPad idiom, as every "Designed for iPad" app does (--idiom phone
            // still gives renders a phone's).
            var families = (info["UIDeviceFamily"] as? [Int]) ?? [1]
            if !families.contains(2) { families.append(2); info["UIDeviceFamily"] = families }
        }
        // Only the binaries that changed need a signature; a watch app's stay as built.
        let exe = executable(app)
        var changed: [String] = []
        let bundled = Set((try? fm.contentsOfDirectory(atPath: "\(app)/Frameworks")) ?? [])
        for binary in MachO.binaries(in: app) where binary != exe {
            let retagged = try MachO.retagForCatalyst(binary)
            if try MachO.addCatalystSwiftRpath(binary, bundled: bundled) || retagged { changed.append(binary) }
        }
        try MachO.retagForCatalyst(exe)
        try MachO.addCatalystSwiftRpath(exe, bundled: bundled)
        // The app's own signature last: it seals the nested code and the Info.plist edits.
        try signInsideOut(changed + [exe])

        let runtime = try RuntimeBuild.nativeDylib()
        try? fm.removeItem(atPath: "\(slot.dir)/LoupeRuntime.dylib")
        try fm.copyItem(atPath: runtime, toPath: "\(slot.dir)/LoupeRuntime.dylib")
        try settings.bundleID.write(toFile: "\(slot.dir)/original-id.txt", atomically: true, encoding: .utf8)
        try makeHome(slot)
        fm.createFile(atPath: marker(slot), contents: nil)
        Log.step("slot \(slot.slotID) prepared in \(secs(t))")
    }

    private static func editInfo(_ path: String, _ edit: (inout [String: Any]) -> Void) throws {
        guard let data = FileManager.default.contents(atPath: path),
              var info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw LoupeError("could not read \(path)")
        }
        edit(&info)
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: URL(fileURLWithPath: path))
    }

    /// Ad hoc signatures: no identity, no keychain. Several codesign processes
    /// side by side, since signing hashes every page.
    static func signAdHoc(_ paths: [String]) throws {
        guard !paths.isEmpty else { return }
        let lanes = min(paths.count, max(1, ProcessInfo.processInfo.activeProcessorCount / 2))
        let errors = Locked<[Error]>([])
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            let mine = paths.enumerated().filter { $0.offset % lanes == lane }.map(\.element)
            do { try Shell.check(["/usr/bin/codesign", "-f", "-s", "-", "--timestamp=none"] + mine, what: "codesign") }
            catch { errors.mutate { $0.append(error) } }
        }
        if let first = errors.value.first { throw first }
    }

    /// Signs binaries inside bundles in the order codesign needs. Signing a
    /// bundle's main executable signs (and seals) the whole bundle, so what's
    /// inside a bundle goes first, the deepest bundles before the ones holding
    /// them, and two signatures never touch one bundle at the same time:
    /// only bundles at the same depth, which don't contain each other, go side by side.
    static func signInsideOut(_ paths: [String]) throws {
        let bundleExts: Set<String> = ["app", "appex", "framework", "xctest", "bundle"]
        /// The innermost bundle around `path`, and whether `path` is its main executable.
        func owner(_ path: String) -> (bundle: String, main: Bool) {
            var dir = (path as NSString).deletingLastPathComponent
            while dir.count > 1 {
                if bundleExts.contains((dir as NSString).pathExtension) {
                    return (dir, executable(dir) == path || "\(dir)/Versions/A/\(((dir as NSString).lastPathComponent as NSString).deletingPathExtension)" == path)
                }
                dir = (dir as NSString).deletingLastPathComponent
            }
            return ((path as NSString).deletingLastPathComponent, false)
        }
        let owners = paths.map { ($0, owner($0)) }
        let depths = Set(owners.map { $0.1.bundle.split(separator: "/").count }).sorted(by: >)
        for depth in depths {
            let level = owners.filter { $0.1.bundle.split(separator: "/").count == depth }
            try signAdHoc(level.filter { !$0.1.main }.map(\.0))   // loose dylibs inside these bundles
            try signAdHoc(level.filter { $0.1.main }.map(\.0))    // then the bundles themselves
        }
    }

    /// Retags a dylib loupe built (fixtures, previews, a patch) and signs it ad hoc.
    static func adopt(_ paths: [String]) throws {
        var changed: [String] = []
        for path in paths {
            let binaries = path.hasSuffix(".dylib") ? [path] : MachO.binaries(in: path)
            for b in binaries {
                let retagged = try MachO.retagForCatalyst(b)
                if try MachO.addCatalystSwiftRpath(b, bundled: []) || retagged { changed.append(b) }
            }
        }
        try signInsideOut(changed)
    }

    // MARK: - The app's data

    /// The folders a fresh install's container starts with.
    static func makeHome(_ slot: SlotRecord) throws {
        let h = home(slot)
        for sub in ["Documents", "Library/Caches", "Library/Preferences", "Library/Application Support", "tmp"] {
            try mkdirp("\(h)/\(sub)")
        }
    }

    /// Empties the slot's data like a fresh install: its home folder and every
    /// preferences domain under the slot's id. Nothing has to launch for it.
    static func wipe(_ slot: SlotRecord) {
        try? FileManager.default.removeItem(atPath: home(slot))
        try? makeHome(slot)
        wipePreferences(slotID: slot.slotID)
    }

    /// Preferences go through cfprefsd to ~/Library/Preferences, keyed by the
    /// slot's id (the runtime keeps suites under it too), so they're cleared
    /// through CFPreferences: deleting the files behind cfprefsd's back would
    /// hand the next launch its cached values.
    static func wipePreferences(slotID: String, deleteFiles: Bool = false) {
        let dir = "\(Paths.home)/Library/Preferences"
        let domains = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
            .filter { $0.hasSuffix(".plist") && ($0 == "\(slotID).plist" || $0.hasPrefix("\(slotID).")) }
            .map { String($0.dropLast(".plist".count)) }
        for domain in Set(domains + [slotID]) {
            let d = domain as CFString
            if let keys = CFPreferencesCopyKeyList(d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String], !keys.isEmpty {
                CFPreferencesSetMultiple(nil, keys as CFArray, d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                CFPreferencesSynchronize(d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
        }
        guard deleteFiles else { return }
        // The slot is going: its files too. cfprefsd may write an emptied file
        // again a few seconds later (for a host that has just quit, say), which
        // garbage collection then removes (removeOrphanPreferences).
        for domain in Set(domains + [slotID]) { try? FileManager.default.removeItem(atPath: "\(dir)/\(domain).plist") }
    }

    /// Empty preference files of slots that no longer exist: what cfprefsd wrote
    /// after their slot was removed. Only empty ones, only of loupe slot ids.
    static func removeOrphanPreferences(known: Set<String>) {
        let dir = "\(Paths.home)/Library/Preferences"
        let pattern = #"^(.+\.loupe\d+)(\.suite\..+)?\.plist$"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return }
        for file in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            guard let m = re.firstMatch(in: file, range: NSRange(file.startIndex..., in: file)),
                  let r = Range(m.range(at: 1), in: file), !known.contains(String(file[r])) else { continue }
            let path = "\(dir)/\(file)"
            guard let d = FileManager.default.contents(atPath: path), d.count < 100,
                  let plist = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any], plist.isEmpty else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// Whether the slot's host gets a sandbox of its own (LOUPE_ISOLATE=1 or `"isolate": true`).
    static func isolated(_ ws: Workspace?) -> Bool {
        if let e = ProcessInfo.processInfo.environment["LOUPE_ISOLATE"] { return e == "1" }
        return ws?.config.isolate ?? false
    }

    /// What every native launch adds to the environment.
    static func environment(_ slot: SlotRecord) -> [String: String] {
        let h = home(slot)
        var env = isolation(slot)
        env.merge(environmentBase(h)) { $1 }
        // An iOS process's malloc returns freed pages to the system; a Mac
        // process's keeps them, which left a render host ~20 MB bigger after a
        // few dozen renders. Hosts live long and side by side: return them.
        env["MallocSpaceEfficient"] = ProcessInfo.processInfo.environment["LOUPE_MALLOC_SPACE_EFFICIENT"] ?? "1"
        return env
    }

    /// For an isolated host: what it may write (its slot) and read in the
    /// user's home (its worktree, its build folder, local packages outside it).
    private static func isolation(_ slot: SlotRecord) -> [String: String] {
        let ws = try? Workspace.load(at: slot.worktree)
        guard isolated(ws) else { return [:] }
        var readable = [slot.worktree, Paths.workDir(forWorktree: slot.worktree)]
        for p in ws?.packages ?? [] { readable.append(URL(fileURLWithPath: "\(slot.worktree)/\(p)").standardizedFileURL.path) }
        return ["LOUPE_ISOLATE_SLOT": slot.dir, "LOUPE_ISOLATE_USER_HOME": Paths.home,
                "LOUPE_ISOLATE_READ": readable.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }.joined(separator: "\n"),
                "LOUPE_ISOLATE_SOCKETS": Paths.sockets]
    }

    private static func environmentBase(_ h: String) -> [String: String] {
        return ["LOUPE_NATIVE": "1", "CFFIXED_USER_HOME": h, "HOME": h,
                "LOUPE_TMPDIR": "\(h)/tmp/", "TMPDIR": "\(h)/tmp/",
                "LOUPE_CACHEDIR": "\(h)/Library/Caches/"]
    }

    // MARK: - Processes

    /// Starts the slot's app with these arguments and environment (on top of a
    /// login-like base, as `open` gives an app), detached from loupe, its
    /// output going to `log`.
    @discardableResult
    static func launch(_ slot: SlotRecord, env extra: [String: String], args: [String], log: String) throws -> pid_t {
        let exe = executable(try app(slot))
        var env: [String: String] = [:]
        let mine = ProcessInfo.processInfo.environment
        for key in ["USER", "LOGNAME", "SHELL", "LANG", "LOUPE_PERMISSIONS", "LOUPE_DYNAMIC_TYPE", "LOUPE_TOUCH_DEBUG", "LOUPE_FRAMES_CLOCK", "LOUPE_FRAMES_SPEED", "LOUPE_FRAMES_REALTIME"] { env[key] = mine[key] }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        for (k, v) in environment(slot) { env[k] = v }
        for (k, v) in extra { env[k] = v }
        try? FileManager.default.removeItem(atPath: log)
        let pid = try spawn(exe, args: args, env: env, log: log)
        try? mkdirp("\(slot.dir)/hosts")
        try? "\(pid)".write(toFile: pidFile(slot), atomically: true, encoding: .utf8)
        return pid
    }

    /// The languages whose hosts of this slot are running, least recently used first.
    static func runningHosts(_ slot: SlotRecord) -> [String] {
        let dir = "\(slot.dir)/hosts"
        let alive = Set(pids(slot))
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".pid") }.compactMap { file -> (String, Double)? in
            let locale = String(file.dropLast(4))
            guard let pid = (try? String(contentsOfFile: "\(dir)/\(file)", encoding: .utf8)).flatMap({ pid_t($0) }), alive.contains(pid) else { return nil }
            let used = max(mtime("\(dir)/\(locale).used"), mtime("\(dir)/\(file)"))
            return (locale, used)
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Marks this host as just used (for keeping the two most recent).
    static func touch(_ slot: SlotRecord) {
        guard let locale = slot.locale else { return }
        try? mkdirp("\(slot.dir)/hosts")
        FileManager.default.createFile(atPath: "\(slot.dir)/hosts/\(locale).used", contents: nil)
    }

    /// The pid of this host (slot.locale's), if it runs.
    static func pid(_ slot: SlotRecord) -> pid_t? {
        guard slot.locale != nil, let pid = (try? String(contentsOfFile: pidFile(slot), encoding: .utf8)).flatMap({ pid_t($0) }),
              pids(slot).contains(pid) else { return nil }
        return pid
    }

    /// posix_spawn in a session of its own, with only stdin (/dev/null) and the
    /// log open, so it outlives loupe and never holds loupe's own output
    /// open. A thread reaps it if it exits while loupe still runs.
    static func spawn(_ path: String, args: [String], env: [String: String], log: String) throws -> pid_t {
        try mkdirp((log as NSString).deletingLastPathComponent)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir_np(&actions, "/")
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, &attr, argv, envp)
        guard rc == 0 else { throw LoupeError("could not start \((path as NSString).lastPathComponent): \(String(cString: strerror(rc)))") }
        Thread.detachNewThread { var status: Int32 = 0; waitpid(pid, &status, 0) }
        return pid
    }

    /// Processes running the slot's app (any copy of it under the slot's folder).
    static func pids(_ slot: SlotRecord) -> [pid_t] {
        if slot.isSim {
            // Simulator processes live in the device's data folder: their pid files say which.
            let dir = "\(slot.dir)/hosts"
            return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".pid") }
                .compactMap { (try? String(contentsOfFile: "\(dir)/\($0)", encoding: .utf8)).flatMap { pid_t($0) } }
                .filter { kill($0, 0) == 0 }
        }
        let prefix = appDir(slot) + "/"
        return allPids().filter { path(of: $0)?.hasPrefix(prefix) ?? false }
    }

    private static func allPids() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(0, n)))).filter { $0 > 0 }
    }

    private static func path(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        // Paths under /tmp come back as /private/tmp.
        let p = String(cString: buf)
        return p.hasPrefix("/private/") && !Paths.slots.hasPrefix("/private/") ? String(p.dropFirst("/private".count)) : p
    }

    /// Terminates every process of the slot, escalating to SIGKILL.
    static func terminate(_ slot: SlotRecord) {
        let mine: () -> [pid_t] = { slot.locale == nil ? pids(slot) : pid(slot).map { [$0] } ?? [] }
        var running = mine()
        guard !running.isEmpty else { return }
        running.forEach { kill($0, SIGTERM) }
        let deadline = now() + 3
        while now() < deadline {
            running = running.filter { kill($0, 0) == 0 }
            if running.isEmpty { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        running.forEach { kill($0, SIGKILL) }
        let hard = now() + 2
        while now() < hard, running.contains(where: { kill($0, 0) == 0 }) { Thread.sleep(forTimeInterval: 0.05) }
    }
}
