// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors
//
// Ported from simless's SimlessKit (Templates/SimlessKit.swift, MIT-0), which
// simless compiled into the app. In loupe it lives in the injected runtime, so
// the app's sources and project never change.

// The render host: inside the app's own process (its iOS device build, run as
// a hidden Mac process), once the app has finished launching. It serves
// newline-delimited JSON on the slot's Unix domain socket (Runtime.swift:
// Server), mounts fixtures in a sceneless hidden window with emulated traits
// and safe areas, and answers with the accessibility tree and, on request, a PNG.
//
// Fixtures come from dylibs loupe compiles (`@testable import` of the app):
// the build's Loupe/Fixtures.swift, the app's #Preview blocks, and hot-reload
// patches. Each exports `loupe_fixtures_list` and `loupe_fixtures_make`
// (Sources/loupe/Patch.swift writes them). Two layers: previews underneath,
// fixtures (or the newest patch, which replaces them) on top.

import Foundation
import UIKit

enum RenderHost {
    static var started = false
    static var idleLimit: TimeInterval = 1800
    static var lastRequest = Date()
    static var renders = 0
    static var window: UIWindow?

    /// The language loupe launched this host with (`--locale`), if any.
    static var launchLocale: String? {
        let args = ProcessInfo.processInfo.arguments
        return args.firstIndex(of: "--loupe-locale").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }

