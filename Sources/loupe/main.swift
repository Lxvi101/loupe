// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

let version = "0.1.0"

let usage = """
loupe: render an iOS/iPadOS app's real screens in ~2 s, without the Simulator, for coding agents.

  loupe init [--project P | --workspace W] [--scheme S] [--fixtures F] [--force]
        add Loupe/Fixtures.swift and .loupe.json; the app's sources and project stay untouched
  loupe doctor [--json]             check Xcode, macOS and disk
  loupe up [--json]                 build (Debug, -jobs 4, one loupe build per Mac at a time) for the backend,
        then start this worktree's headless host and load the fixtures
  loupe render <fixture|all>        render and print the accessibility tree + issues
        [--device iphone|iphone-small|iphone-max|ipad] [--landscape] [--dark] [--matrix]
        [--png <file|dir/>] [--json] [--locale <lang, e.g. de>] [--text-size xs…xxxl|ax1…ax5]
        [--idiom phone] [--network replay|record|allow|block] [--settle finish|off|<ms>] [--frames <ms,ms,…>]
        --matrix: light+dark × iphone, iphone-small, ipad
        --network: replay (default) serves Loupe/Network recordings, record fetches and saves, allow fetches, block
        --settle: finish (default) renders animations' end state; <ms> waits that much more; off reads the first frame
        --frames 0,100,200: one PNG per time after mount, animations at real speed
  loupe reload [files...]           after edits: patch the edited views into the host (~2 s), or rebuild
        [--render <fixture|all>] [--no-fallback] [--dry-run] [--json] (and render's options)
        with --render X, only X (and the screens the last patch covered) get the edit;
        other screens that reach it are listed as stale until the next full build
  loupe act <fixture> <step>...     render, then tap/type/swipe/longpress/wait, then print the tree + issues
        steps: tap "<label|#id>"  type "<#id|label>" "<text>"  swipe up|down|left|right [on "<label|#id>"]
               longpress "<label|#id>"  wait <ms>   (and render's options)
  loupe list [--json]               the fixtures the host has: Loupe/Fixtures.swift and #Preview blocks
  loupe status [--json]             hosts and disk use
  loupe down [--all]                stop this worktree's host (or every worktree's); it starts again on next use
  loupe clean [--all]               remove this worktree's host, slot and build cache (--all: everything loupe made)
  loupe sim status|boot|shutdown|reset   loupe's one shared iOS Simulator device (reset erases only it)
  loupe calibrate [fixture...] [--update] [--probes] [--ios-style on|off] [--png dir] [--json]
        render on both backends and diff element frames and pixels (the simulator is the oracle);
        --update regenerates Styles/ios-<version>.json, the iOS colours the Mac backend's style pack uses
  loupe skill install [--all|--claude|--codex|--cursor|--agy] [--project DIR]
        install the agent skill (skills/loupe) for the coding agents on this machine
  loupe version                     version, Xcode and macOS (include in bug reports)
  --color-space srgb|p3             PNGs are converted to and tagged with this space (default srgb)
  --ios-style on|off                Mac backend: iOS colours and no font smoothing (default on)
  --backend sim|mac                 any command: render in loupe's simulator (iOS's own frameworks,
                                    default when a simulator runtime is installed) or as a Mac process
  -v, --verbose                     show every command loupe runs
"""

struct Args {
    var positional: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    init(_ raw: [String]) {
        let valued: Set<String> = ["--device", "--png", "--render", "--scheme", "--project", "--workspace", "--fixtures",
                                   "--locale", "--text-size", "--idiom", "--settle", "--source-dir", "--network", "--frames", "--backend", "--ios-style", "--color-space"]
        var i = 0
        while i < raw.count {
            let a = raw[i]
            if valued.contains(a), i + 1 < raw.count { values[a] = raw[i + 1]; i += 2; continue }
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "="), valued.contains(String(a[..<eq])) {
                values[String(a[..<eq])] = String(a[a.index(after: eq)...]); i += 1; continue
            }
            if a.hasPrefix("-") { flags.insert(a) } else { positional.append(a) }
            i += 1
        }
    }
}

// MARK: - init

/// Where the app is built from: an .xcworkspace (CocoaPods, several projects)
/// or an .xcodeproj, relative to the repo root.
struct Container {
    let path: String
    let isWorkspace: Bool
}

