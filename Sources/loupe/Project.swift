// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation
import CryptoKit

/// .loupe.json at the repository root, written by `loupe init`.
struct Config: Codable {
    var project: String?          // App.xcodeproj or ios/App.xcodeproj (relative to the repo root)
    var workspace: String?        // App.xcworkspace (CocoaPods, multi-project): built with -workspace instead
    var scheme: String
    var appTarget: String
    var fixtures: String?         // the fixtures file (default Loupe/Fixtures.swift); never part of the app's build
    var sourceDirs: [String]      // scanned for edited files on `loupe reload`
    var device: String = "iphone" // default canvas: iphone | iphone-small | iphone-max | ipad
    var jobs: Int?                // xcodebuild -jobs (default 4; LOUPE_JOBS wins)
    var hostIdleMinutes: Int?     // hosts exit after this long without requests (default 30; LOUPE_HOST_IDLE_MINUTES wins)
    var diskLimitGB: Double?      // everything loupe keeps on this Mac (default 25; LOUPE_DISK_LIMIT_GB wins)
    var packages: [String]?       // local Swift packages whose views hot reload can patch (relative to root)
    var idiom: String?            // "phone": phone canvases also get the phone idiom (default: the Mac's iPad idiom)
    var checks: Checks?
    var hide: [String]?           // elements left out of trees and checks: "#id" or part of a label
    var embeddedBundles: Bool?    // keep app extensions and the watch app in the slot (default true)
    var settle: Settle?           // "finish" (default): fast-forward animations until the screen holds still;
                                  // "off": no fast-forward; a number: finish, then wait that many ms more
    var locale: String?           // the host's language, e.g. "de" or "pt-BR" (default: the app's development region)
    var region: String?           // the host's region, e.g. "CH" (default: the locale's own, if it has one)
    var storekit: String?         // a .storekit file: not supported yet (see docs/engine-notes.md); `up` says so
    var isolate: Bool?            // hosts get a sandbox of their own: write only their slot, read only their worktree
    var previews: Bool?           // fixtures from #Preview blocks and the App's root view (default true)
    var iosStyle: Bool?           // the Mac backend's iOS style pack: iOS colours, no font smoothing (default true)
    var backend: String?          // "sim" (default when a simulator runtime is installed) or "mac"
    var simIdleMinutes: Int?      // loupe's simulator shuts down after this long unused (default 20; LOUPE_SIM_IDLE_MINUTES wins)
    var network: Network?

    /// `"network": "replay"` (or record, allow, block), or an object with
    /// `mode`, `allow` (hosts always live) and `stub` (URL glob -> file).
    struct Network: Codable {
        var mode: String?             // replay (default) | record | allow | block
        var allow: [String]?          // hosts or URLs (globs) that always go to the network
        var stub: [String: String]?   // URL glob -> file (relative to the repo) served instead
        var block: Bool?              // simless's switch: false means allow

        init(mode: String?) { self.mode = mode }
        init(from decoder: Decoder) throws {
            if let mode = try? decoder.singleValueContainer().decode(String.self) { self.mode = mode; return }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mode = try c.decodeIfPresent(String.self, forKey: .mode)
            allow = try c.decodeIfPresent([String].self, forKey: .allow)
            stub = try c.decodeIfPresent([String: String].self, forKey: .stub)
            block = try c.decodeIfPresent(Bool.self, forKey: .block)
        }
    }

    /// `"settle": "finish"`, `"off"`, or extra milliseconds (with finish).
    struct Settle: Codable {
        var finish = true
        var ms: Double?

        init(finish: Bool = true, ms: Double? = nil) { self.finish = finish; self.ms = ms }
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let ms = try? c.decode(Double.self) { self.ms = ms; return }
            let s = try c.decode(String.self)
            guard let parsed = Settle.parse(s) else { throw LoupeError("settle must be \"finish\", \"off\" or milliseconds, not \"\(s)\"") }
            self = parsed
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            if let ms { try c.encode(ms) } else { try c.encode(finish ? "finish" : "off") }
        }
        static func parse(_ s: String) -> Settle? {
            switch s {
            case "finish": return Settle()
            case "off", "none", "live": return Settle(finish: false)
            default: return Double(s).map { Settle(ms: $0) }
            }
        }
    }

    struct Checks: Codable {
        var minTapTarget: Double?     // points (default 44)
        var ignore: [String]?         // issues containing any of these strings aren't reported
    }

    static let defaultFixtures = "Loupe/Fixtures.swift"
    var fixturesFile: String { fixtures ?? Self.defaultFixtures }
    /// The .xcodeproj or .xcworkspace the build uses, for messages.
    var container: String { workspace ?? project ?? "?" }
}

