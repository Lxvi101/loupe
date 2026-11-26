// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

/// Fixtures and hot reload. The fixtures file (Loupe/Fixtures.swift) compiles
/// into a small dylib, its own module that `@testable import`s the app, and the
/// render host's LoupeRuntime loads it: the app's own sources never change.
/// A reload compiles the edited view files together with the fixtures file the
/// same way; the patch's copies of the edited types shadow the app's, so its
/// `loupeFixtures` builds every fixture from the new code. Everything else
/// resolves against the app's image at load time.
enum Patch {
    struct Result {
        let files: [String]
        let extra: [String]     // unedited files patched because they embed an edited view
        let stale: [String]     // fixtures that reach the edit but still render the last build
        let compile: Double
        let apply: Double
    }

    /// Patches `files` so that `fixtures` (all of them when nil) render them.
    static func apply(ws: Workspace, slot: inout SlotRecord, files: [String], fixtures: [String]? = nil) throws -> Result {
        let settings = try ws.settings()
        let t0 = now()
        // As of now: an edit made while the patch compiles isn't in it.
        let sources = ws.currentSourcesID()
        let scope = try scope(ws: ws, slot: slot, files: files, fixtures: fixtures)
        let dylib: String
        if scope.previews.isEmpty {
            dylib = try compile(ws: ws, slot: slot, settings: settings, files: scope.all, texts: scope.texts)
        } else {
            // Previews the reload renders compile into it, from their files.
            let p = Previews.patchCode(ws: ws, names: scope.previews, kept: scope.kept, texts: scope.texts)
            dylib = try compile(ws: ws, slot: slot, settings: settings, files: scope.all, texts: p.texts, prelude: p.prelude, entry: p.entry)
        }
        Cleanup.prunePatches(ws: ws)
        let tCompile = now() - t0

        let t1 = now()
        do {
            if let why = try live(dylib: dylib, slot: slot, generation: slot.patch + 1) { throw LoupeError(why) }
        } catch {
            // Start the host again and load the patch into the fresh process.
            Log.info("  loading the patch failed (\(error)); restarting the host")
            Slots.stop(slot)
            try Slots.launch(slot, idleMinutes: ws.idleMinutes)
            if let why = try live(dylib: dylib, slot: slot, generation: slot.patch + 1) { throw LoupeError("could not load the patch: \(why)") }
        }
        // The slot's hosts for other languages get it too.
        for other in Slots.otherHosts(slot) {
            let loaded = (try? live(dylib: dylib, slot: other, generation: slot.patch + 1)).map { $0 == nil } ?? false
            if !loaded { Slots.stop(other) }   // it relaunches with the patch on next use
        }
        slot.patch += 1
        slot.lastPatch = dylib
        slot.covered = scope.covered
        slot.stale = scope.stale
        slot.sources = sources
        try GlobalState.update(slot)
        return Result(files: files, extra: scope.extra, stale: scope.stale, compile: tCompile, apply: now() - t1)
    }

    /// The requested fixtures plus the ones the last patch covered, so a reload
    /// for one screen doesn't make the previous one stale; just the requested
    /// ones when both don't fit in one patch.
    static func scope(ws: Workspace, slot: SlotRecord, files: [String], fixtures: [String]?) throws -> PatchScope.Scope {
        guard let fixtures else { return try PatchScope.files(ws: ws, edited: files) }
        let previous = (slot.covered ?? []).filter { !fixtures.contains($0) }
        if !previous.isEmpty, let both = try? PatchScope.files(ws: ws, edited: files, fixtures: fixtures + previous) { return both }
        return try PatchScope.files(ws: ws, edited: files, fixtures: fixtures)
    }

    // MARK: - Compile

    /// The compile condition the fixtures file is wrapped in, so it compiles
    /// to nothing should an app target pick it up by accident.
    static let fixturesCondition = "LOUPE_FIXTURES"