func cmdInit(_ args: Args) throws {
    let cwd = FileManager.default.currentDirectoryPath
    let root = (try? Shell.check(["git", "-C", cwd, "rev-parse", "--show-toplevel"]))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? cwd
    let fm = FileManager.default
    let container: Container
    if let w = args.values["--workspace"] { container = Container(path: w, isWorkspace: true) }
    else if let p = args.values["--project"] { container = Container(path: p, isWorkspace: false) }
    else { container = try findContainer(in: root) }
    guard exists("\(root)/\(container.path)") else { throw LoupeError("\(container.path) not found in \(root)") }
    if !container.isWorkspace {
        guard XCProject.load("\(root)/\(container.path)") != nil || exists("\(root)/\(container.path)/project.pbxproj") else {
            throw LoupeError("\(container.path) is not an Xcode project")
        }
    }
    let containerDir = (container.path as NSString).deletingLastPathComponent        // "" or e.g. "ios"
    let base = ((container.path as NSString).lastPathComponent as NSString).deletingPathExtension
    func inDir(_ dir: String, _ p: String) -> String { dir.isEmpty ? p : "\(dir)/\(p)" }

    // `-list` can't take -derivedDataPath and may create a folder in the default
    // DerivedData; the guard removes one only if this call created it.
    let listing = try withDefaultDerivedDataGuard(projectNames: [base]) {
        try Shell.check(["xcodebuild", "-list", "-json", container.isWorkspace ? "-workspace" : "-project", container.path],
                        cwd: root, stdoutOnly: true)
    }
    guard let start = listing.firstIndex(of: "{"),
          let json = try JSONSerialization.jsonObject(with: Data(listing[start...].utf8)) as? [String: Any],
          let p = (json["project"] ?? json["workspace"]) as? [String: Any] else { throw LoupeError("could not list \(container.path)") }
    let schemes = (p["schemes"] as? [String] ?? []).filter { !$0.hasPrefix("Pods-") }
    var targets = p["targets"] as? [String] ?? []
    // A workspace lists schemes only; its app project (not Pods) has the targets.
    let appProject: String? = container.isWorkspace
        ? Workspace.workspaceProjects(root: root, workspace: container.path).first { !$0.hasSuffix("Pods.xcodeproj") }
        : container.path
    if container.isWorkspace, let appProject,
       let out = try? withDefaultDerivedDataGuard(projectNames: [((appProject as NSString).lastPathComponent as NSString).deletingPathExtension], {
           try Shell.check(["xcodebuild", "-list", "-json", "-project", appProject], cwd: root, stdoutOnly: true)
       }), let s = out.firstIndex(of: "{"),
       let j = try? JSONSerialization.jsonObject(with: Data(out[s...].utf8)) as? [String: Any] {
        targets = (j["project"] as? [String: Any])?["targets"] as? [String] ?? []
    }
    // A workspace lists its packages' schemes too: the app's is named like the
    // workspace or its app project, or after one of that project's targets.
    let projectBase = appProject.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
    let scheme = args.values["--scheme"]
        ?? [base, projectBase].compactMap { $0 }.first(where: schemes.contains)
        ?? schemes.first(where: targets.contains)
        ?? schemes.first ?? base
    let appTarget = targets.contains(scheme) ? scheme : ([base, projectBase].compactMap { $0 }.first(where: targets.contains) ?? scheme)

    // The app's sources: an xcodegen spec says; else the folder named like the
    // target next to the project; else the top folder of the file holding the
    // app's entry point (`@main` App or app delegate).
    let projectDir = appProject.map { ($0 as NSString).deletingLastPathComponent } ?? containerDir
    var sourceDirs: [String] = []
    if let dir = args.values["--source-dir"] { sourceDirs = [dir] }
    if sourceDirs.isEmpty { sourceDirs = xcodegenSources(root: root, projectDir: projectDir, target: appTarget) }
    if sourceDirs.isEmpty {
        if fm.fileExists(atPath: "\(root)/\(inDir(projectDir, appTarget))") { sourceDirs = [inDir(projectDir, appTarget)] }
        else if let folder = mainAppFolder(in: projectDir.isEmpty ? root : "\(root)/\(projectDir)") { sourceDirs = [inDir(projectDir, folder)] }
        else { sourceDirs = [projectDir.isEmpty ? "." : projectDir] }
    }

    // Local Swift packages the project references: their views can be hot-reloaded too.
    let packages = Workspace.localPackages(root: root, project: appProject ?? container.path)

    // An existing .loupe.json is kept; --force writes a fresh one.
    let configPath = "\(root)/\(Workspace.configName)"
    let existing = args.flags.contains("--force") ? nil : (try? Workspace.load(at: root))?.config
    var config = existing ?? Config(project: container.isWorkspace ? nil : container.path,
                                    workspace: container.isWorkspace ? container.path : nil,
                                    scheme: scheme, appTarget: appTarget, sourceDirs: sourceDirs,
                                    packages: packages.isEmpty ? nil : packages)
    if existing == nil {
        if let f = args.values["--fixtures"] { config.fixtures = f }
        else if !containerDir.isEmpty { config.fixtures = "\(containerDir)/\(Config.defaultFixtures)" }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(config).write(to: URL(fileURLWithPath: configPath))
    }

    let fixtures = "\(root)/\(config.fixturesFile)"
    let newFixtures = !fm.fileExists(atPath: fixtures)
    if newFixtures {
        try mkdirp((fixtures as NSString).deletingLastPathComponent)
        try fm.copyItem(atPath: "\(Paths.toolRoot)/Templates/Fixtures.swift", toPath: fixtures)
    }
    let configLine = existing != nil ? "kept \(Workspace.configName) (--force rewrites it)"
        : "wrote \(Workspace.configName): \(container.isWorkspace ? "workspace" : "project") \(container.path), scheme \(scheme), app \(appTarget), sources \(sourceDirs.joined(separator: ", "))\(packages.isEmpty ? "" : ", packages " + packages.joined(separator: ", "))"
    print("""
        \(configLine)
        \(newFixtures ? "wrote" : "kept") \(config.fixturesFile)

        Nothing in the app changes: loupe compiles \(config.fixturesFile) into its own dylib
        (`@testable import` of the app) and loads it into the headless host, for SwiftUI and UIKit apps alike.

        Next:
          1. Register screens in \(config.fixturesFile): r.add("Name") { SomeView(...) } or { SomeViewController(...) }.
          2. loupe up, then loupe render all (--png dir/ for images).
          3. Agents: `loupe skill install` (once per machine) teaches them the workflow.
        """)
}

/// The .xcworkspace or .xcodeproj at the repository root, or in a subdirectory
/// (e.g. ios/). A workspace wins over a project at the same depth: CocoaPods
/// and multi-project setups only build through it.
func findContainer(in root: String) throws -> Container {
    let skip: Set<String> = ["Pods", "node_modules", "Carthage", "DerivedData", "build", ".build", "vendor", "Examples"]
    var found: [(path: String, depth: Int, workspace: Bool)] = []
    func scan(_ rel: String, _ depth: Int) {
        let dir = rel.isEmpty ? root : "\(root)/\(rel)"
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
            let path = rel.isEmpty ? name : "\(rel)/\(name)"
            if name.hasSuffix(".xcodeproj") {
                found.append((path, depth, false))
            } else if name.hasSuffix(".xcworkspace") {
                found.append((path, depth, true))
            } else if depth < 3, !name.hasPrefix("."), !skip.contains(name),
                      (try? FileManager.default.attributesOfItem(atPath: "\(dir)/\(name)")[.type] as? FileAttributeType) == .typeDirectory {
                scan(path, depth + 1)
            }
        }
    }
    scan("", 0)
    guard let shallowest = found.map(\.depth).min() else {
        let hint = exists("\(root)/project.yml") ? " (project.yml found: run `xcodegen generate` first)" : ""
        throw LoupeError("no .xcodeproj or .xcworkspace found in \(root) or its subdirectories\(hint)")
    }
    let level = found.filter { $0.depth == shallowest }
    let workspaces = level.filter(\.workspace)
    if workspaces.count == 1 { return Container(path: workspaces[0].path, isWorkspace: true) }
    if workspaces.count > 1 {
        throw LoupeError("several workspaces found (\(workspaces.map(\.path).joined(separator: ", "))); pass --workspace <path>")
    }
    let projects = level.map(\.path)
    guard projects.count == 1 else {
        throw LoupeError("several projects found (\(projects.joined(separator: ", "))); pass --project <path>")
    }
    return Container(path: projects[0], isWorkspace: false)
}

