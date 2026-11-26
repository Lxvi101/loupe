// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import Foundation
import CoreGraphics
import ImageIO

/// The iOS style pack for the Mac backend (Runtime/IOSStyle.swift) and
/// `loupe calibrate`, which measures how far Mac renders are from the
/// simulator's, the oracle.
enum IOSStylePack {
    /// `--ios-style on|off`, then `iosStyle` in .loupe.json; on by default.
    nonisolated(unsafe) static var enabled = true

    static var dir: String { "\(Paths.toolRoot)/Styles" }

    /// The table for the iOS SDK the app is built against, else the newest.
    static func table() -> String? {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix("ios-") && $0.hasSuffix(".json") }
        guard !files.isEmpty else { return nil }
        let sdk = (try? Shell.check(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sdk, files.contains("ios-\(sdk).json") { return "\(dir)/ios-\(sdk).json" }
        return files.max { $0.compare($1, options: .numeric) == .orderedAscending }.map { "\(dir)/\($0)" }
    }

    /// Whether Mac hosts start with the style pack.
    static var wanted: Bool { enabled && table() != nil }

    /// What a Mac host is launched with for the pack: the colour table, and no
    /// font smoothing (macOS thickens and softens glyph stems; iOS doesn't).
    /// The pack's parts (LOUPE_IOS_STYLE_PARTS, for measuring each): colors, text, metrics.
    static var parts: Set<String> {
        Set((ProcessInfo.processInfo.environment["LOUPE_IOS_STYLE_PARTS"] ?? "colors,text,metrics").split(separator: ",").map(String.init))
    }

    static func environment() -> [String: String] {
        guard wanted, let t = table() else { return [:] }
        var env = ["LOUPE_IOS_STYLE_PARTS": parts.sorted().joined(separator: ",")]
        if parts.contains("colors") { env["LOUPE_IOS_STYLE"] = t } else { env["LOUPE_IOS_STYLE"] = "" }
        env["LOUPE_IOS_STYLE_ON"] = "1"
        return env
    }
    static var launchArguments: [String] {
        wanted && parts.contains("text") ? ["-AppleFontSmoothing", "0", "-CGFontRenderingFontSmoothingDisabled", "YES"] : []
    }
}

enum Calibrate {
    struct Result {
        var fixture: String
        var matched = 0, unmatched = 0
        var frameDelta = 0.0          // mean |Δ| of x, y, w, h over matched elements (pt)
        var pixelDelta = 0.0          // mean |Δ| per channel (0–255)
        var pixelsOff = 0.0           // share of pixels with a channel off by more than 24
        var note: String?
    }