    /// Compiled into every fixtures, previews and patch dylib: the registry
    /// fixtures add to, and the C entry points LoupeRuntime calls. Each dylib
    /// has its own copy, in its own module. Only names, `Int`s and C strings
    /// cross into the runtime, so this compiles under Swift 6 with any default
    /// isolation.
    static let registry = """
        /// Fixtures register here (Loupe/Fixtures.swift): SwiftUI views, UIKit
        /// view controllers or views, each built in a fixed example state.
        @MainActor public final class LoupeRegistry {
            public private(set) var names: [String] = []
            private var kinds: [String: String] = [:]
            private var makers: [String: (String?) -> UIViewController] = [:]   // options -> controller

            public init() {}

            private func put(_ name: String, _ kind: String, _ make: @escaping (String?) -> UIViewController) {
                if makers[name] == nil { names.append(name) }
                kinds[name] = kind
                makers[name] = make
            }

            /// A SwiftUI view. Later registrations of the same name replace earlier ones.
            public func add<V: View>(_ name: String, _ make: @escaping () -> V) {
                put(name, "swiftui") { options in
                    var view = AnyView(make())
                    let o = LoupeRegistry.parse(options)
                    if let size = o["textSize"].flatMap(LoupeRegistry.dynamicTypeSize) { view = AnyView(view.environment(\\.dynamicTypeSize, size)) }
                    // `settle: finish`: state changes on appear land without animating.
                    if o["animations"] == "off" {
                        view = AnyView(view.transaction { t in t.animation = nil; t.disablesAnimations = true })
                    }
                    return UIHostingController(rootView: view)
                }
            }

            /// A UIKit view controller (wrap it in a UINavigationController to get a navigation bar).
            public func add(_ name: String, _ make: @escaping () -> UIViewController) {
                put(name, "uikit") { _ in make() }
            }

            /// A UIKit view, laid out to fill the canvas.
            @_disfavoredOverload public func add(_ name: String, _ make: @escaping () -> UIView) {
                put(name, "uikit") { _ in
                    let controller = UIViewController()
                    let view = make()
                    view.frame = controller.view.bounds
                    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    controller.view.addSubview(view)
                    return controller
                }
            }

            func listing() -> NSArray { names.map { [$0, kinds[$0] ?? "swiftui"] as NSArray } as NSArray }
            func make(_ name: String, options: String?) -> UIViewController? { makers[name]?(options) }

            /// "textSize=xl;animations=off" as a dictionary.
            static func parse(_ options: String?) -> [String: String] {
                var out: [String: String] = [:]
                for pair in (options ?? "").split(separator: ";") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 { out[String(kv[0])] = String(kv[1]) }
                }
                return out
            }

            private static func dynamicTypeSize(_ s: String) -> DynamicTypeSize? {
                ["xs": .xSmall, "s": .small, "m": .medium, "l": .large, "xl": .xLarge, "xxl": .xxLarge, "xxxl": .xxxLarge,
                 "ax1": .accessibility1, "ax2": .accessibility2, "ax3": .accessibility3, "ax4": .accessibility4,
                 "ax5": .accessibility5][s]
            }
        }
        """

    /// Compiles `files` (the fixtures file first, unless `includeFixtures` is
    /// false) into a dylib LoupeRuntime can load. `prelude` is top-level code
    /// for the entry file, `entry` runs after `loupeFixtures` with `r` (the
    /// registry) in scope.
    static func compile(ws: Workspace, slot: SlotRecord, settings: Workspace.Settings, files: [String],
                        texts: [String: String] = [:], name: String = "LoupePatch", dir: String? = nil,
                        includeFixtures: Bool = true, prelude: String = "", entry entryCode: String = "") throws -> String {
        let dir = dir ?? "\(ws.work)/patches\(Backend.current.suffix)"
        try mkdirp(dir)
        let module = "\(name)\(slot.n)x\(slot.patch + 1)x\(Int(Date().timeIntervalSince1970 * 10) % 1_000_000)"
        let fixtures = ws.fixturesPath
        if includeFixtures, !exists(fixtures) {
            throw LoupeError("patch compile failed:\n  \(fixtures):1:1: error: no fixtures file; `loupe init` writes one")
        }

        // Which module each file comes from: the app target, or a local package
        // module. The patch is one module, so all non-fixture files must share
        // compiler settings; the fixtures file only constructs views and compiles
        // under theirs.
        let packageModules = Packages.modules(ws: ws)
        let appSettings = ModuleSettings(swiftVersion: settings.swiftVersion, isolation: settings.defaultIsolation,
                                         features: settings.upcomingFeatures.sorted())
        var modulesInvolved = [settings.moduleName]
        var settingsByModule: [String: ModuleSettings] = [:]
        for file in files where file != fixtures {
            if let m = Packages.module(of: file, in: packageModules) {
                settingsByModule[m.name] = ModuleSettings(swiftVersion: m.swiftVersion, isolation: m.defaultIsolation,
                                                          features: m.upcomingFeatures)
                if !modulesInvolved.contains(m.name) { modulesInvolved.append(m.name) }
            } else {
                settingsByModule[settings.moduleName] = appSettings
            }
        }
        let distinct = Set(settingsByModule.values)
        if distinct.count > 1 {
            let detail = settingsByModule.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "; ")
            throw LoupeError("patch can't cover this edit: it spans modules with different compiler settings (\(detail))")
        }
        let effective = distinct.first ?? appSettings