/// The app target's source folders from an xcodegen spec next to the project, if any.
func xcodegenSources(root: String, projectDir: String, target: String) -> [String] {
    let dir = projectDir.isEmpty ? root : "\(root)/\(projectDir)"
    guard exists("\(dir)/project.yml"),
          let dump = try? Shell.check(["xcodegen", "dump", "--type", "json", "--spec", "\(dir)/project.yml"], cwd: dir, stdoutOnly: true),
          let spec = try? JSONSerialization.jsonObject(with: Data(dump.utf8)) as? [String: Any],
          let targets = spec["targets"] as? [String: [String: Any]] else { return [] }
    let app = targets[target] ?? targets.sorted(by: { $0.key < $1.key })
        .first(where: { ($0.value["type"] as? String) == "application" })?.value
    let sources = (app?["sources"] as? [Any] ?? []).compactMap { ($0 as? String) ?? (($0 as? [String: Any])?["path"] as? String) }
    return sources.map { projectDir.isEmpty ? $0 : "\(projectDir)/\($0)" }.filter { exists("\(root)/\($0)") }
}

/// The top-level folder (relative to `dir`) of the file that declares the
/// app's entry point: a SwiftUI `@main` App, or a UIKit app delegate.
func mainAppFolder(in dir: String) -> String? {
    let skip: Set<String> = ["Pods", "node_modules", "Carthage", "DerivedData", "build", ".build", "vendor", "Loupe"]
    let entry = #"@main\s+(struct|final\s+class|class)\s+\w+\s*:\s*([\w.]+\s*,\s*)*(App|UIApplicationDelegate|UIResponder)\b|@UIApplicationMain"#
    guard let e = FileManager.default.enumerator(atPath: dir) else { return nil }
    while let rel = e.nextObject() as? String {
        let first = String(rel.split(separator: "/").first ?? "")
        if skip.contains(first) || first.hasPrefix(".") || first.hasSuffix(".xcodeproj") || first.hasSuffix(".xcworkspace") { e.skipDescendants(); continue }
        guard rel.hasSuffix(".swift"), rel.contains("/"),
              let s = try? String(contentsOfFile: "\(dir)/\(rel)", encoding: .utf8),
              s.range(of: entry, options: .regularExpression) != nil else { continue }
        return first
    }
    return nil
}

// MARK: - skill

/// `loupe skill install`: scripts/install-skills.sh does the work (it knows
/// where each agent reads skills); this passes the agents asked for.
func cmdSkill(_ args: Args) throws {
    guard args.positional.first == "install" else {
        throw LoupeError("usage: loupe skill install [--all|--claude|--codex|--cursor|--agy] [--project DIR]")
    }
    let home = ProcessInfo.processInfo.environment["LOUPE_HOME"] ?? "\(Paths.home)/.loupe"
    let candidates = ["\(home)/src/scripts/install-skills.sh", "\(Paths.toolRoot)/scripts/install-skills.sh"]
    let skill = "\(Paths.toolRoot)/skills/loupe/SKILL.md"
    guard let script = candidates.first(where: exists) else {
        throw LoupeError("""
            no scripts/install-skills.sh in \(Paths.toolRoot) or \(home)/src\(exists(skill) ? "" : ", and no skills/loupe either").
            Update the loupe checkout (git pull), or install the skill by hand: copy \(Paths.toolRoot)/skills/loupe
            to ~/.claude/skills/loupe (Claude Code) or ~/.agents/skills/loupe (Codex, Cursor, Gemini CLI).
            """)
    }
    let agents = ["--claude": "claude", "--codex": "codex", "--cursor": "cursor", "--agy": "agy"]
        .filter { args.flags.contains($0.key) }.map(\.value).sorted()
    var cmd = ["/bin/bash", script]
    if args.flags.contains("--all") { cmd += ["--agents", "all"] } else if !agents.isEmpty { cmd += ["--agents", agents.joined(separator: ",")] }
    if let project = args.values["--project"] { cmd += ["--project", project] }
    if args.flags.contains("--dry-run") { cmd.append("--dry-run") }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: cmd[0])
    p.arguments = Array(cmd.dropFirst())
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus != 0 { throw LoupeError("\(script) failed (exit \(p.terminationStatus))") }
}

// MARK: - Slots

/// This worktree's slot, as its default-language host.
func currentSlot(_ ws: Workspace) throws -> SlotRecord {
    let settings = try ws.settings()
    let backend = Backend.current == .sim ? Backend.sim.rawValue : nil
    guard let slot = GlobalState.load().slots.first(where: { $0.bundleBase == settings.bundleID && $0.worktree == ws.root && $0.backend == backend }) else {
        throw LoupeError("no host for this worktree; run `loupe up`")
    }
    return slot.host(ws.locale(nil))
}