    static func run(_ args: Args) throws {
        let ws = try Workspace.load()
        if args.flags.contains("--update") { try update(ws) }
        let dir = args.values["--png"] ?? "\(ws.work)/calibrate"
        try mkdirp("\(dir)/sim"); try mkdirp("\(dir)/mac")
        var fixtures = args.positional
        if fixtures.isEmpty {
            fixtures = ["loupe.probe.colors", "loupe.probe.text", "loupe.probe.table", "loupe.probe.form", "loupe.probe.list", "loupe.probe.controls"]
            if !args.flags.contains("--probes") {
                Backend.current = .sim
                let slot = try runningSlot(ws)
                fixtures += (slot.stats()?["fixtures"] as? [String] ?? []).filter { !$0.contains("/") }
                Backend.current = .mac
            }
        }
        let style = args.values["--ios-style"] ?? (IOSStylePack.enabled ? "on" : "off")
        var results: [Result] = []
        for f in fixtures {
            let safe = f.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
            let simPNG = "\(dir)/sim/\(safe).png", macPNG = "\(dir)/mac/\(safe)-style-\(style).png"
            let sim = renderJSON(f, backend: "sim", png: simPNG, extra: [])
            let mac = renderJSON(f, backend: "mac", png: macPNG, extra: ["--ios-style", style])
            var r = Result(fixture: f)
            guard let sim, let mac else { r.note = "render failed (\(sim == nil ? "sim" : "mac"))"; results.append(r); continue }
            compareTrees(sim["nodes"] as? [[String: Any]] ?? [], mac["nodes"] as? [[String: Any]] ?? [], into: &r)
            if let p = pixelDiff(simPNG, macPNG) { (r.pixelDelta, r.pixelsOff) = p } else { r.note = "images differ in size" }
            results.append(r)
        }
        if args.flags.contains("--json") {
            let out = results.map { r -> [String: Any] in
                ["fixture": r.fixture, "matched": r.matched, "unmatched": r.unmatched, "frameDeltaPt": round2(r.frameDelta),
                 "pixelDelta": round2(r.pixelDelta), "pixelsOffPercent": round2(r.pixelsOff * 100), "note": r.note ?? NSNull()]
            }
            let data = try JSONSerialization.data(withJSONObject: ["iosStyle": style, "fixtures": out], options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            return
        }
        print("loupe calibrate: mac (--ios-style \(style)) against sim; PNGs in \(dir)")
        print("fixture".padding(toLength: 34, withPad: " ", startingAt: 0) + "  frames Δ pt  unmatched  pixels Δ  pixels off")
        for r in results {
            let line = r.fixture.prefix(34).padding(toLength: 34, withPad: " ", startingAt: 0)
                + String(format: "  %10.2f  %9d  %8.2f  %9.1f%%", r.frameDelta, r.unmatched, r.pixelDelta, r.pixelsOff * 100)
            print(line + (r.note.map { "  (\($0))" } ?? ""))
        }
        let ok = results.filter { $0.note == nil }
        if !ok.isEmpty {
            func mean(_ k: (Result) -> Double) -> Double { ok.map(k).reduce(0, +) / Double(ok.count) }
            print(String(format: "mean (%d screens)                    %10.2f  %9.1f  %8.2f  %9.1f%%", ok.count,
                         mean(\.frameDelta), mean { Double($0.unmatched) }, mean(\.pixelDelta), mean(\.pixelsOff) * 100))
        }
    }

    static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    /// Renders through a child `loupe` (each backend keeps its own host and build).
    static func renderJSON(_ fixture: String, backend: String, png: String, extra: [String]) -> [String: Any]? {
        guard let exe = Bundle.main.executablePath else { return nil }
        let r = try? Shell.run([exe, "render", fixture, "--backend", backend, "--json", "--png", png] + extra, stdoutOnly: true)
        guard let out = r?.out, let start = out.firstIndex(of: "{"),
              let o = try? JSONSerialization.jsonObject(with: Data(out[start...].utf8)) as? [String: Any], o["ok"] as? Bool == true else { return nil }
        return o
    }

    /// Elements matched by role and label in order; frame error over the matched ones.
    static func compareTrees(_ a: [[String: Any]], _ b: [[String: Any]], into r: inout Result) {
        func key(_ n: [String: Any]) -> String { "\(n["role"] ?? "")|\(n["label"] ?? "")" }
        var used = Set<Int>(), total = 0.0, from = 0
        for n in a {
            let k = key(n)
            guard let j = (from..<b.count).first(where: { !used.contains($0) && key(b[$0]) == k })
                    ?? (0..<b.count).first(where: { !used.contains($0) && key(b[$0]) == k }) else { r.unmatched += 1; continue }
            used.insert(j); from = j + 1
            let fa = n["frame"] as? [Double] ?? [0, 0, 0, 0], fb = b[j]["frame"] as? [Double] ?? [0, 0, 0, 0]
            total += zip(fa, fb).map { abs($0 - $1) }.reduce(0, +) / 4
            r.matched += 1
        }
        r.unmatched += b.count - used.count
        r.frameDelta = r.matched > 0 ? total / Double(r.matched) : 0
    }

    /// Mean absolute channel difference and the share of clearly different pixels,
    /// both images colour-matched into sRGB first (whatever space each is tagged with).
    static func pixelDiff(_ a: String, _ b: String) -> (Double, Double)? {
        guard let ia = load(a), let ib = load(b), ia.width == ib.width, ia.height == ib.height else { return nil }
        let (w, h) = (ia.width, ia.height)
        var total = 0, off = 0
        ia.pixels.withUnsafeBufferPointer { pa in
            ib.pixels.withUnsafeBufferPointer { pb in
                for i in 0..<(w * h) {
                    let o = i * 4
                    let dr = abs(Int(pa[o]) - Int(pb[o])), dg = abs(Int(pa[o + 1]) - Int(pb[o + 1])), db = abs(Int(pa[o + 2]) - Int(pb[o + 2]))
                    total += dr + dg + db
                    if max(dr, dg, db) > 24 { off += 1 }
                }
            }
        }
        return (Double(total) / Double(w * h * 3), Double(off) / Double(w * h))
    }

    struct Bitmap { let width: Int, height: Int; let pixels: [UInt8] }

    static func load(_ path: String) -> Bitmap? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let (w, h) = (img.width, img.height)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Bitmap(width: w, height: h, pixels: pixels)
    }

    /// `--update`: the simulator resolves every system colour; the table goes
    /// to Styles/ios-<version>.json in the loupe checkout.
    static func update(_ ws: Workspace) throws {
        let saved = Backend.current
        Backend.current = .sim
        defer { Backend.current = saved }
        let slot = try runningSlot(ws)
        let r = try slot.client(timeout: 60).call(["cmd": "colors"])
        guard r["ok"] as? Bool == true, let os = r["os"] as? String, let colors = r["colors"] as? [String: Any] else {
            throw LoupeError("the simulator host couldn't resolve the system colours: \(r["error"] ?? "?")")
        }
        try mkdirp(IOSStylePack.dir)
        // Metrics the Mac's UIKit gets wrong, measured on the probes in the simulator.
        var metrics: [String: Any] = [:]
        let tmp = "\(ws.work)/calibrate/update-table.png"
        try? mkdirp((tmp as NSString).deletingLastPathComponent)
        if let t = renderJSON("loupe.probe.table", backend: "sim", png: tmp, extra: []),
           let row = (t["nodes"] as? [[String: Any]] ?? []).first(where: { $0["role"] as? String == "button" }),
           let f = row["frame"] as? [Double] {
            metrics["insetGroupedMargin"] = f[0]
        }
        let out: [String: Any] = ["ios": os, "generatedBy": "loupe calibrate --update", "xcode": (try? Shell.run(["xcodebuild", "-version"]).out.split(separator: "\n").first.map(String.init)) ?? "?",
                                  "colors": colors, "metrics": metrics]
        let path = "\(IOSStylePack.dir)/ios-\(os).json"
        try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: path))
        print("wrote \(path) (\(colors.count) colours × 8 trait combinations; metrics \(metrics))")
    }
}