        // Each source gets every involved module in scope (@testable, for internal
        // declarations); its own types shadow theirs.
        let imports = modulesInvolved.map { "@testable import \($0)\n" }.joined()
        var sources: [String] = []
        var originals: [String: String] = [:]   // patch copy -> edited file, for error messages
        let all = (includeFixtures ? [fixtures] : []) + files.filter { $0 != fixtures }
        for file in all {
            let dst = "\(dir)/\(module)_\(sources.count)_\((file as NSString).lastPathComponent)"
            originals[dst] = file
            let body = try texts[file] ?? String(contentsOfFile: file, encoding: .utf8)
            try (imports + body).write(toFile: dst, atomically: true, encoding: .utf8)
            sources.append(dst)
        }
        let entry = "\(dir)/\(module)_entry.swift"
        try """
            import Foundation
            import SwiftUI
            import UIKit
            @testable import \(settings.moduleName)
            \(registry)
            \(prelude)
            @MainActor private var loupeShared: LoupeRegistry?

            @MainActor private func loupeRegistry() -> LoupeRegistry {
                if let r = loupeShared { return r }
                let r = LoupeRegistry()
                loupeShared = r
                \(includeFixtures ? "loupeFixtures(r)" : "")
            \(entryCode)
                return r
            }

            /// [[name, kind]] as a retained NSArray, for LoupeRuntime.
            @_cdecl("loupe_fixtures_list")
            nonisolated public func loupe_fixtures_list() -> Int {
                MainActor.assumeIsolated { Int(bitPattern: Unmanaged.passRetained(loupeRegistry().listing()).toOpaque()) }
            }

            /// A fixture's view controller, retained, or 0 for an unknown name.
            @_cdecl("loupe_fixtures_make")
            nonisolated public func loupe_fixtures_make(_ name: UnsafePointer<CChar>, _ options: UnsafePointer<CChar>?) -> Int {
                let fixture = String(cString: name), opts = options.map { String(cString: $0) }
                return MainActor.assumeIsolated {
                    guard let controller = loupeRegistry().make(fixture, options: opts) else { return 0 }
                    return Int(bitPattern: Unmanaged.passRetained(controller).toOpaque())
                }
            }
            """.write(toFile: entry, atomically: true, encoding: .utf8)
        sources.append(entry)