/// The slot's host for `locale` (the default language when nil), launching
/// it if it isn't running.
func runningSlot(_ ws: Workspace, locale: String? = nil) throws -> SlotRecord {
    let slot = try currentSlot(ws).host(ws.locale(locale))
    if slot.isSim { Simulator.touch() }
    if slot.stats() == nil {
        guard Native.isPrepared(slot) else { throw LoupeError("this worktree's host isn't prepared\(slot.isSim ? " for the simulator" : ""); run `loupe up\(slot.isSim ? "" : " --backend mac")`") }
        try Slots.launch(slot, idleMinutes: ws.idleMinutes)
    }
    Native.touch(slot)
    return slot
}

// MARK: - up

func cmdUp(_ args: Args) throws {
    let ws = try Workspace.load()
    Cleanup.capCompileCache()
    let t = now()
    let buildStart = Date().timeIntervalSinceReferenceDate
    // Mark the build cache as ours before creating anything in it, so another
    // agent's garbage collection never mistakes it for an orphan.
    try mkdirp(ws.work)
    try ws.root.write(toFile: "\(ws.work)/worktree.txt", atomically: true, encoding: .utf8)
    let previousSnapshot = try? Data(contentsOf: URL(fileURLWithPath: ws.snapshotPath))
    let sourcesID = try ws.snapshotSources()
    // The runtime needs nothing from the app: compile it first (once per loupe
    // and Xcode), not side by side with the app's build.
    _ = try RuntimeBuild.dylib()
    do { try ws.build() } catch {
        // The host still runs the last build that worked: the next `loupe
        // reload` compares with its sources and knows its previews.
        ws.restoreSnapshot(previousSnapshot)
        throw error
    }
    let tBuild = now() - t
    ws.pruneSnapshotCopies()
    // Previews compile against this build: the last build's must not load meanwhile.
    try? FileManager.default.removeItem(atPath: Previews.dir(ws))
    let settings = try ws.settings()
    var slot = try GlobalState.slot(bundleBase: settings.bundleID, worktree: ws.root)
    // The fresh build contains every edit; earlier patches must not be re-applied.
    slot.builtAt = buildStart
    slot.build = sourcesID
    slot.sources = sourcesID
    slot.patch = 0
    slot.fixtures = nil
    slot.lastPatch = nil
    slot.covered = nil
    slot.stale = nil
    try GlobalState.update(slot)

    // The fixtures (then the previews) compile while the slot is prepared and
    // the host starts: one compiler at a time.
    let compiled = DispatchGroup()
    var fixturesDylib: String?
    var fixturesError: Error?
    var previewsError: Error?
    let compileSlot = slot
    DispatchQueue.global().async(group: compiled) {
        let tf = now()
        do {
            fixturesDylib = try compileFixtures(ws, slot: compileSlot, settings: settings)
            Log.step("fixtures compiled in \(secs(tf))")
        } catch { fixturesError = error }
        if ws.config.previews != false {
            do { try Previews.build(ws: ws, slot: compileSlot, settings: settings) } catch { previewsError = error }
        }
    }
    let embedded = ws.config.embeddedBundles ?? true
    let tHost = now()
    try Slots.prepare(slot, ws: ws, settings: settings, embedded: embedded)
    slot = slot.host(ws.locale(nil))
    try Slots.launch(slot, idleMinutes: ws.idleMinutes)
    let hostSeconds = now() - tHost
    compiled.wait()
    if let fixturesDylib {
        slot.fixtures = fixturesDylib
        try GlobalState.update(slot)
        if let why = try Patch.live(dylib: fixturesDylib, slot: slot, generation: 0) { fixturesError = LoupeError(why) }
    }
    if let previewsError { Log.info("note: fixtures from #Preview blocks weren't built: \(previewsError)") }
    else { Previews.load(slot) }
    let stats = slot.stats() ?? [:]
    let fixtures = stats["fixtures"] as? [String] ?? []
    print(String(format: "ready in %@ (build %.1fs, host %.1fs): %@, %.0f MB", secs(t), tBuild, hostSeconds, slot.slotID,
                 stats["footprintMB"] as? Double ?? 0))
    print("fixtures (\(fixtures.count)): \(fixtures.isEmpty ? "none; register some in \(ws.config.fixturesFile)" : fixtures.joined(separator: ", "))")
    if let previews = Previews.summary(ws) { print(previews) }
    if let dt = stats["dynamicType"] as? [String: Any], let hook = dt["hook"] as? String, hook != "on" {
        print("warning: Dynamic Type: \(hook); --text-size won't scale fonts")
    }
    if ws.config.storekit != nil {
        print("note: \"storekit\" in \(Workspace.configName) isn't supported yet: SKTestSession needs an XCTest run and Xcode's StoreKit test daemon, which a loupe host doesn't have; StoreKit returns no products (docs/engine-notes.md)")
    }
    Cleanup.enforceDiskLimit(keeping: ws)
    if let fixturesError {
        throw LoupeError("\(ws.config.fixturesFile) didn't compile; the host runs without its fixtures until `loupe reload` after a fix:\n\(fixturesError)")
    }
}

/// The build's fixtures dylib: Loupe/Fixtures.swift on its own.
func compileFixtures(_ ws: Workspace, slot: SlotRecord, settings: Workspace.Settings) throws -> String {
    let dir = "\(ws.work)/fixtures\(Backend.current.suffix)"
    try? FileManager.default.removeItem(atPath: dir)
    return try Patch.compile(ws: ws, slot: slot, settings: settings, files: [], name: "LoupeFixtures", dir: dir)
}

// MARK: - render

func cmdRender(_ args: Args) throws {
    let ws = try Workspace.load()
    guard let target = args.positional.first else { throw LoupeError("usage: loupe render <fixture|all>") }
    let slot = try runningSlot(ws, locale: args.values["--locale"])
    try render(slot: slot, target: target, args: args, ws: ws)
}