/// One checkout (repository or git worktree) of an app.
struct Workspace {
    let root: String
    let config: Config

    static let configName = ".loupe.json"
    /// Settings every build of the app and its packages' tests shares, so
    /// they reuse each other's work in one build folder.
    static let buildSettings = [
        "-skipMacroValidation", "-skipPackagePluginValidation",
        "CODE_SIGNING_ALLOWED=NO", "COMPILATION_CACHE_ENABLE_CACHING=YES",
        // One content-addressed cache for every worktree: a new
        // worktree's first build reuses what the others compiled.
        "COMPILATION_CACHE_CAS_PATH=\(Paths.cache)/CompilationCache",
        // Nothing searches the index of these builds, and nothing reads their
        // debug info: failures name their file and line from the source,
        // crashes their functions from the symbol table. Without it builds are
        // faster and test bundles a fraction of the size.
        "COMPILER_INDEX_STORE_ENABLE=NO", "GCC_GENERATE_DEBUGGING_SYMBOLS=NO",
        // Code can tell a loupe build apart at compile time, the way it tells
        // a simulator's: `#if targetEnvironment(simulator) || LOUPE` (a mock
        // store, say). `targetEnvironment(simulator)` is false here, a device build.
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) \(Self.condition)",
    ]
    static let condition = "LOUPE"
    /// The device slice of the app: it needs no Mac destination (none exists
    /// in a VM), and no project variant.
    static let destination = "generic/platform=iOS"

    /// xcodebuild's -jobs: LOUPE_JOBS, then `jobs` in .loupe.json, then 4,
    /// so a build never takes every core of a shared Mac.
    var jobs: Int { ProcessInfo.processInfo.environment["LOUPE_JOBS"].flatMap(Int.init) ?? config.jobs ?? 4 }

    /// `-workspace W` or `-project P`, relative to the repo root.
    var containerArgs: [String] {
        if let w = config.workspace { return ["-workspace", w] }
        return ["-project", config.project ?? ""]
    }

    static func findRoot(from start: String = FileManager.default.currentDirectoryPath) -> String? {
        var url = URL(fileURLWithPath: start)
        while url.path != "/" {
            if exists(url.appendingPathComponent(configName).path) { return url.path }
            url.deleteLastPathComponent()
        }
        return nil
    }

    static func load() throws -> Workspace {
        guard let root = findRoot() else { throw LoupeError("no \(configName) found; run `loupe init` in your app's repository") }
        let ws = try load(at: root)
        // When this worktree last used loupe, for evicting caches nobody uses.
        if exists(ws.work) { FileManager.default.createFile(atPath: "\(ws.work)/last-used", contents: nil) }
        return ws
    }

    static func load(at root: String) throws -> Workspace {
        let data = try Data(contentsOf: URL(fileURLWithPath: "\(root)/\(configName)"))
        return Workspace(root: root, config: try JSONDecoder().decode(Config.self, from: data))
    }

    /// Local packages (relative to root): from the config, else the ones the
    /// project references now (a package added after `loupe init` counts).
    var packages: [String] { config.packages ?? projects.flatMap { Self.localPackages(root: root, project: $0) } }

    /// The projects the build uses: the project, or the workspace's (Pods aside).
    var projects: [String] {
        if let p = config.project { return [p] }
        guard let w = config.workspace else { return [] }
        return Self.workspaceProjects(root: root, workspace: w).filter { !$0.hasSuffix("Pods.xcodeproj") }
    }

    /// The .xcodeproj files a workspace lists (relative to the repo root).
    static func workspaceProjects(root: String, workspace: String) -> [String] {
        let data = (try? String(contentsOfFile: "\(root)/\(workspace)/contents.xcworkspacedata", encoding: .utf8)) ?? ""
        let base = (workspace as NSString).deletingLastPathComponent
        guard let re = try? NSRegularExpression(pattern: #"location\s*=\s*"(group|container|self|absolute):([^"]+\.xcodeproj)""#) else { return [] }
        return re.matches(in: data, range: NSRange(data.startIndex..., in: data)).compactMap { m -> String? in
            guard let kind = Range(m.range(at: 1), in: data), let path = Range(m.range(at: 2), in: data) else { return nil }
            let p = String(data[path])
            if data[kind] == "absolute" { return p }
            let rel = base.isEmpty ? p : "\(base)/\(p)"
            return URL(fileURLWithPath: "\(root)/\(rel)").standardizedFileURL.path
                .replacingOccurrences(of: URL(fileURLWithPath: root).standardizedFileURL.path + "/", with: "")
        }
    }

    static func localPackages(root: String, project: String) -> [String] {
        let projectDir = (project as NSString).deletingLastPathComponent
        // Paths relative to the project's directory: the JSON project's local
        // packages, or `relativePath` of XCLocalSwiftPackageReference entries.
        let paths: [String]
        if let json = XCProject.load("\(root)/\(project)") {
            paths = json.packages
        } else {
            let pbx = (try? String(contentsOfFile: "\(root)/\(project)/project.pbxproj", encoding: .utf8)) ?? ""
            guard let re = try? NSRegularExpression(pattern: #"isa = XCLocalSwiftPackageReference;\s*relativePath = "?([^";]+)"?;"#) else { return [] }
            paths = re.matches(in: pbx, range: NSRange(pbx.startIndex..., in: pbx)).compactMap {
                Range($0.range(at: 1), in: pbx).map { String(pbx[$0]) }
            }
        }
        return paths
        .map { projectDir.isEmpty ? $0 : "\(projectDir)/\($0)" }
        // Standardize both sides: it also drops /private from /private/tmp paths.
        .map { URL(fileURLWithPath: "\(root)/\($0)").standardizedFileURL.path
            .replacingOccurrences(of: URL(fileURLWithPath: root).standardizedFileURL.path + "/", with: "") }
        .filter { exists("\(root)/\($0)/Package.swift") }
    }

    var work: String { Paths.workDir(forWorktree: root) }
    var idleMinutes: Int { ProcessInfo.processInfo.environment["LOUPE_HOST_IDLE_MINUTES"].flatMap(Int.init) ?? config.hostIdleMinutes ?? 30 }
    var derivedData: String { "\(work)/DerivedData" }
    var products: String { "\(derivedData)/Build/Products" }
    /// The build's products for this backend: Debug-iphoneos or Debug-iphonesimulator.
    var productsIphoneos: String { "\(products)/Debug-\(Backend.current.platform)" }

    var buildLog: String { "\(work)/build\(Backend.current.suffix).log" }
    var settingsPath: String { "\(work)/settings\(Backend.current.suffix).json" }

    /// The project's JSON file (`project.xcproj`, Xcode 27), or nil for a project.pbxproj.
    var xcproject: XCProject? { config.project.flatMap { XCProject.load("\(root)/\($0)") } }

    /// The directory containing the .xcodeproj or .xcworkspace.
    var projectDir: String {
        let dir = (config.container as NSString).deletingLastPathComponent
        return dir.isEmpty ? root : "\(root)/\(dir)"
    }
    var projectBase: String { ((config.container as NSString).lastPathComponent as NSString).deletingPathExtension }

    // MARK: - Build

    /// Full Debug build of the app's device slice, unsigned (slots are signed
    /// ad hoc by loupe). `-jobs` caps its parallelism and the machine-wide
    /// build lock keeps it the only loupe build on this Mac.
    func build() throws {
        try mkdirp(work)
        // Lets garbage collection find build caches whose worktree is gone.
        try root.write(toFile: "\(work)/worktree.txt", atomically: true, encoding: .utf8)
        try withBuildLock {
            let t = now()
            Log.step("building \(config.scheme) for \(Backend.current == .sim ? "the iOS Simulator" : "iOS"), -jobs \(jobs) (log: \(buildLog))")
            let r = try Cleanup.retryingPoisonedCache {
                try Shell.run(["xcodebuild", "build"] + containerArgs + ["-scheme", config.scheme, "-configuration", "Debug",
                               "-destination", Backend.current.destination, "-derivedDataPath", derivedData, "-jobs", String(jobs)] + Self.buildSettings
                               // Apple Silicon only: no x86_64 simulator slice (binary frameworks often lack one, and it doubles the build).
                               + (Backend.current == .sim ? ["ARCHS=arm64"] : []),
                              cwd: root, logPath: buildLog)
            }
            guard r.code == 0 else {
                throw LoupeError("build failed (log: \(buildLog)):\n" + Patch.compilerErrors(r.out))
            }
            Log.step("built in \(secs(t))")
        }
        try captureSettings()
    }

    // MARK: - Build settings needed to compile patches

    struct Settings: Codable {
        var moduleName: String
        var deploymentTarget: String
        var swiftVersion: String
        var defaultIsolation: String?
        var upcomingFeatures: [String]
        var conditions: [String]
        var bundleID: String
        var team: String? = nil
        var wrapperName: String
        var deviceFamily: String? = nil   // TARGETED_DEVICE_FAMILY: "1" is iPhone only
        var developmentRegion: String? = nil   // the built Info.plist's CFBundleDevelopmentRegion
    }

    /// The idiom phone canvases render with: `--idiom`, then `"idiom"`, then
    /// the phone's for an iPhone-only app (what it gets on an iPhone), else the
    /// Mac's iPad idiom. nil means the iPad idiom.
    func phoneIdiom(_ flag: String?) -> String? {
        let chosen = flag ?? config.idiom ?? ((try? settings().deviceFamily)?.trimmingCharacters(in: .whitespaces) == "1" ? "phone" : nil)
        return chosen == "phone" ? "phone" : nil
    }

    private func captureSettings() throws {
        // By scheme with the build's own destination and derived-data path (so it
        // never touches the default DerivedData). Some schemes resolve no
        // destination this way ("Found no destinations"); then query the target
        // directly (projects only), which can't take -derivedDataPath, and clean up after it.
        var attempts: [[String]] = [containerArgs + ["-scheme", config.scheme, "-destination", Backend.current.destination, "-derivedDataPath", derivedData]]
        if let p = config.project { attempts.append(["-project", p, "-target", config.appTarget, "-sdk", Backend.current.platform]) }
        var bs: [String: String]?
        var lastError = ""
        for extra in attempts where bs == nil {
            let r = try withDefaultDerivedDataGuard(projectNames: [projectBase]) {
                try Shell.run(["xcodebuild", "-showBuildSettings", "-json", "-configuration", "Debug"] + extra, cwd: root, stdoutOnly: true)
            }
            guard r.code == 0, let start = r.out.firstIndex(of: "["),
                  let arr = try? JSONSerialization.jsonObject(with: Data(r.out[start...].utf8)) as? [[String: Any]] else {
                lastError = "xcodebuild -showBuildSettings \(extra.joined(separator: " ")) failed (exit \(r.code))"
                continue
            }
            // The app target by name; else (a workspace scheme named otherwise) the
            // one application the scheme builds.
            let all = arr.compactMap { $0["buildSettings"] as? [String: String] }
            bs = arr.first { $0["target"] as? String == config.appTarget }?["buildSettings"] as? [String: String]
                ?? all.first { $0["PRODUCT_TYPE"] == "com.apple.product-type.application" && $0["PLATFORM_NAME"] != "macosx" }
            if bs == nil { lastError = "no build settings for target \(config.appTarget)" }
        }
        guard let bs else { throw LoupeError("could not read build settings for \(config.appTarget): \(lastError)") }
        if bs["ENABLE_TESTABILITY"] == "NO" {
            Log.info("note: \(config.appTarget) builds Debug with ENABLE_TESTABILITY=NO; fixtures and patches `@testable import` the app, so internal types won't resolve")
        }
        var features: [String] = []
        for (k, v) in bs where k.hasPrefix("SWIFT_UPCOMING_FEATURE_") && v == "YES" {
            // SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY -> MemberImportVisibility
            features.append(k.dropFirst("SWIFT_UPCOMING_FEATURE_".count).split(separator: "_")
                .map { $0.prefix(1) + $0.dropFirst().lowercased() }.joined())
        }
        if bs["SWIFT_APPROACHABLE_CONCURRENCY"] == "YES" {
            features += ["NonisolatedNonsendingByDefault", "InferIsolatedConformances"]
        }
        var s = Settings(
            moduleName: bs["PRODUCT_MODULE_NAME"] ?? config.appTarget,
            deploymentTarget: bs["IPHONEOS_DEPLOYMENT_TARGET"] ?? "17.0",
            swiftVersion: (bs["SWIFT_VERSION"] ?? "5").split(separator: ".").first.map(String.init) ?? "5",
            defaultIsolation: bs["SWIFT_DEFAULT_ACTOR_ISOLATION"],
            upcomingFeatures: Array(Set(features)).sorted(),
            // As the build has them: patches must see the same `#if`s.
            conditions: Array(Set((bs["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] ?? "DEBUG").split(separator: " ").map(String.init) + [Self.condition])).sorted(),
            bundleID: bs["PRODUCT_BUNDLE_IDENTIFIER"] ?? "",
            team: bs["DEVELOPMENT_TEAM"],
            wrapperName: bs["WRAPPER_NAME"] ?? "\(config.appTarget).app",
            deviceFamily: bs["TARGETED_DEVICE_FAMILY"])
        guard !s.bundleID.isEmpty else {
            throw LoupeError("\(config.appTarget) needs a PRODUCT_BUNDLE_IDENTIFIER")
        }
        // The language the app is written in, from the Info.plist the build made
        // (CFBundleDevelopmentRegion, usually $(DEVELOPMENT_LANGUAGE)).
        let info = NSDictionary(contentsOfFile: "\(productsIphoneos)/\(s.wrapperName)/Info.plist")
        s.developmentRegion = (info?["CFBundleDevelopmentRegion"] as? String).flatMap { $0.hasPrefix("$(") ? nil : $0 }
            ?? bs["DEVELOPMENT_LANGUAGE"]
        try JSONEncoder().encode(s).write(to: URL(fileURLWithPath: settingsPath))
    }

    func settings() throws -> Settings {
        guard let d = FileManager.default.contents(atPath: settingsPath) else {
            throw LoupeError("not built yet; run `loupe up`")
        }
        return try JSONDecoder().decode(Settings.self, from: d)
    }

    var snapshotPath: String { "\(work)/sources\(Backend.current.suffix).json" }
    var snapshotDir: String { "\(work)/snapshot\(Backend.current.suffix)" }

    // MARK: - Network, language, render options

    static let networkModes = ["replay", "record", "allow", "block"]

    /// `--network`, then .loupe.json, then LOUPE_NETWORK, then replay.
    func networkMode(_ flag: String?) throws -> String {
        let env = ProcessInfo.processInfo.environment["LOUPE_NETWORK"]
        let n = config.network
        let mode = flag ?? n?.mode ?? (n?.block == false ? "allow" : n?.block == true ? "block" : nil) ?? env ?? "replay"
        guard Self.networkModes.contains(mode) else {
            throw LoupeError("unknown network mode '\(mode)'; one of \(Self.networkModes.joined(separator: ", "))")
        }
        return mode
    }

    /// Recorded responses: Loupe/Network, next to the fixtures file.
    var networkDir: String { "\(root)/\((config.fixturesFile as NSString).deletingLastPathComponent)/Network" }

    /// The host's language: `--locale`, then .loupe.json `locale`, then the
    /// app's development region (CFBundleDevelopmentRegion), then English.
    func locale(_ flag: String?) -> String {
        if let flag, !flag.isEmpty { return flag }
        if let l = config.locale, !l.isEmpty { return l }
        return (try? settings().developmentRegion).flatMap { $0 } ?? "en"
    }

    /// The options every render and act shares, from flags and .loupe.json.
    func renderOptions(_ args: Args, device: String, dark: Bool) throws -> Render.Options {
        var o = Render.Options(dark: dark, device: device, landscape: args.flags.contains("--landscape"), json: args.flags.contains("--json"))
        o.textSize = args.values["--text-size"]
        let settle = try args.values["--settle"].map { s -> Config.Settle in
            guard let v = Config.Settle.parse(s) else { throw LoupeError("--settle takes finish, off or milliseconds, not '\(s)'") }
            return v
        } ?? config.settle ?? Config.Settle()
        o.finish = settle.finish
        o.settle = settle.ms
        o.network = try networkMode(args.values["--network"])
        if let f = args.values["--frames"] {
            let times = f.split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard !times.isEmpty, times.allSatisfy({ $0 != nil && $0! >= 0 && $0! <= 10_000 }) else {
                throw LoupeError("--frames takes milliseconds after mount, e.g. 0,80,160,320 (each at most 10000)")
            }
            o.frames = times.compactMap { $0 }
        }
        o.idiom = phoneIdiom(args.values["--idiom"])
        o.checks = config.checks ?? .init()
        o.hide = config.hide ?? []
        return o
    }
    var fixturesPath: String { "\(root)/\(config.fixturesFile)" }

    /// The app's sources plus every local package module's: edits anywhere in
    /// them are detected, and the patch-scope graph spans all of them.
    func swiftSources() -> [String] {
        var out: [String] = []
        let dirs = config.sourceDirs.map { $0 == "." ? root : "\(root)/\($0)" } + Packages.modules(ws: self).map(\.dir)
        let skip: Set<String> = ["Pods", "node_modules", "Carthage", "DerivedData", ".build", "build"]
        for base in Array(Set(dirs)) {
            guard let e = FileManager.default.enumerator(atPath: base) else { continue }
            while let rel = e.nextObject() as? String {
                let name = (rel as NSString).lastPathComponent
                if skip.contains(name) || name.hasPrefix(".") || name.hasSuffix(".xcodeproj") || name.hasSuffix(".xcworkspace") { e.skipDescendants(); continue }
                if rel.hasSuffix(".swift") { out.append("\(base)/\(rel)") }
            }
        }
        // The fixtures file lives outside the app's sources; its edits count too.
        if exists(fixturesPath) { out.append(fixturesPath) }
        return Array(Set(out)).sorted()
    }

    static func digest(_ path: String) -> String? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// Records source contents as of a build. Taken before the build starts, so
    /// edits made while it runs still count as changed afterwards. Returns the
    /// sources' id (see `sourcesID`). A failed build puts the previous record
    /// back (`restoreSnapshot`), and only a build that worked drops the copies
    /// the previous record used (`pruneSnapshotCopies`).
    @discardableResult
    func snapshotSources() throws -> String {
        var hashes: [String: String] = [:]
        for f in swiftSources() { hashes[f] = Self.digest(f) }
        try mkdirp(work)
        try JSONEncoder().encode(hashes).write(to: URL(fileURLWithPath: snapshotPath))
        // A copy of each file as built (APFS clones, by content), so hot reload
        // can tell which declarations an edit changed.
        let dir = snapshotDir
        try mkdirp(dir)
        for (f, h) in hashes where !exists("\(dir)/\(h).swift") { try? FileManager.default.copyItem(atPath: f, toPath: "\(dir)/\(h).swift") }
        return sourcesID(hashes)
    }

    /// After a failed build: the record (and so the copies) of the build the host still runs.
    func restoreSnapshot(_ previous: Data?) {
        if let previous { try? previous.write(to: URL(fileURLWithPath: snapshotPath)) }
        else { try? FileManager.default.removeItem(atPath: snapshotPath) }
    }

    /// After a build that worked: copies no file of it has any more.
    func pruneSnapshotCopies() {
        let keep = Set(snapshot().values.map { "\($0).swift" })
        let dir = snapshotDir, fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !keep.contains(name) { try? fm.removeItem(atPath: "\(dir)/\(name)") }
    }

    /// The sources as of the last full build: path -> digest.
    func snapshot() -> [String: String] {
        FileManager.default.contents(atPath: snapshotPath).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// An id for a set of Swift sources (paths relative to the worktree, and
    /// contents): the same sources give the same id, wherever they're synced to.
    func sourcesID(_ hashes: [String: String]) -> String {
        let lines = hashes.map { (path, digest) in
            (path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path) + " " + digest
        }.sorted().joined(separator: "\n")
        return SHA256.hash(data: Data(lines.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The id of the Swift sources as they are now.
    func currentSourcesID() -> String {
        sourcesID(Dictionary(uniqueKeysWithValues: swiftSources().map { ($0, Self.digest($0) ?? "") }))
    }

    /// The file's text as of the last full build, when there's a copy of it.
    func snapshotText(of path: String) -> String? {
        guard let h = snapshot()[path] else { return nil }
        return try? String(contentsOfFile: "\(snapshotDir)/\(h).swift", encoding: .utf8)
    }

    /// Swift files whose contents differ from the last full build. Content, not
    /// mtime: git checkouts and stashes touch files without changing them.
    func changedSources() -> [String] {
        let snap = (FileManager.default.contents(atPath: snapshotPath))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        return swiftSources().filter { snap[$0] == nil || snap[$0] != Self.digest($0) }
    }
}
