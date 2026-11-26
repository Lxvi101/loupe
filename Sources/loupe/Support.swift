// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

struct LoupeError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

// MARK: - Output

enum Log {
    static var verbose = false
    static func info(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
    static func step(_ s: String) { info("▸ " + s) }
    static func debug(_ s: String) { if verbose { info("  " + s) } }
}

func now() -> Double { CFAbsoluteTimeGetCurrent() }
func secs(_ since: Double) -> String { String(format: "%.1fs", now() - since) }

// MARK: - Paths

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    /// Everything loupe builds or caches ($LOUPE_CACHE overrides it, e.g. for tests).
    static let cache = ProcessInfo.processInfo.environment["LOUPE_CACHE"] ?? "\(home)/Library/Caches/loupe"
    static let slots = "\(cache)/slots"
    static let locks = "\(cache)/locks"
    static let statePath = "\(cache)/state.json"
    /// One full build at a time on this Mac, across every loupe process.
    static let buildLock = "\(cache)/build.lock"
    /// Host sockets: short paths (sun_path holds 104 bytes), in a folder only this user can open.
    static let sockets = "\(cache)/sock"

    /// The loupe checkout (templates, runtime and skill sources): $LOUPE_ROOT,
    /// else the checkout the running binary sits in (so a checkout moved or
    /// restored from a CI cache still works), else where it was compiled.
    static let toolRoot: String = {
        func isRoot(_ dir: String) -> Bool { exists("\(dir)/Templates/Fixtures.swift") && exists("\(dir)/Runtime/Runtime.swift") }
        let environment = ProcessInfo.processInfo.environment
        if let env = environment["LOUPE_ROOT"], isRoot(env) { return env }
        // install.sh keeps the source at $LOUPE_HOME/src (default ~/.loupe/src).
        let home = environment["LOUPE_HOME"] ?? "\(NSHomeDirectory())/.loupe"
        if isRoot("\(home)/src") { return "\(home)/src" }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            var dir = exe.deletingLastPathComponent()
            for _ in 0..<6 {
                if isRoot(dir.path) { return dir.path }
                dir.deleteLastPathComponent()
            }
        }
        var url = URL(fileURLWithPath: #filePath)   // <root>/Sources/loupe/Support.swift
        for _ in 0..<3 { url.deleteLastPathComponent() }
        return url.path
    }()

    static func workDir(forWorktree worktree: String) -> String {
        "\(cache)/work/\(shortHash(worktree))-\((worktree as NSString).lastPathComponent)"
    }
}

func shortHash(_ s: String) -> String {
    // FNV-1a, enough to key cache directories.
    var h: UInt64 = 0xcbf29ce484222325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
    return String(h, radix: 16).prefix(10).description
}

func mkdirp(_ path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
}

func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

/// An APFS clone of `src` at `dst`, writable by its owner. Build products from
/// a read-only SwiftPM checkout (a binary xcframework) keep its mode, and
/// retagging and signing write into the clone. The original is never written.
func cloneWritable(_ src: String, to dst: String, what: String) throws {
    try Shell.check(["/bin/cp", "-c", "-R", src, dst], what: what)
    try Shell.check(["/bin/chmod", "-R", "u+w", dst], what: "make the \((dst as NSString).lastPathComponent) clone writable")
}