func render(slot: SlotRecord, target: String, args: Args, ws: Workspace) throws {
    if let size = args.values["--text-size"], !Render.textSizes.contains(size) {
        throw LoupeError("unknown text size '\(size)'; one of \(Render.textSizes.joined(separator: ", "))")
    }
    if let idiom = args.values["--idiom"] ?? ws.config.idiom, idiom != "phone", idiom != "pad" {
        throw LoupeError("unknown idiom '\(idiom)'; phone or pad")
    }
    let device = args.values["--device"] ?? ws.config.device
    _ = try Render.canvas(device)
    // One host per language: the one for --locale (or the default) answers.
    let slot = slot.locale == ws.locale(args.values["--locale"]) ? slot : try runningSlot(ws, locale: args.values["--locale"])
    let locale = slot.locale
    var stats = slot.stats() ?? [:]
    // The iOS style pack is set at launch: a Mac host started the other way starts again.
    if !slot.isSim, (stats["iosStyle"] as? Bool ?? false) != IOSStylePack.wanted {
        Slots.stop(slot)
        try Slots.launch(slot, idleMinutes: ws.idleMinutes)
        stats = slot.stats() ?? [:]
    }
    let fixtures = target == "all" ? (stats["fixtures"] as? [String] ?? []) : [target]
    if fixtures.isEmpty { throw LoupeError("no fixtures registered in \(ws.config.fixturesFile)") }
    // The host runs the last build or patch that worked: after a failed one, the
    // sources on disk are newer than what renders.
    if !args.flags.contains("--json"), let shown = slot.sources ?? slot.build, shown != ws.currentSourcesID() {
        print("note: the host shows the code as of the last build or patch that worked, not the edits on disk since; `loupe reload` (or `loupe up`) brings it up to date")
    }
    let landscape = args.flags.contains("--landscape")
    let variants: [(dark: Bool, device: String)] = args.flags.contains("--matrix")
        ? [false, true].flatMap { d in ["iphone", "iphone-small", "ipad"].map { (d, $0) } }
        : [(args.flags.contains("--dark"), device)]
    var total = 0, count = 0
    var crashed: [(fixture: String, reason: String)] = []
    for fixture in fixtures {
        for v in variants {
            var options = try ws.renderOptions(args, device: v.device, dark: v.dark)
            options.patch = slot.patch
            if options.frames != nil {
                // <dir>/<fixture>-<ms>.png, or <file without .png>-<ms>.png.
                let safe = fixture.replacingOccurrences(of: "/", with: "_")
                var base = "\(ws.work)/frames/\(safe)"
                if let p = args.values["--png"] {
                    let isDir = p.hasSuffix("/") || variants.count > 1 || fixtures.count > 1
                    base = isDir ? "\(p.hasSuffix("/") ? String(p.dropLast()) : p)/\(safe)" : (p as NSString).deletingPathExtension
                }
                try mkdirp((base as NSString).deletingLastPathComponent)
                options.framesBase = base + (v.dark ? "-dark" : "") + (variants.count > 1 ? "-\(v.device)" : "")
            }
            if var png = args.values["--png"], options.frames == nil {
                while png.count > 1 && png.hasSuffix("/") { png.removeLast() }
                let isDir = fixtures.count > 1 || variants.count > 1 || args.values["--png"]!.hasSuffix("/")
                if isDir { try mkdirp(png) }
                let name = "\(fixture)\(v.dark ? "-dark" : "")-\(v.device)\(landscape ? "-landscape" : "")"
                    .replacingOccurrences(of: "/", with: "_")
                options.pngPath = isDir ? "\(png)/\(name).png" : png
            }
            var text = "", issues = 0
            var attempt = Date()
            /// One more try on a fresh host, after a crash.
            func retry() throws {
                attempt = Date()
                do {
                    (text, issues) = try Render.run(slot: slot, fixture: fixture, options: options)
                } catch let error as LoupeError where slot.stats() == nil {
                    crashed.append((fixture, CrashReport.summary(slot: slot, since: attempt) ?? error.description))
                    try Slots.launch(slot, idleMinutes: ws.idleMinutes, locale: locale)
                }
            }
            do {
                (text, issues) = try Render.run(slot: slot, fixture: fixture, options: options)
            } catch let error as Render.ProbeCrash {
                // Looking for a Stepper under the iPad idiom took the host down, so
                // the phone idiom isn't the trouble: render with it.
                let reason = CrashReport.summary(slot: slot, since: attempt) ?? error.description
                try Slots.launch(slot, idleMinutes: ws.idleMinutes, locale: locale)
                Log.info("note: \(fixture) crashed the host under the iPad idiom (\(reason)). Rendering it with the phone idiom.")
                try retry()
            } catch let error as LoupeError where slot.stats() == nil {
                // The render took the host down. SwiftUI's Stepper does that on the
                // Mac, most often under the phone idiom: retry with the iPad idiom.
                let reason = CrashReport.summary(slot: slot, since: attempt) ?? error.description
                try Slots.launch(slot, idleMinutes: ws.idleMinutes, locale: locale)
                if options.idiom != nil {
                    Log.info("note: \(fixture) crashed the host under the phone idiom (\(reason)). Rendering it with the iPad idiom.")
                    options.idiom = nil
                    try retry()
                } else {
                    crashed.append((fixture, reason))
                }
            }
            if let crash = crashed.last, crash.fixture == fixture {
                print("\(fixture) · \(v.dark ? "dark" : "light") · \(options.deviceLabel)\n  ✗ crashed the render host: \(crash.reason)")
                count += 1
                continue
            }
            if slot.stale?.contains(fixture) == true, !options.json {
                text += "\n  note: stale: this screen reaches code edited since the last full build that the newest patch doesn't cover; `loupe reload --render \(fixture)` patches it"
            }
            if !options.json, let blocked = RuntimeHost.newlyBlocked(slot) { text += "\n  " + blocked }
            print(text)
            total += issues
            count += 1
        }
    }
    if count > 1 { print("\(count) renders (\(fixtures.count) fixture(s) × \(variants.count) variant(s)), \(total) issue(s)\(crashed.isEmpty ? "" : ", \(crashed.count) crashed the host")") }
    if !crashed.isEmpty {
        throw LoupeError("\(Set(crashed.map(\.fixture)).sorted().joined(separator: ", ")) crashed the render host; the crash is in the view (or SwiftUI on the Mac), so check it in a simulator")
    }
}