    /// Called from the runtime's constructor, before the app's `main`: the
    /// server starts once the app has finished launching (its delegate or
    /// SwiftUI App has run), whatever kind of app it is.
    static func install(socket: String) {
        let args = ProcessInfo.processInfo.arguments
        if let j = args.firstIndex(of: "--loupe-idle"), j + 1 < args.count, let s = TimeInterval(args[j + 1]) { idleLimit = s }
        NotificationCenter.default.addObserver(forName: NSNotification.Name("UIApplicationDidFinishLaunchingNotification"),
                                               object: nil, queue: nil) { _ in
            // On the next turn of the main queue: the scene (and NSApplication) exist by then.
            DispatchQueue.main.async { start(socket: socket) }
        }
        // An app whose launch never posts the notification still gets a host.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if !started { runtimeLog("no didFinishLaunching after 15 s; starting the render host anyway") }
            start(socket: socket)
        }
    }

    /// Body text at Large and at AX5, as UIFont reports it with the Dynamic
    /// Type hook (interpose.c): 17 and 53 on an iPhone. A private CoreText
    /// ABI the hook relies on could change with macOS; when the probe doesn't
    /// see 17/53 the hook turns itself off (fonts then don't scale) and says so.
    static var dynamicType: [String: Any] = [:]

    static func probeDynamicType() {
        func body(_ category: UIContentSizeCategory) -> Double {
            Double(UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: category)).pointSize)
        }
        guard loupe_dynamic_type_enabled() != 0 else { dynamicType = ["hook": "off (LOUPE_DYNAMIC_TYPE=0)"]; return }
        let large = body(.large), ax5 = body(.accessibilityExtraExtraExtraLarge)
        dynamicType = ["large": large, "ax5": ax5, "hook": "on"]
        if large != 17 || ax5 != 53 {
            loupe_dynamic_type_set(0)
            dynamicType["hook"] = "off (probe saw body \(large)/\(ax5) pt at Large/AX5, not 17/53)"
            runtimeLog("warning: Dynamic Type hook disabled: body text was \(large) pt at Large and \(ax5) pt at AX5 (expected 17 and 53); --text-size won't scale fonts on this macOS")
        }
    }

    private static func start(socket: String) {
        guard !started else { return }
        started = true
        probeDynamicType()
        Headless.hide()
        removeStalePatches()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            if Date().timeIntervalSince(lastRequest) > idleLimit { exit(0) }
        }
        UIAutomation.enableAutomation()
        Appearance.install()
        FrozenDisplayLink.install()
        let w = renderWindow()
        Server.start(socket: socket)
    }

    // MARK: - Fixture layers

    typealias ListFn = @convention(c) () -> Int
    typealias MakeFn = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>?) -> Int

    struct Layer {
        let names: [String]
        let kinds: [String: String]
        let make: MakeFn
        let generation: Int
    }

    static var fixtures: Layer?
    static var previews: Layer?

    static var names: [String] {
        let top = fixtures?.names ?? []
        return top + (previews?.names ?? []).filter { !top.contains($0) }
    }

    static var entries: [[String: Any]] {
        var out: [[String: Any]] = (fixtures?.names ?? []).map { ["name": $0, "kind": fixtures?.kinds[$0] ?? "swiftui", "layer": "fixtures"] }
        let top = Set(fixtures?.names ?? [])
        for n in previews?.names ?? [] where !top.contains(n) { out.append(["name": n, "kind": previews?.kinds[n] ?? "swiftui", "layer": "previews"]) }
        return out
    }

    static func makeController(_ name: String, options: String) -> UIViewController? {
        if Probes.names.contains(name), fixtures?.kinds[name] == nil { return Probes.make(name) }
        for layer in [fixtures, previews].compactMap({ $0 }) where layer.kinds[name] != nil {
            let raw = name.withCString { n in options.withCString { layer.make(n, $0) } }
            guard raw != 0, let pointer = UnsafeRawPointer(bitPattern: raw) else { return nil }
            return Unmanaged<UIViewController>.fromOpaque(pointer).takeRetainedValue()
        }
        return nil
    }

    /// Loads a dylib loupe placed in this host's tmp folder.
    static func load(_ req: [String: Any]) -> [String: Any] {
        guard let file = req["file"] as? String, !file.contains("/"), file.hasSuffix(".dylib") else {
            return ["ok": false, "error": "load needs a dylib's file name"]
        }
        let start = CFAbsoluteTimeGetCurrent()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(file).path
        defer { unlink(path) }   // the code stays mapped; the file is no longer needed
        // dlopen of quarantined code blocks on a Gatekeeper prompt, which would
        // hang a headless host. loupe never produces quarantined dylibs; refuse
        // rather than hang if one appears anyway.
        if getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 {
            return ["ok": false, "error": "\(file) is quarantined; refusing to load"]
        }
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            return ["ok": false, "error": "dlopen: " + String(cString: dlerror())]
        }
        guard let list = dlsym(handle, "loupe_fixtures_list"), let make = dlsym(handle, "loupe_fixtures_make") else {
            return ["ok": false, "error": "\(file) has no loupe_fixtures_list/loupe_fixtures_make"]
        }
        var listing: NSArray = []
        var thrown: String?
        let error = catchingExceptions {
            let raw = unsafeBitCast(list, to: ListFn.self)()
            if raw != 0, let p = UnsafeRawPointer(bitPattern: raw) { listing = Unmanaged<NSArray>.fromOpaque(p).takeRetainedValue() }
        }
        if let error { thrown = error }
        if let thrown { return ["ok": false, "error": "registering the fixtures threw \(thrown)"] }
        var names: [String] = []
        var kinds: [String: String] = [:]
        for case let pair as NSArray in listing where pair.count == 2 {
            guard let name = pair[0] as? String else { continue }
            names.append(name)
            kinds[name] = pair[1] as? String ?? "swiftui"
        }
        let layer = Layer(names: names, kinds: kinds, make: unsafeBitCast(make, to: MakeFn.self),
                          generation: req["generation"] as? Int ?? 0)
        if req["layer"] as? String == "previews" { previews = layer } else { fixtures = layer }
        return ["ok": true, "patch": fixtures?.generation ?? 0, "fixtures": self.names,
                "loadMs": (CFAbsoluteTimeGetCurrent() - start) * 1000]
    }

    /// Patches left over from a previous host process.
    private static func removeStalePatches() {
        let tmp = FileManager.default.temporaryDirectory
        for f in (try? FileManager.default.contentsOfDirectory(atPath: tmp.path)) ?? [] where f.hasPrefix("Loupe") && f.hasSuffix(".dylib") {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(f))
        }
    }

    // MARK: - Protocol

    static let commands: Set<String> = ["stats", "render", "tree", "load", "stop", "colors"]

    /// Runs a render-host command on the main thread; `reply` is called there.
    static func handle(_ cmd: String, _ req: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async {
            lastRequest = Date()
            switch cmd {
            case "stats":
                reply(["ok": true, "pid": Int(getpid()), "tmp": FileManager.default.temporaryDirectory.path,
                       "fixtures": names, "entries": entries, "patch": fixtures?.generation ?? 0,
                       "fixturesLoaded": fixtures != nil, "previewsLoaded": previews != nil,
                       "renders": renders, "footprintMB": footprintMB(), "locale": launchLocale ?? NSNull(),
                       "runtime": runtimeVersion, "dynamicType": dynamicType, "iosStyle": IOSStyle.active])
            case "render":
                renderSettled(req, reply)
            case "tree":
                // The screen as it is now, after `loupe act` interacted with it.
                guard let m = mounted else { return reply(["ok": false, "error": "nothing rendered yet"]) }
                m.host.view.layoutIfNeeded()
                applySafeArea(m.host, m.safeArea)
                reply(finish(Mounted(name: m.name, host: m.host, rect: m.rect, start: CFAbsoluteTimeGetCurrent(), scale: m.scale, safeArea: m.safeArea), req))
            case "load":
                reply(load(req))
            case "colors":
                // The system colours as this OS resolves them (`loupe calibrate --update`, from the simulator).
                reply(["ok": true, "os": UIDevice.current.systemVersion, "simulator": onSim, "colors": Probes.resolveColors()])
            case "stop":
                reply(["ok": true])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { exit(0) }
            default:
                reply(["ok": false, "error": "unknown cmd \(cmd)"])
            }
        }
    }

    // MARK: - Rendering

    /// The window fixtures render into: a standalone hidden window with no
    /// scene. It still lays out, draws and vends an accessibility tree.
    static func renderWindow() -> UIWindow {
        if framesMode {
            // --frames: UIKit screens need a scene (appearance, animations); on the
            // Mac SwiftUI draws only without one, and in the simulator SwiftUI's
            // animations stand still in a window of the app's scene.
            if !framesUIKit { return sceneless() }
            if !onSim { return macSceneWindow() ?? sceneless() }
        }
        if let window { return window }
        // In the simulator the window joins the app's scene, above its windows:
        // a sceneless one there got the screen's insets at some screen updates
        // and the status bar's at others.
        if ProcessInfo.processInfo.environment["LOUPE_SIM"] == "1", let w = sceneWindow() {
            window = w
            UIAutomation.renderWindow = w
            return w
        }
        return sceneless()
    }

    private static var scenelessWindow: UIWindow?
    private static func sceneless() -> UIWindow {
        let w = scenelessWindow ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        w.isHidden = false
        scenelessWindow = w
        if !onSim || !framesMode { window = w }
        UIAutomation.renderWindow = w
        return w
    }

    private static func sceneWindow() -> UIWindow? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return nil }
        let w = UIWindow(windowScene: scene)
        w.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        w.windowLevel = .alert + 1
        w.isHidden = false
        return w
    }

    /// `--frames` on the Mac: a window in the app's (hidden) scene. In the
    /// sceneless window UIKit never sends viewDidAppear and Core Animation has
    /// no context to run animations in, so UIKit motion couldn't be sampled.
    static var framesMode = false
    /// The fixture is a UIKit one (SwiftUI draws only in the sceneless window on the Mac).
    static var framesUIKit = false
    private static var framesWindow: UIWindow?
    private static func macSceneWindow() -> UIWindow? {
        if framesWindow == nil { framesWindow = sceneWindow() }
        if let w = framesWindow { UIAutomation.renderWindow = w }
        return framesWindow
    }

    /// A fixture put on the canvas, before its tree is read.
    struct Mounted {
        let name: String
        let host: UIViewController
        let rect: CGRect
        let start: CFAbsoluteTime
        var scale: CGFloat = 3
        var safeArea: UIEdgeInsets = .zero
    }

    /// Sets the controller's extra safe area so its total is `wanted`, whatever
    /// the window adds (nothing on the Mac; in the simulator the screen's own
    /// insets, which can arrive a frame later, so this runs again while settling).
    static func applySafeArea(_ host: UIViewController, _ wanted: UIEdgeInsets) {
        let current = host.additionalSafeAreaInsets, total = host.view.safeAreaInsets
        let base = UIEdgeInsets(top: total.top - current.top, left: total.left - current.left,
                                bottom: total.bottom - current.bottom, right: total.right - current.right)
        let extra = UIEdgeInsets(top: wanted.top - base.top, left: wanted.left - base.left,
                                 bottom: wanted.bottom - base.bottom, right: wanted.right - base.right)
        if extra != current {
            host.additionalSafeAreaInsets = extra
            host.view.layoutIfNeeded()
        }
    }

    static var mounted: Mounted?

    private static func iOSColor(_ light: Int, dark: Int) -> UIColor {
        func color(_ rgb: Int) -> UIColor {
            UIColor(red: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
        return UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) }
    }

    private static var appAccent: UIColor { (Bundle.main.object(forInfoDictionaryKey: "NSAccentColorName") as? String)
        .flatMap { UIColor(named: $0) } ?? UIColor(named: "AccentColor") ?? (IOSStyle.colorsOn ? UIColor.systemBlue : iOSColor(0x007AFF, dark: 0x0A84FF)) }

    static var onSim: Bool { ProcessInfo.processInfo.environment["LOUPE_SIM"] == "1" }
    /// Frozen-time frames (LOUPE_FRAMES_REALTIME=1 takes them on the real clock instead).
    static var exactFrames: Bool { ProcessInfo.processInfo.environment["LOUPE_FRAMES_REALTIME"] == nil }
    static var clockFrames: Bool { exactFrames && ProcessInfo.processInfo.environment["LOUPE_FRAMES_CLOCK"] != "0" }
    static var speedFrames: Bool { exactFrames && ProcessInfo.processInfo.environment["LOUPE_FRAMES_SPEED"] != "0" }

    /// How fast the fixture's layers run while `settle: finish` fast-forwards them.
    static let fastForward: Float = 50
    /// The longest `settle: finish` waits for the screen to hold still.
    static let finishCap = 1.5

    /// Renders a fixture and answers once it holds still. Its work runs on the
    /// main actor, which is busy with this request, so the render gives the
    /// main queue back in frames and answers when done:
    /// - `settle: finish` (default): animations off while mounting, SwiftUI
    ///   transactions without animation, the window's layers fast-forwarded, then
    ///   frames until no layer animates and two passes in a row lay out the same
    ///   (at most 1.5 s), then `settleMs` more.
    /// - `settle: off`: `settleMs` of real time, as simless did.
    /// - `frames: [ms]`: real-speed animations, a PNG at each time after mount.
    static func renderSettled(_ req: [String: Any], _ reply: @escaping ([String: Any]) -> Void) {
        NetworkGuard.reset(mode: req["network"] as? String)
        let frames = (req["frames"] as? [Double])?.sorted()
        // The previous render's window keeps nothing: frames and renders may use different ones.
        if (frames != nil) != framesMode { for w in [framesWindow, scenelessWindow, window] { w?.rootViewController = nil } }
        framesMode = frames != nil
        if let name = req["fixture"] as? String {
            framesUIKit = (fixtures?.kinds[name] ?? previews?.kinds[name]) == "uikit"
        }
        let finishing = frames == nil && (req["settle"] as? String ?? "finish") == "finish"
        let window = renderWindow()
        window.layer.speed = finishing ? fastForward : 1
        window.layer.timeOffset = 0
        // --frames: animation time stands still from mount on (layer time and the
        // media clock); each frame then sets it to exactly mount + t.
        var frameStart = 0.0
        if frames != nil {
            frameStart = loupe_clock_real()
            // Layer time stops at the real media time of mount (animations then
            // date themselves in it, UIKit's and, in a render server, SwiftUI's).
            window.layer.speed = speedFrames ? 0 : 1
            if speedFrames { window.layer.timeOffset = frameStart }
            if clockFrames { loupe_clock_set(frameStart) }
        }
        if finishing { UIView.setAnimationsEnabled(false) }
        var mountedResult: Result<Mounted, MountError>!
        let thrown = catchingExceptions { mountedResult = mount(req, animations: !finishing) }
        if finishing { UIView.setAnimationsEnabled(true) }
        if let thrown {
            window.layer.speed = 1
            loupe_clock_release()
            return reply(["ok": false, "error": "UIKit threw \(thrown) while building the fixture"])
        }
        switch mountedResult! {
        case .failure(let e):
            window.layer.speed = 1
            loupe_clock_release()
            reply(e.response)
        case .success(let m):
            let mountedAt = Date()
            if let frames { return captureFrames(m, req, frames, clock: frameStart, reply) }
            // SwiftUI fills in some labels (a Menu's custom label on the Mac) only
            // after something has read them once, on a later turn of the main
            // queue. Read once now; the tree is read after that turn.
            _ = collect(m.host.view)
            let extra = min(max((req["settleMs"] as? Double) ?? 0, 0) / 1000, 10)
            var notes: [String] = []
            func wait(_ seconds: Double, then: @escaping () -> Void) {
                let until = Date().addingTimeInterval(seconds)
                func frame() {
                    applySafeArea(m.host, m.safeArea)
                    m.host.view.layoutIfNeeded()
                    if Date() < until { DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { frame() } } else { then() }
                }
                DispatchQueue.main.async { frame() }
            }
            func done() {
                window.layer.speed = 1
                var r = finish(m, req)
                if !notes.isEmpty { r["settleNotes"] = notes }
                reply(r)
            }
            guard finishing else { return wait(max(extra, 0.016), then: done) }
            Motion.reset()
            var previous: [Double]? = nil, still = 0
            func step() {
                applySafeArea(m.host, m.safeArea)
                m.host.view.layoutIfNeeded()
                let (signature, moving) = Motion.sample(window.layer, speed: Double(fastForward))
                still = (signature == previous && !moving) ? still + 1 : 0
                previous = signature
                if still >= 2 {
                    wait(extra, then: done)
                } else if Date().timeIntervalSince(mountedAt) > finishCap {
                    notes.append("still animating after \(finishCap) s\(Motion.lastMoving.map { " (\($0))" } ?? "")")
                    wait(extra, then: done)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { step() }
                }
            }
            DispatchQueue.main.async { step() }
        }
    }

    /// `--frames`: a PNG at each time after mount, on frozen animation time:
    /// the window's layers run at speed 0 with `timeOffset` = t (Core Animation
    /// and UIKit's animations, springs included, both in-process and in a render
    /// server), and the media clock reads mount + t (SwiftUI steps its own
    /// animations with it). A frame lands exactly on its time, whatever drawing
    /// costs. The tree (and `image`) is the last frame's.
    private static func captureFrames(_ first: Mounted, _ req: [String: Any], _ times: [Double], clock start: Double,
                                      _ reply: @escaping ([String: Any]) -> Void) {
        let m = first
        let window = m.host.view.window ?? renderWindow()
        /// Time zero is when the screen has appeared: UIKit calls viewDidAppear
        /// (where UIKit screens start their animations) a few real frames after
        /// mount, and adds its animations on a following update cycle; Core
        /// Animation dates them when that transaction commits. Animation time
        /// stays frozen throughout.
        func settleAtZero(_ m: Mounted) {
            let deadline = Date().addingTimeInterval(1.5)
            while !Appearance.appeared(m.host), Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            }
            for _ in 0..<4 {
                CATransaction.flush()
                m.host.view.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.017))
            }
            CATransaction.flush()
        }
        settleAtZero(m)
        var origin = start
        // Core Animation animations (UIKit's) carry their start: the earliest
        // beginTime under the window, in its layer time, which is what frames set.
        var begins: [Double] = []
        func collectBegins(_ l: CALayer, _ depth: Int = 0) {
            guard depth < 40 else { return }
            for k in l.animationKeys() ?? [] {
                if let a = l.animation(forKey: k), a.repeatCount < 1e6, a.beginTime > 0 { begins.append(a.beginTime) }
            }
            l.sublayers?.forEach { collectBegins($0, depth + 1) }
        }
        if speedFrames { collectBegins(window.layer) }
        if let firstBegin = begins.min(), firstBegin >= start - 0.001, firstBegin < start + 2 {
            origin = firstBegin
        } else if clockFrames || speedFrames {
            // SwiftUI's animations start on a later update than the frozen mount
            // (onAppear, then the next tick) and carry no Core Animation start.
            // Find it: step animation time a frame at a time until the screen
            // moves (two changes in a row: one alone can be onAppear's own state
            // update); the animation started on the first of them. Accurate to
            // about a frame (16 ms).
            let step = 1.0 / 60
            var previous = thumbnail(m), clock = start, candidate: Double?
            while clock - start < 1.0 {
                clock += step
                if clockFrames { loupe_clock_set(clock) }
                if speedFrames { window.layer.timeOffset = clock }
                RunLoop.main.run(until: Date().addingTimeInterval(0.004))
                m.host.view.layoutIfNeeded()
                let current = thumbnail(m)
                if current != previous {
                    if let c = candidate { origin = c; break }
                    candidate = clock
                } else {
                    candidate = nil
                }
                previous = current
            }
        }
        if !exactFrames { return realTimeFrames(m, req, times, reply) }
        var shots: [[String: Any]] = []
        for t in times {
            if speedFrames { window.layer.timeOffset = origin + t / 1000 }
            if clockFrames { loupe_clock_set(origin + t / 1000) }
            // A couple of turns for SwiftUI (and UIKit) to update to the new time;
            // the canvas's safe area is held (a scene window's own insets can
            // arrive meanwhile and would move the layout between frames).
            for _ in 0..<3 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.008))
                applySafeArea(m.host, m.safeArea)
                m.host.view.layoutIfNeeded()
            }
            CATransaction.flush()
            shots.append(["ms": t, "actualMs": t, "png": snapshot(m)])
        }
        var r = finish(m, req)
        r["frames"] = shots
        loupe_clock_release()
        window.layer.speed = 1
        window.layer.timeOffset = 0
        reply(r)
    }

    /// Frames on the real clock: each as soon as its time has passed (late when
    /// drawing takes longer than the gap; `actualMs` says when).
    private static func realTimeFrames(_ m: Mounted, _ req: [String: Any], _ times: [Double],
                                       _ reply: @escaping ([String: Any]) -> Void) {
        let start = Date()
        var shots: [[String: Any]] = []
        for t in times {
            while Date().timeIntervalSince(start) * 1000 < t { RunLoop.main.run(until: Date().addingTimeInterval(0.004)) }
            shots.append(["ms": t, "actualMs": (Date().timeIntervalSince(start) * 1000).rounded(), "png": snapshot(m)])
        }
        var r = finish(m, req)
        r["frames"] = shots
        reply(r)
    }

    /// The screen drawn small (a quarter point per pixel), to notice that it changed.
    private static func thumbnail(_ m: Mounted) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0.25
        let img = UIGraphicsImageRenderer(bounds: m.rect, format: format).image { _ in
            m.host.view.drawHierarchy(in: m.rect, afterScreenUpdates: true)
        }
        return img.cgImage?.dataProvider?.data as Data? ?? Data()
    }

    /// What the window shows right now, animations mid-flight included.
    /// SwiftUI moves its views frame by frame, so drawing the hierarchy shows
    /// them where they are; Core Animation animations (UIKit's) only change the
    /// presentation layers, which drawing ignores, so their animated properties
    /// are put on the model layers for the drawing, then put back.
    private static func snapshot(_ m: Mounted) -> String {
        var restore: [(CALayer, String, Any?)] = []
        func visit(_ layer: CALayer) {
            if let keys = layer.animationKeys(), !keys.isEmpty, let p = layer.presentation() {
                for key in keys {
                    guard let a = layer.animation(forKey: key) as? CAPropertyAnimation, let path = a.keyPath else { continue }
                    restore.append((layer, path, layer.value(forKeyPath: path)))
                    layer.setValue(p.value(forKeyPath: path), forKeyPath: path)
                }
            }
            layer.sublayers?.forEach(visit)
        }
        // The Mac's drawing reads the model layers; so does the simulator's for
        // UIKit's animations at a frozen layer time (SwiftUI's there are taken
        // in real time, as the render server draws them).
        if exactFrames {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            visit(m.host.view.layer)
            CATransaction.commit()
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = m.scale
        let img = UIGraphicsImageRenderer(bounds: m.rect, format: format).image { _ in
            if framesMode, framesUIKit, exactFrames {
                // UIKit screens: the layer tree drawn in-process from the model
                // (now holding the presentation values). Drawing through the
                // window went to a render server that dated the animations its own way.
                m.host.view.layer.render(in: UIGraphicsGetCurrentContext()!)
            } else {
                m.host.view.drawHierarchy(in: m.rect, afterScreenUpdates: true)
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (layer, path, value) in restore.reversed() { layer.setValue(value, forKeyPath: path) }
        CATransaction.commit()
        return img.pngData()?.base64EncodedString() ?? ""
    }

    struct MountError: Error { let response: [String: Any] }

    private static func mount(_ req: [String: Any], animations: Bool) -> Result<Mounted, MountError> {
        guard let name = req["fixture"] as? String, names.contains(name) || Probes.names.contains(name) else {
            let none = fixtures == nil && previews == nil
            return .failure(MountError(response: ["ok": false, "fixtures": names,
                "error": none ? "no fixtures loaded in this host (did Loupe/Fixtures.swift compile? `loupe up` says)"
                              : "unknown fixture '\(req["fixture"] as? String ?? "")'"]))
        }
        let textSize = req["textSize"] as? String
        var options = animations ? "" : "animations=off"
        if let textSize { options += ";textSize=\(textSize)" }
        guard let host = makeController(name, options: options) else {
            return .failure(MountError(response: ["ok": false, "error": "fixture '\(name)' made no view controller"]))
        }
        let window = renderWindow()
        let start = CFAbsoluteTimeGetCurrent()
        let width = req["width"] as? Double ?? 402, height = req["height"] as? Double ?? 874
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        // Whatever the last fixture (or `act`) presented goes with it.
        if let presented = window.rootViewController?.presentedViewController { presented.dismiss(animated: false) }
        window.frame = rect
        if let model = req["model"] as? String { DeviceModel.current = model }
        host.overrideUserInterfaceStyle = req["style"] as? String == "dark" ? .dark : .light
        // The hidden window lands on whichever display macOS picks; the device's
        // own scale (3× for current iPhones) so layout rounding and PNGs match it.
        let scale = req["scale"] as? Double ?? 3
        host.traitOverrides.displayScale = scale
        window.traitOverrides.displayScale = scale
        // The hidden window is never the key window, and on the Mac controls in
        // an inactive window draw inactive (gray prominent buttons): a device's
        // screen is always active.
        host.traitOverrides.activeAppearance = .active
        // An iOS app on a Mac reports iPad-like traits; give phone canvases a
        // phone's size classes and, on the Mac, the device's safe areas (notch,
        // home indicator). The idiom stays iPad unless asked: under .phone on the
        // Mac, SwiftUI's Stepper recurses until the stack overflows.
        func sizeClass(_ s: String?, _ fallback: UIUserInterfaceSizeClass) -> UIUserInterfaceSizeClass {
            s == "compact" ? .compact : s == "regular" ? .regular : fallback
        }
        host.traitOverrides.horizontalSizeClass = sizeClass(req["horizontal"] as? String, width < 600 ? .compact : .regular)
        host.traitOverrides.verticalSizeClass = sizeClass(req["vertical"] as? String, .regular)
        if let size = textSize.flatMap({ textSizes[$0] }) { host.traitOverrides.preferredContentSizeCategory = size }
        // `--idiom phone`: a phone's control metrics and idiom branches.
        if req["idiom"] as? String == "phone" { host.traitOverrides.userInterfaceIdiom = .phone }
        // An iPad canvas in loupe's (iPhone) simulator.
        if req["idiom"] as? String == "pad" { host.traitOverrides.userInterfaceIdiom = .pad }
        let wantedSafeArea = UIEdgeInsets(top: req["safeTop"] as? Double ?? 0, left: req["safeLeft"] as? Double ?? 0,
                                          bottom: req["safeBottom"] as? Double ?? 0, right: req["safeRight"] as? Double ?? 0)
        host.additionalSafeAreaInsets = .zero
        // iOS's colors, not the Mac's accent: the app's accent color when it
        // has one, else iOS blue (a tint the fixture sets itself wins), and iOS
        // green for switches that are on.
        window.tintColor = appAccent
        if UISwitch.appearance().onTintColor == nil { UISwitch.appearance().onTintColor = IOSStyle.colorsOn ? UIColor.systemGreen : iOSColor(0x34C759, dark: 0x30D158) }
        window.rootViewController = host
        host.view.frame = rect
        host.view.layoutIfNeeded()
        // The emulated device's safe area: what the window gives (nothing on the
        // Mac, the simulator screen's own in the simulator) topped up or cut
        // down to the canvas's.
        applySafeArea(host, wantedSafeArea)
        // One frame for UIKit and SwiftUI to commit, then lay out again.
        RunLoop.main.run(until: Date().addingTimeInterval(0.016))
        host.view.layoutIfNeeded()
        // A window nobody shows (macOS's hidden one, or the simulator's headless
        // screen) gets no appearance callbacks: send them, so
        // work a screen starts in viewWillAppear/viewDidAppear (loads,
        // animations) happens as on a device.
        if !Appearance.appeared(host) {
            // UIKit leaves the root stuck in "appearing" (state 1): the transition
            // ends with a screen update that never comes. Finish it the way UIKit
            // would (children follow), or call viewDidAppear directly.
            let finishSel = NSSelectorFromString("_setViewAppearState:isAnimating:")
            if host.responds(to: finishSel) {
                typealias F = @convention(c) (AnyObject, Selector, Int32, Bool) -> Void
                unsafeBitCast(host.method(for: finishSel), to: F.self)(host, finishSel, 2, false)
            }
            if !Appearance.appeared(host) { host.viewDidAppear(false) }
            host.view.layoutIfNeeded()
        }
        applySafeArea(host, wantedSafeArea)
        if IOSStyle.parts.contains("metrics") { IOSStyle.fixTableMargins(host.view) }
        let m = Mounted(name: name, host: host, rect: rect, start: start, scale: CGFloat(scale), safeArea: wantedSafeArea)
        mounted = m
        return .success(m)
    }

    /// Reads the mounted fixture's tree (and PNG) into the response.
    private static func finish(_ m: Mounted, _ req: [String: Any]) -> [String: Any] {
        let (name, host, rect, start) = (m.name, m.host, m.rect, m.start)
        // UIKit can hand the window's insets down later (in the simulator the
        // status bar's or screen's arrive with a screen update): converge, with a
        // committed transaction each time, before reading and drawing.
        func converge() {
            for _ in 0..<8 {
                applySafeArea(host, m.safeArea)
                CATransaction.flush()
                host.view.window?.layoutIfNeeded()
                if host.view.safeAreaInsets == m.safeArea { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.016))
            }
        }
        // One screen update before anything is read: on the Mac, UIKit finishes a
        // large-title navigation bar's layout (and the list insets under it) only
        // when the window draws, which a tree-only render never did.
        _ = thumbnail(Mounted(name: name, host: host, rect: rect, start: start, scale: m.scale, safeArea: m.safeArea))
        converge()
        var r: [String: Any] = ["ok": true, "patch": fixtures?.generation ?? 0, "fixture": name]
        if req["image"] as? Bool == true {
            let format = UIGraphicsImageRendererFormat()
            format.scale = m.scale
            var drawn = false
            var img = UIImage()
            for _ in 0..<3 {
                img = UIGraphicsImageRenderer(bounds: rect, format: format).image { _ in
                    drawn = host.view.drawHierarchy(in: rect, afterScreenUpdates: true)
                }
                // Drawing commits a screen update, which in the simulator can bring
                // other insets (the screen's instead of the status bar's): match them
                // and draw again, without turning the run loop in between.
                if host.view.safeAreaInsets == m.safeArea { break }
                applySafeArea(host, m.safeArea)
            }
            r["png"] = img.pngData()?.base64EncodedString()
            r["capture"] = ["drawHierarchy": drawn, "scale": Double(m.scale),
                            "pixels": [Double(img.size.width * img.scale), Double(img.size.height * img.scale)]]
        }
        r["nodes"] = collect(host.view)
        renders += 1
        Headless.hide()
        let tc = host.traitCollection, insets = host.view.safeAreaInsets
        func sizeClass(_ s: UIUserInterfaceSizeClass) -> String { s == .compact ? "compact" : s == .regular ? "regular" : "unspecified" }
        func idiom(_ i: UIUserInterfaceIdiom) -> String {
            switch i { case .phone: "phone"; case .pad: "pad"; case .mac: "mac"; default: "other" }
        }
        var traits: [String: Any] = ["horizontalSizeClass": sizeClass(tc.horizontalSizeClass), "verticalSizeClass": sizeClass(tc.verticalSizeClass),
                                     "idiom": idiom(tc.userInterfaceIdiom), "deviceIdiom": idiom(UIDevice.current.userInterfaceIdiom),
                                     "windowIdiom": idiom(host.view.window?.traitCollection.userInterfaceIdiom ?? .unspecified),
                                     "scale": Double(tc.displayScale),
                                     "contentsScale": { () -> Double in
                                         func find(_ v: UIView) -> UIView? { if v is UILabel { return v }; for c in v.subviews { if let f = find(c) { return f } }; return nil }
                                         return Double(find(host.view)?.layer.contentsScale ?? -1)
                                     }(),
                                     "screenScale": Double(host.view.window?.screen.scale ?? -1),
                                     "additionalSafeArea": [host.additionalSafeAreaInsets.top, host.additionalSafeAreaInsets.bottom].map { Double($0) },
                                     "windowSafeArea": [host.view.window?.safeAreaInsets.top ?? -1, host.view.window?.safeAreaInsets.bottom ?? -1].map { Double($0) },
                                     "windowScene": host.view.window?.windowScene != nil,
                                     "safeArea": [insets.top, insets.left, insets.bottom, insets.right].map { Double($0) },
                                     "onMac": ProcessInfo.processInfo.isiOSAppOnMac]
        if let t = req["textSize"] as? String { traits["textSize"] = t }
        r["traits"] = traits
        r["renderMs"] = (CFAbsoluteTimeGetCurrent() - start) * 1000
        r["network"] = NetworkGuard.events()
        if let l = launchLocale { r["locale"] = l }
        return r
    }

    private static let textSizes: [String: UIContentSizeCategory] = [
        "xs": .extraSmall, "s": .small, "m": .medium, "l": .large, "xl": .extraLarge, "xxl": .extraExtraLarge,
        "xxxl": .extraExtraExtraLarge, "ax1": .accessibilityMedium, "ax2": .accessibilityLarge,
        "ax3": .accessibilityExtraLarge, "ax4": .accessibilityExtraExtraLarge, "ax5": .accessibilityExtraExtraExtraLarge,
    ]

    // MARK: - Accessibility tree

    static func collect(_ root: UIView) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var seen = Set<ObjectIdentifier>()
        // accessibilityFrame is in screen space; frames are reported relative to the host view.
        let origin = root.accessibilityFrame.origin
        func visit(_ obj: NSObject, depth: Int) {
            guard depth < 80, seen.insert(ObjectIdentifier(obj)).inserted else { return }
            if let v = obj as? UIView, v.isHidden || v.alpha < 0.01 { return }
            if obj.isAccessibilityElement {
                let cls = String(describing: type(of: obj))
                // A split view's column resize handle: unlabeled, full height, and
                // partly off screen when the sidebar is hidden. Not app content.
                if cls.contains("SplitViewController"), cls.contains("Separator") { return }
                let a = obj.accessibilityFrame
                // No frame, so not on screen: SwiftUI leaves such an element for
                // a `.safeAreaBar` whose content has none.
                if a.isNull || ![a.minX, a.minY, a.width, a.height].allSatisfy({ $0.isFinite }) { return }
                let id = obj.responds(to: NSSelectorFromString("accessibilityIdentifier"))
                    ? obj.value(forKey: "accessibilityIdentifier") as? String : nil
                let traits = obj.accessibilityTraits
                let field = obj is UITextField || (obj as? UITextView)?.isEditable == true
                var node: [String: Any] = [
                    "role": field ? "field" : traits.contains(.toggleButton) || obj is UISwitch ? "switch" : role(traits),
                    "frame": [a.minX - origin.x, a.minY - origin.y, a.width, a.height].map { (Double($0) * 10).rounded() / 10 },
                ]
                if let l = label(of: obj) { node["label"] = l }
                if let v = obj.accessibilityValue { node["value"] = v }
                if let id, !id.isEmpty { node["id"] = id }
                if cls.hasPrefix("_UI") { node["system"] = true }
                if let p = (obj as? UITextField)?.placeholder, !p.isEmpty { node["placeholder"] = p }
                out.append(node)
                // VoiceOver treats an element as one unit and doesn't descend into it
                // (a Toggle row's switch, a Picker's value text). Neither do we.
                return
            }
            // A container that lists its accessibility elements replaces its
            // subviews for VoiceOver; only fall back to subviews when it lists none.
            var children: [NSObject] = []
            if let elements = obj.accessibilityElements as? [NSObject], !elements.isEmpty {
                children = elements
            } else {
                let n = obj.accessibilityElementCount()
                if n != NSNotFound && n > 0 {
                    for i in 0..<n { if let e = obj.accessibilityElement(at: i) as? NSObject { children.append(e) } }
                }
            }
            if children.isEmpty, let view = obj as? UIView { children = view.subviews }
            for c in children { visit(c, depth: depth + 1) }
        }
        visit(root, depth: 0)
        return out
    }

    /// An element's label. On the Mac a control with a custom label (a Menu
    /// row) can have none, where iOS reads its texts: "Landing page, Chats".
    /// Those texts are its automation elements, as XCUITest sees them.
    private static func label(of obj: NSObject) -> String? {
        if let l = obj.accessibilityLabel, !l.isEmpty { return l }
        // Asking for them is what makes SwiftUI fill in the label, the first time.
        let children = (obj.automationElements as? [NSObject]) ?? []
        if let l = obj.accessibilityLabel, !l.isEmpty { return l }
        let texts = children.compactMap { e -> String? in
            let t = e.accessibilityTraits
            guard t.contains(.staticText), !t.contains(.image), let l = e.accessibilityLabel, !l.isEmpty else { return nil }
            return l
        }
        return texts.isEmpty ? obj.accessibilityLabel : texts.joined(separator: ", ")
    }

    private static func role(_ t: UIAccessibilityTraits) -> String {
        if t.contains(.button) { return "button" }
        if t.contains(.link) { return "link" }
        if t.contains(.searchField) { return "search" }
        if t.contains(.header) { return "header" }
        if t.contains(.image) { return "image" }
        if t.contains(.adjustable) { return "adjustable" }
        if t.contains(.staticText) { return "text" }
        return "element"
    }

    // MARK: - Helpers

    /// Display-link timestamps follow the frozen clock too: SwiftUI dates the
    /// start of an animation by the tick it begins on.
    enum FrozenDisplayLink {
        static func install() {
            guard let cls = NSClassFromString("CADisplayLink") else { return }
            for name in ["timestamp", "targetTimestamp"] {
                let sel = NSSelectorFromString(name)
                guard let m = class_getInstanceMethod(cls, sel) else { continue }
                typealias Getter = @convention(c) (AnyObject, Selector) -> Double
                let original = unsafeBitCast(method_getImplementation(m), to: Getter.self)
                let target = name == "targetTimestamp"
                let block: @convention(block) (AnyObject) -> Double = { link in
                    let frozen = loupe_clock_frozen()
                    guard frozen >= 0 else { return original(link, sel) }
                    return target ? frozen + 1.0 / 60 : frozen
                }
                method_setImplementation(m, imp_implementationWithBlock(block))
            }
        }
    }

    /// Which view controllers have appeared (viewDidAppear ran), for --frames.
    enum Appearance {
        static var installed = false
        static var seen = NSHashTable<UIViewController>.weakObjects()

        static func install() {
            guard !installed else { return }
            installed = true
            let sel = #selector(UIViewController.viewDidAppear(_:))
            guard let m = class_getInstanceMethod(UIViewController.self, sel) else { return }
            typealias F = @convention(c) (UIViewController, Selector, Bool) -> Void
            let original = unsafeBitCast(method_getImplementation(m), to: F.self)
            let block: @convention(block) (UIViewController, Bool) -> Void = { vc, animated in
                seen.add(vc)
                original(vc, sel, animated)
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }

        /// The fixture and the controllers it shows (a navigation stack's top) have appeared.
        static func appeared(_ host: UIViewController) -> Bool {
            var vc: UIViewController? = host
            while let c = vc {
                guard seen.contains(c) else { return false }
                vc = (c as? UINavigationController)?.topViewController ?? (c as? UITabBarController)?.selectedViewController
                if vc === c { break }
            }
            return true
        }
    }

    /// Whether the window's layers still move: a signature of every layer's
    /// presentation geometry and opacity, and whether a finite animation is
    /// still within its (fast-forwarded) duration. Repeating animations
    /// (spinners) are ambient: their layers are left out. An animation counts
    /// from when it's first seen, since in a window nothing renders, finished
    /// animations can stay attached.
    enum Motion {
        static var firstSeen: [String: Date] = [:]
        static var lastMoving: String?
        static func reset() { firstSeen = [:]; lastMoving = nil }

        static func sample(_ root: CALayer, speed: Double) -> ([Double], Bool) {
            var signature: [Double] = []
            var moving = false
            var budget = 6000
            let now = Date()
            func visit(_ layer: CALayer) {
                budget -= 1
                guard budget > 0, !layer.isHidden else { return }
                for key in layer.animationKeys() ?? [] {
                    guard let a = layer.animation(forKey: key) else { continue }
                    if a.repeatCount >= 1e6 || a.repeatDuration >= 1e6 || a.duration >= 1e6 { return }   // ambient: skip the subtree
                    let id = "\(ObjectIdentifier(layer).hashValue)|\(key)|\(a.beginTime)"
                    let seen = firstSeen[id] ?? now
                    firstSeen[id] = seen
                    let length = (a.duration * Double(max(1, a.repeatCount)) + max(0, a.beginTime - CACurrentMediaTime())) / speed
                    if now.timeIntervalSince(seen) < length + 0.02 {
                        moving = true
                        lastMoving = "\(type(of: (layer.delegate as AnyObject?) ?? layer)) \(key)"
                    }
                }
                let p = layer.presentation() ?? layer
                let f = p.frame, t = p.transform
                signature += [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height), Double(p.opacity),
                              Double(t.m11), Double(t.m12), Double(t.m21), Double(t.m22), Double(t.m41), Double(t.m42)]
                layer.sublayers?.forEach(visit)
            }
            visit(root)
            return (signature.map { ($0 * 10).rounded() / 10 }, moving)
        }
    }

    /// Runs `body`; returns the Objective-C exception it threw, if any (catch.m).
    static func catchingExceptions(_ body: @escaping () -> Void) -> String? {
        final class Body { let run: () -> Void; init(_ run: @escaping () -> Void) { self.run = run } }
        let box = Unmanaged.passRetained(Body(body))
        defer { box.release() }
        guard let thrown = loupe_catch({ Unmanaged<Body>.fromOpaque($0!).takeUnretainedValue().run() }, box.toOpaque()) else { return nil }
        defer { free(thrown) }
        return String(cString: thrown)
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10 : -1
    }
}