        let backend = Backend.current
        let sdk = try Shell.check(["xcrun", "--sdk", backend.platform, "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let out = "\(dir)/\(module).dylib"
        var args = ["xcrun", "swiftc", "-module-name", module, "-emit-library", "-o", out,
                    "-target", backend.target(settings.deploymentTarget), "-sdk", sdk, "-Onone",
                    "-swift-version", effective.swiftVersion,
                    "-I", ws.productsIphoneos, "-F", ws.productsIphoneos, "-Xcc", "-I\(ws.productsIphoneos)/include",
                    "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup",
                    "-suppress-warnings", "-module-cache-path", "\(ws.work)/ModuleCache",
                    // One frontend job per file: each loads the app's modules once, side by
                    // side. At most 4, like the builds.
                    "-j", "\(max(1, min(sources.count, 4)))"]
        if let iso = effective.isolation { args += ["-default-isolation", iso] }
        for f in effective.features { args += ["-enable-upcoming-feature", f] }
        for c in settings.conditions + [fixturesCondition] { args += ["-D", c] }
        var includes = Set<String>()
        for map in moduleMaps(ws: ws) {
            args += ["-Xcc", "-fmodule-map-file=\(map)"]
            for dir in includeDirs(map: map) where includes.insert(dir).inserted { args += ["-Xcc", "-I\(dir)"] }
        }
        let tc = now()
        let r = try Shell.run(args + sources)
        Log.debug("swiftc \(secs(tc))")
        guard r.code == 0 else {
            throw LoupeError("patch compile failed:\n" + compilerErrors(r.out, originals: originals, lineOffset: modulesInvolved.count))
        }
        let ts = now()
        // A Mac host runs it as Mac Catalyst code; a simulator build runs as it is.
        if backend == .mac { try Native.adopt([out]) }
        Log.debug("sign \(secs(ts))")
        return out
    }

    struct ModuleSettings: Hashable, CustomStringConvertible {
        let swiftVersion: String
        let isolation: String?
        let features: [String]
        var description: String {
            "Swift \(swiftVersion), \(isolation ?? "nonisolated") default isolation"
                + (features.isEmpty ? "" : ", " + features.joined(separator: "+"))
        }
    }

    /// `path:line:col: error: ...` lines, pointed back at the edited files
    /// (patch copies have `lineOffset` extra import lines at the top).
    static func compilerErrors(_ log: String, originals: [String: String] = [:], lineOffset: Int = 1) -> String {
        var seen = Set<String>()
        var out: [String] = []
        for raw in log.split(separator: "\n") {
            var line = String(raw)
            guard line.range(of: #"^/.+:\d+:\d+: error: "#, options: .regularExpression) != nil else { continue }
            for (copy, original) in originals where line.hasPrefix(copy + ":") {
                let rest = line.dropFirst(copy.count + 1)
                let parts = rest.split(separator: ":", maxSplits: 1)
                if let n = Int(parts[0]), parts.count == 2 { line = "\(original):\(n - lineOffset):\(parts[1])" }
            }
            if seen.insert(line).inserted { out.append("  " + line) }
            if out.count == 20 { break }
        }
        if log.contains("No space left on device") {
            return "  the disk is full (No space left on device); free some space and build again (`loupe status` shows what loupe uses)"
        }
        if out.isEmpty {
            // Errors without a file (the build system's own): the first few.
            let lines = log.split(separator: "\n")
            var general = lines.filter { $0.hasPrefix("error: ") || $0.hasPrefix("fatal error: ") || $0.contains(": error: ") }.prefix(5).map { "  " + $0 }
            // A link failure: the symbols it couldn't find.
            if let i = lines.firstIndex(where: { $0.contains("Undefined symbols for architecture") }) {
                general.insert(contentsOf: lines[i..<min(lines.count, i + 4)].map { "  " + $0 }, at: 0)
            }
            if !general.isEmpty { return general.joined(separator: "\n") }
        }
        return out.isEmpty ? "  (no error lines found)" : out.joined(separator: "\n")
    }

    /// Clang module maps that `import <App>` transitively needs: generated maps
    /// for Swift packages, C targets in package checkouts, binary frameworks'
    /// headers copied to Products/include.
    private static func moduleMaps(ws: Workspace) -> [String] {
        var generatedMaps: [String] = []
        let generated = "\(ws.derivedData)/Build/Intermediates.noindex/GeneratedModuleMaps-\(Backend.current.platform)"
        generatedMaps += ((try? FileManager.default.contentsOfDirectory(atPath: generated)) ?? [])
            .filter { $0.hasSuffix(".modulemap") }.map { "\(generated)/\($0)" }
        // find(1), not a recursive glob: package checkouts contain symlink cycles.
        // Stdout only, and only when there are checkouts: find's "No such file"
        // on stderr would otherwise become a module map path and fail the patch.
        // Cached until package resolution changes: find takes 0.25 s on a big app.
        let dir = "\(ws.derivedData)/SourcePackages/checkouts"
        let resolved = "\(ws.derivedData)/SourcePackages/workspace-state.json"
        let cache = "\(ws.work)/checkout-modulemaps-\(Int(mtime(dir) * 1000))-\(Int(mtime(resolved) * 1000)).txt"
        var checkouts = (try? String(contentsOfFile: cache, encoding: .utf8)) ?? ""
        if checkouts.isEmpty, exists(dir) {
            checkouts = (try? Shell.run(["/usr/bin/find", dir, "-name", "module.modulemap"], stdoutOnly: true).out) ?? ""
            for old in ((try? FileManager.default.contentsOfDirectory(atPath: ws.work)) ?? []) where old.hasPrefix("checkout-modulemaps-") {
                try? FileManager.default.removeItem(atPath: "\(ws.work)/\(old)")
            }
            try? checkouts.write(toFile: cache, atomically: true, encoding: .utf8)
        }
        // Binary xcframework slices for the other platform are left out.
        let otherSlices = Backend.current == .sim ? ["/ios-arm64/", "-maccatalyst/"] : ["-simulator/", "-maccatalyst/"]
        let checkoutMaps = checkouts.split(separator: "\n").map(String.init).filter { path in
            path.hasSuffix("module.modulemap") &&
            !(["/Tests/", "/Examples/", "/Example/", "/.build/", "/Benchmarks/"] + otherSlices).contains { path.contains($0) }
        }
        // Binary frameworks' headers copied to Products/include: one map at the
        // top, and static xcframeworks' each in a folder of their own.
        let include = "\(ws.productsIphoneos)/include"
        var includeMaps: [String] = []
        if exists("\(include)/module.modulemap") { includeMaps.append("\(include)/module.modulemap") }
        for dir in (try? FileManager.default.contentsOfDirectory(atPath: include)) ?? [] where exists("\(include)/\(dir)/module.modulemap") {
            includeMaps.append("\(include)/\(dir)/module.modulemap")
        }
        // One map per module: a binary xcframework's map is in its checkout and,
        // copied by the build, in Products/include, and clang refuses a module
        // defined twice ("redefinition of module"). The build's copies win.
        var seen = Set<String>(), maps: [String] = []
        for map in generatedMaps + includeMaps + checkoutMaps {
            let names = declaredModules(map)
            if !names.isEmpty, names.allSatisfy(seen.contains) { continue }
            seen.formUnion(names)
            maps.append(map)
        }
        return maps
    }

    /// The top-level modules a module map declares (`module X`, `framework module X`).
    static func declaredModules(_ map: String) -> Set<String> {
        let text = (try? String(contentsOfFile: map, encoding: .utf8)) ?? ""
        let re = try! NSRegularExpression(pattern: #"(?m)^\s*(?:explicit\s+)?(?:framework\s+)?module\s+([A-Za-z_][\w.]*)"#)
        return Set(re.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
            .map { (text as NSString).substring(with: $0.range(at: 1)) })
    }

    /// Header search paths a module map's headers need: its own folder, and
    /// for a generated map (a package's C target) the folder its umbrella is
    /// in, which is where that target's `#include <Module/Header.h>`s resolve,
    /// as Xcode passes it.
    static func includeDirs(map: String) -> [String] {
        var dirs = [(map as NSString).deletingLastPathComponent]
        let text = (try? String(contentsOfFile: map, encoding: .utf8)) ?? ""
        let umbrella = try! NSRegularExpression(pattern: #"umbrella\s+(header\s+)?"([^"]+)""#)
        for m in umbrella.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let path = (text as NSString).substring(with: m.range(at: 2))
            guard path.hasPrefix("/") else { continue }
            if m.range(at: 1).location == NSNotFound {
                dirs.append(path)                                    // umbrella "<Public>"
            } else {
                let folder = (path as NSString).deletingLastPathComponent   // <Public>/<Module>/<Module>.h
                dirs += [folder, (folder as NSString).deletingLastPathComponent]
            }
        }
        var seen = Set<String>()
        return dirs.filter { seen.insert($0).inserted }
    }

    // MARK: - Apply

    /// Copies the dylib into the host's tmp folder (inside its slot) and has
    /// LoupeRuntime load it. `generation` is the patch count it brings (0 for
    /// the build's fixtures); nil loads previews, which sit under the fixtures.
    /// Returns nil on success, or why it couldn't be loaded.
    static func live(dylib: String, slot: SlotRecord, generation: Int? = nil) throws -> String? {
        guard let tmp = slot.stats()?["tmp"] as? String else { return "host not running" }
        let name = (dylib as NSString).lastPathComponent
        let placed = "\(tmp)/\(name)"
        guard Backend.current == .sim || URL(fileURLWithPath: placed).standardizedFileURL.path.hasPrefix(Native.home(slot) + "/") else {
            // A host without LoupeRuntime's tmp redirect: never write into the user's shared tmp.
            return "host tmp \(tmp) is outside the slot"
        }
        try? FileManager.default.removeItem(atPath: placed)
        try FileManager.default.copyItem(atPath: dylib, toPath: placed)
        var request: [String: Any] = ["cmd": "load", "file": name, "layer": generation == nil ? "previews" : "fixtures"]
        if let generation { request["generation"] = generation }
        let r = try slot.client(timeout: 30).call(request)
        guard r["ok"] as? Bool == true else { throw LoupeError("host failed to load \(name): \(r["error"] ?? "?")") }
        return nil
    }
}