// MARK: - reload

func cmdReload(_ args: Args) throws {
    let ws = try Workspace.load()
    if args.flags.contains("--dry-run") { return try reloadDryRun(ws, args) }
    var slot = try runningSlot(ws)
    let t = now()
    if args.positional.isEmpty && !exists(ws.snapshotPath) {
        throw LoupeError("no source snapshot for this worktree yet; run `loupe up` once")
    }
    let files = args.positional.isEmpty
        ? ws.changedSources()
        : args.positional.map { $0.hasPrefix("/") ? $0 : "\(FileManager.default.currentDirectoryPath)/\($0)" }
    if files.isEmpty && slot.patch > 0 {
        // The edits were undone: the host still runs the last patch, so start it
        // again from the build, which is what the sources say now.
        Slots.stop(slot)
        slot.patch = 0
        slot.lastPatch = nil
        slot.covered = nil
        slot.stale = nil
        slot.sources = slot.build
        try GlobalState.update(slot)
        try Slots.launch(slot, idleMinutes: ws.idleMinutes)
        print("edits since the last `loupe up` were undone; the host shows that build again")
    } else if files.isEmpty && slot.fixtures == nil {
        // The fixtures didn't compile at `loupe up` (or loupe was fixed since):
        // the host has none, so compile them now.
        let dylib = try compileFixtures(ws, slot: slot, settings: try ws.settings())
        if let why = try Patch.live(dylib: dylib, slot: slot, generation: 0) { throw LoupeError("could not load the fixtures: \(why)") }
        slot.fixtures = dylib
        try GlobalState.update(slot)
        let names = slot.stats()?["fixtures"] as? [String] ?? []
        print(String(format: "fixtures compiled and loaded in %.1fs (%d): %@", now() - t, names.count, names.joined(separator: ", ")))
    } else if files.isEmpty {
        print("nothing edited since the last `loupe up`")
    } else {
        // `--render X` only needs the views between X and the edit.
        let target = args.values["--render"]
        let fixtures = target.flatMap { $0 == "all" ? nil : [$0] }
        do {
            let r = try Patch.apply(ws: ws, slot: &slot, files: files, fixtures: fixtures)
            let names = r.files.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            print(String(format: "reloaded in %.1fs: compile %.1fs + load %.1fs; files edited since `loupe up`: %@",
                         now() - t, r.compile, r.apply, names))
            if !r.extra.isEmpty {
                print("  also patched (they embed an edited view on the way to a fixture): "
                      + r.extra.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
            }
            if !r.stale.isEmpty {
                print("  stale until the next full build (they reach the edit through views this patch left out, or loupe can't tell what they render): "
                      + r.stale.joined(separator: ", "))
            }
        } catch let error as LoupeError where error.description.hasPrefix("patch compile failed")
                    || error.description.hasPrefix("patch can't cover") {
            print(error.description)
            if args.flags.contains("--no-fallback") { if args.flags.contains("--json") { throw error }; exit(1) }
            // Either a real compile error or an edit a patch can't express (stored
            // properties, signatures, new types used elsewhere): the full build decides.
            Log.step("falling back to a full rebuild")
            try cmdUp(args)
            slot = try currentSlot(ws)
        }
    }
    if let target = args.values["--render"] { try render(slot: slot, target: target, args: args, ws: ws) }
}

/// What `loupe reload` would patch, without compiling or touching the host.
func reloadDryRun(_ ws: Workspace, _ args: Args) throws {
    let files = args.positional.isEmpty
        ? ws.changedSources()
        : args.positional.map { $0.hasPrefix("/") ? $0 : "\(FileManager.default.currentDirectoryPath)/\($0)" }
    if files.isEmpty { print("nothing edited since the last `loupe up`"); return }
    let fixtures = args.values["--render"].flatMap { $0 == "all" ? nil : [$0] }
    let slot = try? currentSlot(ws)
    let t = now()
    let s = try slot.map { try Patch.scope(ws: ws, slot: $0, files: files, fixtures: fixtures) }
        ?? PatchScope.files(ws: ws, edited: files, fixtures: fixtures)
    print("would patch \(s.all.count) file(s) (scoped in \(secs(t))): " + s.all.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))
    print("  covers: \(s.covered.isEmpty ? "none" : s.covered.joined(separator: ", "))")
    if !s.stale.isEmpty { print("  stale until the next full build: \(s.stale.joined(separator: ", "))") }
}

// MARK: - list

func cmdList(_ args: Args) throws {
    let ws = try Workspace.load()
    let slot = try runningSlot(ws)
    guard let stats = slot.stats() else { throw LoupeError("the host isn't answering; `loupe up`") }
    let entries = stats["entries"] as? [[String: Any]] ?? []
    let skipped = (Previews.manifest(ws)?.entries ?? []).filter { $0.skipped != nil }
    if args.flags.contains("--json") {
        var out: [String: Any] = ["fixtures": entries, "patch": slot.patch]
        out["previewsLeftOut"] = skipped.map { ["name": $0.name, "file": $0.file, "line": $0.line, "why": $0.skipped ?? ""] }
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        return
    }
    if entries.isEmpty { print("no fixtures; register some in \(ws.config.fixturesFile)") }
    let width = entries.map { ($0["name"] as? String ?? "").count }.max() ?? 0
    for e in entries {
        let name = e["name"] as? String ?? "?"
        let from = e["layer"] as? String == "previews" ? "#Preview" : (ws.config.fixturesFile as NSString).lastPathComponent
        let kind = (e["kind"] as? String ?? "?").padding(toLength: 7, withPad: " ", startingAt: 0)
        print("\(name.padding(toLength: width, withPad: " ", startingAt: 0))  \(kind)  \(from)")
    }
    for s in skipped { print("left out: \(s.name) (\((s.file as NSString).lastPathComponent):\(s.line)): \(s.skipped!)") }
    if slot.patch > 0 { print("patch \(slot.patch) applied since the last build") }
}