func mtime(_ path: String) -> Double {
    ((try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?
        .timeIntervalSinceReferenceDate ?? 0
}

// MARK: - Processes

struct Shell {
    /// DEVELOPER_DIR pointing at full Xcode when xcode-select points at CommandLineTools.
    static let developerDir: String? = {
        if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { return d }
        let selected = (try? run(["/usr/bin/xcode-select", "-p"], useXcode: false).out)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if selected.contains("CommandLineTools"), exists("/Applications/Xcode.app") {
            return "/Applications/Xcode.app/Contents/Developer"
        }
        return nil
    }()

    struct Result { let code: Int32; let out: String }

    /// Runs a command, capturing stdout+stderr (into `logPath` too, if given).
    @discardableResult
    /// `stdoutOnly`: discard stderr (for commands whose stdout is JSON).
    static func run(_ args: [String], cwd: String? = nil, env: [String: String] = [:],
                    logPath: String? = nil, useXcode: Bool = true, stdoutOnly: Bool = false) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: args[0].hasPrefix("/") ? args[0] : "/usr/bin/env")
        p.arguments = args[0].hasPrefix("/") ? Array(args.dropFirst()) : args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var environment = ProcessInfo.processInfo.environment
        if useXcode, let dev = developerDir { environment["DEVELOPER_DIR"] = dev }
        for (k, v) in env { environment[k] = v }
        p.environment = environment
        // Through a file, not a pipe: xcodebuild output can exceed pipe buffers.
        let out = logPath ?? NSTemporaryDirectory() + "loupe-\(UUID().uuidString).log"
        try mkdirp((out as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: out, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
        p.standardOutput = handle
        p.standardError = stdoutOnly ? FileHandle.nullDevice : handle
        try p.run()
        p.waitUntilExit()
        try handle.close()
        let text = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        if logPath == nil { try? FileManager.default.removeItem(atPath: out) }
        Log.debug("$ \(args.joined(separator: " ")) -> \(p.terminationStatus)")
        return Result(code: p.terminationStatus, out: text)
    }

    /// Like `run` with a log file, but hands each output line to `onLine` as it
    /// arrives. `tick` runs about four times a second; returning false
    /// terminates the command (its result then has exit code 15).
    static func stream(_ args: [String], cwd: String? = nil, logPath: String, env: [String: String]? = nil,
                       onLine: (String) -> Void, tick: () -> Bool) throws -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var environment = env ?? ProcessInfo.processInfo.environment
        if let dev = developerDir { environment["DEVELOPER_DIR"] = dev }
        p.environment = environment
        try mkdirp((logPath as NSString).deletingLastPathComponent)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        p.standardOutput = handle
        p.standardError = handle
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: logPath))
        var pending = Data()
        func drain() {
            pending.append(reader.availableData)
            while let nl = pending.firstIndex(of: 0x0A) {
                onLine(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...nl)
            }
        }
        try p.run()
        var stopped = false
        while p.isRunning {
            drain()
            if !stopped, !tick() {
                stopped = true
                p.terminate()
                let deadline = now() + 5
                while p.isRunning && now() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        p.waitUntilExit()
        try handle.close()
        drain()
        if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
        Log.debug("$ \(args.joined(separator: " ")) -> \(p.terminationStatus)")
        let text = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        return Result(code: stopped ? 15 : p.terminationStatus, out: text)
    }

    @discardableResult
    static func check(_ args: [String], cwd: String? = nil, logPath: String? = nil,
                      what: String? = nil, stdoutOnly: Bool = false) throws -> String {
        let r = try run(args, cwd: cwd, logPath: logPath, stdoutOnly: stdoutOnly)
        guard r.code == 0 else {
            let tail = r.out.split(separator: "\n").suffix(15).joined(separator: "\n")
            throw LoupeError("\(what ?? args.first ?? "command") failed (exit \(r.code))"
                          + (logPath.map { "; log: \($0)" } ?? "") + "\n" + tail)
        }
        return r.out
    }
}

// MARK: - Default DerivedData

/// Runs an xcodebuild call that can't take -derivedDataPath and removes any
/// folder it newly created in ~/Library/Developer/Xcode/DerivedData for these
/// projects. Folders that existed before (e.g. Xcode's own) are left alone.
func withDefaultDerivedDataGuard<T>(projectNames: [String], _ body: () throws -> T) rethrows -> T {
    let dd = "\(Paths.home)/Library/Developer/Xcode/DerivedData"
    let before = Set((try? FileManager.default.contentsOfDirectory(atPath: dd)) ?? [])
    defer {
        for dir in (try? FileManager.default.contentsOfDirectory(atPath: dd)) ?? [] where !before.contains(dir) {
            if projectNames.contains(where: { dir.hasPrefix("\($0)-") }) {
                try? FileManager.default.removeItem(atPath: "\(dd)/\(dir)")
            }
        }
    }
    return try body()
}

// MARK: - Locks

/// flock-based mutual exclusion across every loupe process (all agents, all projects).
func withLock<T>(_ name: String, _ body: () throws -> T) throws -> T {
    try mkdirp(Paths.locks)
    let fd = open("\(Paths.locks)/\(name).lock", O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { throw LoupeError("cannot open lock \(name)") }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        Log.debug("waiting for lock \(name)")
        flock(fd, LOCK_EX)
    }
    defer { flock(fd, LOCK_UN) }
    return try body()
}

/// One full build at a time on this Mac (every loupe process, every project):
/// an advisory flock(2) lock on ~/Library/Caches/loupe/build.lock, so a 16 GB
/// machine never runs two xcodebuilds of loupe's side by side. The lock goes
/// with the process, so a killed build never leaves it held.
func withBuildLock<T>(_ body: () throws -> T) throws -> T {
    try mkdirp(Paths.cache)
    let fd = open(Paths.buildLock, O_CREAT | O_RDWR, 0o644)
    guard fd >= 0 else { throw LoupeError("cannot open \(Paths.buildLock)") }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        Log.step("waiting for another loupe build to finish (\(Paths.buildLock))")
        let t = now()
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw LoupeError("cannot lock \(Paths.buildLock)") }
        }
        Log.debug("waited \(secs(t)) for the build lock")
    }
    defer { flock(fd, LOCK_UN) }
    return try body()
}

