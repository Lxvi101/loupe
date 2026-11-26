// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

/// LoupeRuntime.dylib, injected into every host (see Runtime/Runtime.swift).
/// Built from the loupe source folder for this Xcode, retagged for Mac
/// Catalyst, signed ad hoc, and cached until loupe or Xcode changes.
enum RuntimeBuild {
    /// The runtime for native slots: retagged for Mac Catalyst and signed ad hoc.
    /// The runtime for the current backend: the simulator build as compiled,
    /// the Mac's retagged for Mac Catalyst and signed ad hoc.
    static func dylib() throws -> String {
        Backend.current == .sim ? try compiled(.sim) : try nativeDylib()
    }

    static func nativeDylib() throws -> String {
        let unsigned = try compiled(.mac)
        let dir = (unsigned as NSString).deletingLastPathComponent
        let out = "\(dir)/native/LoupeRuntime.dylib"
        if exists(out) { return out }
        return try withLock("runtime-build") {
            if exists(out) { return out }
            try mkdirp((out as NSString).deletingLastPathComponent)
            try? FileManager.default.removeItem(atPath: out + ".tmp")
            try FileManager.default.copyItem(atPath: unsigned, toPath: out + ".tmp")
            try MachO.retagForCatalyst(out + ".tmp")
            try Native.signAdHoc([out + ".tmp"])
            try FileManager.default.moveItem(atPath: out + ".tmp", toPath: out)
            return out
        }
    }

    /// Compiles the runtime ahead of time (`loupe up` does it before the
    /// app's build, since it needs nothing from it).
    static func prebuild() { _ = try? compiled(Backend.current) }

    /// The runtime compiled for this loupe and Xcode, not yet signed.
    static func compiled(_ backend: Backend) throws -> String {
        let sources = ((try? FileManager.default.contentsOfDirectory(atPath: "\(Paths.toolRoot)/Runtime")) ?? [])
            .filter { $0.hasSuffix(".swift") || $0.hasSuffix(".c") || $0.hasSuffix(".m") }.sorted().map { "\(Paths.toolRoot)/Runtime/\($0)" }
        let xcode = (try? Shell.run(["xcodebuild", "-version"]).out) ?? ""
        let stamp = shortHash(([version, xcode] + sources.map { "\($0) \(mtime($0))" }).joined(separator: "|"))
        let dir = "\(Paths.cache)/runtime/\(stamp)" + (backend == .sim ? "/sim" : "")
        let out = "\(dir)/LoupeRuntime.dylib"
        if exists(out) { return out }
        return try withLock("runtime-build") {
            if exists(out) { return out }
            let t = now()
            try mkdirp(dir)
            let sdk = try Shell.check(["xcrun", "--sdk", backend.platform, "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
            var objects: [String] = []
            for c in sources where c.hasSuffix(".c") || c.hasSuffix(".m") {
                let o = "\(dir)/\(((c as NSString).lastPathComponent as NSString).deletingPathExtension).o"
                try Shell.check(["xcrun", "clang", "-c", "-O2", "-fobjc-arc", "-target", backend.target("17.0"), "-isysroot", sdk, c, "-o", o],
                                what: "compile \((c as NSString).lastPathComponent)")
                objects.append(o)
            }
            try Shell.check(["xcrun", "swiftc", "-emit-library", "-O", "-module-name", "LoupeRuntime",
                             "-target", backend.target("17.0"), "-sdk", sdk, "-swift-version", "5",
                             "-Xlinker", "-undefined", "-Xlinker", "dynamic_lookup", "-framework", "IOKit", "-framework", "Security",
                             "-o", out + ".tmp"]
                            + sources.filter { $0.hasSuffix(".swift") } + objects, what: "build LoupeRuntime")
            try FileManager.default.moveItem(atPath: out + ".tmp", toPath: out)
            Log.step("built LoupeRuntime\(backend == .sim ? " for the simulator" : "") in \(secs(t))")
            // Older builds of the runtime are no use once this one exists.
            for old in (try? FileManager.default.contentsOfDirectory(atPath: "\(Paths.cache)/runtime")) ?? [] where old != stamp {
                try? FileManager.default.removeItem(atPath: "\(Paths.cache)/runtime/\(old)")
            }
            return out
        }
    }

    static var developerDir: String {
        Shell.developerDir ?? (try? Shell.run(["/usr/bin/xcode-select", "-p"], useXcode: false).out
            .trimmingCharacters(in: .whitespacesAndNewlines)) ?? "/Applications/Xcode.app/Contents/Developer"
    }
}