// MARK: - sim

func cmdSim(_ args: Args) throws {
    switch args.positional.first {
    case "status", nil:
        guard let s = Simulator.loadState(), let d = Simulator.devices()[s.udid] else {
            print("loupe's simulator: not created yet (the first `loupe up` with the sim backend creates it)")
            return
        }
        let used = Date().timeIntervalSinceReferenceDate - mtime(Simulator.usedPath)
        var line = "loupe's simulator: \(d.name) \(s.udid), \(d.state), \(d.type.split(separator: ".").last ?? ""), \(s.runtime.split(separator: ".").last ?? "")"
        if d.state == "Booted" {
            line += ", \(Simulator.memoryMB(s.udid).map { "\($0) MB" } ?? "? MB"), idle \(Int(used / 60)) of \(Simulator.idleMinutes) min before shutdown"
        }
        print(line)
        let hosts = GlobalState.load().slots.filter(\.isSim).filter { !Native.pids($0).isEmpty }
        for h in hosts { print("  host \(h.slotID)  \(h.worktree)") }
    case "boot":
        let udid = try Simulator.boot(idleMinutes: (try? Workspace.load())?.config.simIdleMinutes)
        print("loupe's simulator \(udid) is booted; it shuts down after \(Simulator.idleMinutes) idle minutes")
    case "shutdown":
        try Simulator.shutdown()
        print("loupe's simulator is shut down")
    case "reset":
        try Simulator.reset()
        print("loupe's simulator was erased (its apps go; `loupe up` installs them again)")
    default:
        throw LoupeError("usage: loupe sim status|boot|shutdown|reset")
    }
}

// MARK: - doctor, status, down