// MARK: - Global state (slot assignments), guarded by the "state" lock

struct SlotRecord: Codable {
    var bundleBase: String      // e.g. com.example.app
    var n: Int                  // slot number -> <bundleBase>.loupe<n>
    var worktree: String
    var builtAt: Double = 0     // reference-date seconds of the last full build
    var build: String?          // the id of the sources that build was made from (Workspace.sourcesID)
    var sources: String?        // the id of the sources the host's code reflects: the build's, or the newest patch's
    var patch: Int = 0          // patches applied since that build
    var fixtures: String?       // the fixtures dylib compiled with that build (Loupe/Fixtures.swift)
    var lastPatch: String?      // newest patch dylib; re-applied whenever the host relaunches
    var covered: [String]?      // fixtures the newest patch renders with the edits
    var stale: [String]?        // fixtures that reach an edit the newest patch doesn't cover
    /// Which of the slot's hosts: one per language, so switching `--locale`
    /// doesn't relaunch. nil (as saved) means the slot as a whole.
    var locale: String?
    var backend: String?        // nil: the Mac host; "sim": loupe's simulator
    var isSim: Bool { backend == Backend.sim.rawValue }
    var slotID: String { "\(bundleBase).loupe\(n)" }
    var dir: String { "\(Paths.slots)/\(slotID)\(isSim ? "-sim" : "")" }
    /// The host's Unix domain socket (mode 0600, in a 0700 folder).
    var socket: String { "\(Paths.sockets)/\(shortHash(slotID + worktree + (locale.map { "|" + $0 } ?? "") + (isSim ? "|sim" : ""))).sock" }
    /// The host's stdout and stderr.
    var hostLog: String { "\(dir)/host\(locale.map { "-" + $0 } ?? "").log" }
    /// This slot's host for one language.
    func host(_ locale: String) -> SlotRecord { var s = self; s.locale = locale; return s }
}

struct GlobalState: Codable {
    var slots: [SlotRecord] = []

    static func load() -> GlobalState {
        guard let d = FileManager.default.contents(atPath: Paths.statePath),
              let s = try? JSONDecoder().decode(GlobalState.self, from: d) else { return GlobalState() }
        return s
    }

    func save() throws {
        try mkdirp(Paths.cache)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: URL(fileURLWithPath: Paths.statePath), options: .atomic)
    }

    /// Returns this worktree's slot, assigning the lowest free slot number.
    static func slot(bundleBase: String, worktree: String) throws -> SlotRecord {
        try withLock("state") {
            var s = load()
            let backend = Backend.current == .sim ? Backend.sim.rawValue : nil
            if let r = s.slots.first(where: { $0.bundleBase == bundleBase && $0.worktree == worktree && $0.backend == backend }) { return r }
            let usedN = Set(s.slots.filter { $0.bundleBase == bundleBase && $0.backend == backend }.map(\.n))
            let n = (1...).first { !usedN.contains($0) }!
            var r = SlotRecord(bundleBase: bundleBase, n: n, worktree: worktree)
            r.backend = backend
            s.slots.append(r)
            try s.save()
            return r
        }
    }

    static func update(_ record: SlotRecord) throws {
        var record = record
        record.locale = nil   // the record is the slot's, whichever host it came from
        try withLock("state") {
            var s = load()
            s.slots.removeAll { $0.slotID == record.slotID && $0.backend == record.backend }
            s.slots.append(record)
            try s.save()
        }
    }

    static func release(_ record: SlotRecord) throws {
        try withLock("state") {
            var s = load()
            s.slots.removeAll { $0.slotID == record.slotID && $0.backend == record.backend }
            try s.save()
        }
    }
}

/// A value shared between threads, behind a lock.
final class Locked<T>: @unchecked Sendable {
    private var stored: T
    private let lock = NSLock()
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; body(&stored) }
}