/// Whether this Mac can run loupe.
func cmdDoctor(_ args: Args) throws {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    var arm = utsname()
    uname(&arm)
    let machine = withUnsafeBytes(of: &arm.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    let developerDir = (try? Shell.check(["/usr/bin/xcode-select", "-p"]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
    let xcodeLines = (try? Shell.run(["xcodebuild", "-version"]).out.split(separator: "\n").map(String.init)) ?? []
    let xcode = xcodeLines.first?.replacingOccurrences(of: "Xcode ", with: "")
    let xcodeBuild = xcodeLines.dropFirst().first?.replacingOccurrences(of: "Build version ", with: "")
    let sdk = (try? Shell.check(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    let free = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber)?.doubleValue ?? 0
    let freeGB = (free / 1_073_741_824 * 10).rounded() / 10
    var checks: [(String, Bool, String)] = [
        ("Apple Silicon", machine.hasPrefix("arm64"), machine),
        ("macOS 15 or later", os.majorVersion >= 15, "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
        ("Xcode selected, not the Command Line Tools", developerDir.hasSuffix("/Contents/Developer"), developerDir),
        ("Xcode 26 or later", (xcode.flatMap { Int($0.split(separator: ".").first ?? "") } ?? 0) >= 26, xcode ?? "not found"),
        ("iOS SDK", sdk != nil, sdk ?? "not found"),
        ("10 GB free in the home folder's volume", freeGB >= 10, "\(freeGB) GB free"),
    ]
    let sim = Simulator.loadState().flatMap { s in Simulator.devices()[s.udid].map { (s, $0) } }
    checks.append(("iOS Simulator runtime (for --backend sim)", Simulator.runtimeAvailable, Simulator.latestRuntime()?.version ?? "none; --backend mac only"))
    checks.append(("loupe's simulator device", true, sim.map { "\($0.1.name) \($0.0.udid), \($0.1.state)" } ?? "not created yet (created on first sim `up`)"))
    if let ws = try? Workspace.load() {
        checks.append(("backend", true, Backend.current.rawValue))
        checks.append(("\(Workspace.configName) container", exists("\(ws.root)/\(ws.config.container)"), ws.config.container))
        checks.append(("fixtures file", exists(ws.fixturesPath), ws.config.fixturesFile))
        // The running host's Dynamic Type self-check (body text 17 pt at Large, 53 pt at AX5).
        if let stats = (try? currentSlot(ws))?.stats(), let dt = stats["dynamicType"] as? [String: Any] {
            let found = "\(dt["hook"] ?? "?")" + ((dt["large"] as? Double).map { ", body \(Int($0))/\(Int(dt["ax5"] as? Double ?? 0)) pt at Large/AX5" } ?? "")
            checks.append(("Dynamic Type hook in the running host", dt["hook"] as? String == "on", found))
        }
    }
    let ok = checks.allSatisfy(\.1)
    if args.flags.contains("--json") {
        let out: [String: Any] = [
            "ok": ok, "loupe": version, "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", "arch": machine,
            "xcode": xcode ?? NSNull(), "xcodeBuild": xcodeBuild ?? NSNull(), "developerDir": developerDir, "iosSDK": sdk ?? NSNull(),
            "freeGB": freeGB, "checks": checks.map { ["check": $0.0, "ok": $0.1, "found": $0.2] },
        ]
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("loupe \(version)")
        for (check, passed, found) in checks { print("  \(passed ? "✓" : "✗") \(check): \(found)") }
        print(ok ? "this Mac can run loupe" : "this Mac can't run loupe yet; fix what's marked ✗")
    }
    if !ok { exit(1) }
}

func cmdStatus(_ args: Args) throws {
    let state = GlobalState.load()
    var hosts: [[String: Any]] = []
    for s in state.slots.sorted(by: { $0.slotID < $1.slotID }) {
        var h: [String: Any] = ["slot": s.slotID, "worktree": s.worktree, "socket": s.socket, "patch": s.patch]
        if let use = RuntimeHost.usage(s) {
            h["state"] = "up"; h["memoryMB"] = Int(use.mb); h["cpuPercent"] = (use.cpu * 10).rounded() / 10
            if let st = s.stats() { h["renders"] = st["renders"] ?? 0 }
        } else {
            h["state"] = "down"
        }
        hosts.append(h)
    }
    let work = "\(Paths.cache)/work"
    let builds = ((try? FileManager.default.contentsOfDirectory(atPath: work)) ?? []).map { dir -> (String, Double) in
        ((try? String(contentsOfFile: "\(work)/\(dir)/worktree.txt", encoding: .utf8)) ?? dir, Cleanup.sizeGB("\(work)/\(dir)"))
    }
    let cas = Cleanup.sizeGB("\(Paths.cache)/CompilationCache"), slots = Cleanup.sizeGB(Paths.slots)
    let total = builds.reduce(0) { $0 + $1.1 } + cas + slots
    if args.flags.contains("--json") {
        let out: [String: Any] = ["loupe": version, "hosts": hosts,
                                  "disk": ["path": Paths.cache, "totalGB": (total * 100).rounded() / 100, "limitGB": Cleanup.diskLimitGB(),
                                           "compilationCacheGB": (cas * 100).rounded() / 100, "slotsGB": (slots * 100).rounded() / 100,
                                           "worktrees": builds.map { ["worktree": $0.0, "gb": ($0.1 * 100).rounded() / 100] }]]
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        return
    }
    if hosts.isEmpty { print("no hosts") }
    for h in hosts {
        let up = h["state"] as? String == "up"
        print("\(h["slot"]!)  \(up ? "up    \(h["memoryMB"]!) MB  \(h["cpuPercent"]!)% CPU  renders \(h["renders"] ?? 0)" : "down")  patch \(h["patch"]!)  \(h["worktree"]!)")
    }
    print(String(format: "disk: %.1f GB in %@", total, Paths.cache))
    for (worktree, size) in builds.sorted(by: { $0.1 > $1.1 }) {
        print(String(format: "  %.1f GB  builds for %@ (`loupe clean` there frees it)", size, worktree))
    }
    print(String(format: "  %.1f GB  shared compilation cache (cleared above %.0f GB)", cas, Cleanup.compileCacheLimitGB))
    print(String(format: "  %.1f GB  slots (mostly APFS clones of the builds)", slots))
}

func cmdDown(_ args: Args) throws {
    let here = try? Workspace.load()
    let slots: [SlotRecord]
    if args.flags.contains("--all") {
        slots = GlobalState.load().slots
    } else {
        guard let here else { throw LoupeError("not in a loupe worktree; `loupe down --all` stops every worktree's hosts") }
        slots = GlobalState.load().slots.filter { $0.worktree == here.root }
    }
    // Only stops: the next render/reload relaunches in ~1 s. `loupe clean` (or the
    // automatic cleanup when a worktree is deleted) removes slots and caches.
    let running = slots.filter { RuntimeHost.hasProcess($0) }
    if running.isEmpty { print("nothing was running"); return }
    for s in running {
        print("stopping \(s.slotID) (\(s.worktree)\(s.worktree == here?.root ? ", this worktree" : ""))")
        Slots.stop(s)
    }
    print("stopped \(running.count) host(s); they start again on next use")
}

// MARK: - Main

var raw = Array(CommandLine.arguments.dropFirst())
if raw.contains("-v") || raw.contains("--verbose") { Log.verbose = true; raw.removeAll { $0 == "-v" || $0 == "--verbose" } }
guard let command = raw.first else { print(usage); exit(0) }
let args = Args(Array(raw.dropFirst()))
// `loupe <command> --help` prints that command's part of the help and runs nothing.
if args.flags.contains("--help") || args.flags.contains("-h") {
    var lines: [Substring] = []
    var inCommand = false
    for line in usage.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("  loupe ") { inCommand = line.hasPrefix("  loupe \(command) ") || line == "  loupe \(command)" }
        else if !line.hasPrefix("        ") { inCommand = false }
        if inCommand { lines.append(line) }
    }
    print(lines.isEmpty ? usage : lines.joined(separator: "\n"))
    exit(0)
}

do {
    if command != "init" {
        Backend.current = try Backend.resolve(flag: args.values["--backend"], config: (try? Workspace.load())?.config)
    }
    if command == "sim", args.positional.first == "watchdog" { Simulator.watchdog(); exit(0) }
    if let cs = args.values["--color-space"] {
        guard ["srgb", "p3"].contains(cs) else { throw LoupeError("--color-space takes srgb or p3") }
        PNGColor.space = cs
    }
    if let s = args.values["--ios-style"] {
        guard ["on", "off"].contains(s) else { throw LoupeError("--ios-style takes on or off") }
        IOSStylePack.enabled = s == "on"
    } else if let c = (try? Workspace.load())?.config.iosStyle { IOSStylePack.enabled = c }
    if !["help", "-h", "--help", "init", "skill", "version", "--version", "sim"].contains(command) { Cleanup.collectGarbage() }
    switch command {
    case "init": try cmdInit(args)
    case "up": if args.flags.contains("--json") { JSONReport.up(args) } else { try cmdUp(args) }
    case "render": try cmdRender(args)
    case "reload": if args.flags.contains("--json") { JSONReport.reload(args) } else { try cmdReload(args) }
    case "act": try Act.run(args)
    case "list": try cmdList(args)
    case "status": try cmdStatus(args)
    case "doctor": try cmdDoctor(args)
    case "down": try cmdDown(args)
    case "clean": try Cleanup.clean(all: args.flags.contains("--all"))
    case "skill": try cmdSkill(args)
    case "sim": try cmdSim(args)
    case "calibrate": try Calibrate.run(args)
    case "help", "-h", "--help": print(usage)
    case "version", "--version":
        let xcode = (try? Shell.run(["xcodebuild", "-version"]).out.split(separator: "\n").first.map(String.init)) ?? nil
        print("loupe \(version) · \(xcode ?? "Xcode not found") · macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    default: print(usage); exit(2)
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
