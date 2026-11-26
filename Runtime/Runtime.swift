// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

// LoupeRuntime: loaded into every loupe host with DYLD_INSERT_LIBRARIES.
// It needs nothing from the app: no source edits, no hook. It
// - serves renders (RenderHost.swift) on the slot's Unix domain socket, once
//   the app has finished launching, for SwiftUI and UIKit apps alike;
// - keeps the app headless and gives it what the sandbox would (Native.swift,
//   native.c, Headless.swift), with Dynamic Type that scales (interpose.c);
// - blocks the network and permission prompts (Network.swift, Permissions.swift);
// - drives the UI for `loupe act` (UIAutomation.swift, touch.m).
//
// Protocol: newline-delimited JSON on $LOUPE_SOCKET (mode 0600).

import Foundation
import Darwin
import UIKit

let runtimeVersion = 1

@_silgen_name("loupe_install_crash_handler") func loupe_install_crash_handler()
@_silgen_name("loupe_dynamic_type_set") func loupe_dynamic_type_set(_ on: Int32)
@_silgen_name("loupe_dynamic_type_enabled") func loupe_dynamic_type_enabled() -> Int32
@_silgen_name("loupe_clock_set") func loupe_clock_set(_ t: Double)
@_silgen_name("loupe_clock_release") func loupe_clock_release()
@_silgen_name("loupe_clock_real") func loupe_clock_real() -> Double
@_silgen_name("loupe_clock_frozen") func loupe_clock_frozen() -> Double
@_silgen_name("loupe_touch") func loupe_touch(_ window: UIWindow, _ point: CGPoint, _ phase: Int32) -> Bool
@_silgen_name("loupe_touch_error") func loupe_touch_error() -> UnsafePointer<CChar>?
@_silgen_name("loupe_touch_set_swipe") func loupe_touch_set_swipe(_ swipe: Bool)
@_silgen_name("loupe_catch") func loupe_catch(_ body: @convention(c) (UnsafeMutableRawPointer?) -> Void, _ context: UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

func runtimeLog(_ s: String) {
    FileHandle.standardError.write(Data(("loupe-runtime: " + s + "\n").utf8))
}

@_cdecl("loupe_runtime_start")
public func loupeRuntimeStart() {
    let env = ProcessInfo.processInfo.environment
    // A host on a shared machine: its own sandbox first, before any of the app's code.
    if env["LOUPE_NATIVE"] == "1", env["LOUPE_ISOLATE_SLOT"] != nil { Isolation.apply(env: env) }
    // Unsandboxed, its home redirected into the slot: before anything reads its data.
    if env["LOUPE_NATIVE"] == "1" { NativeHost.install() }
    raiseOpenFileLimit()
    // No network unless allowed, before the app's startup makes calls.
    if let network = env["LOUPE_NETWORK"] { NetworkGuard.install(network) }
    // No macOS permission or review dialogs from a host (LOUPE_PERMISSIONS=ask lets them through).
    if env["LOUPE_PERMISSIONS"] != "ask" { Permissions.install() }
    if let slot = env["LOUPE_SLOT_ID"], let original = env["LOUPE_ORIGINAL_BUNDLE_ID"] {
        BundleIDs.restore(slot: slot, original: original)
    }
    AppGroups.redirect()
    TabSidebar.install()
    if let model = env["LOUPE_DEVICE_MODEL"], !model.isEmpty { DeviceModel.apply(model) }
    Idiom.install(windows: true)
    // The Mac backend's iOS style pack: iOS's system colours (Styles/ios-<version>.json).
    if env["LOUPE_IOS_STYLE_ON"] == "1", ProcessInfo.processInfo.isiOSAppOnMac {
        IOSStyle.active = true
        IOSStyle.parts = Set((env["LOUPE_IOS_STYLE_PARTS"] ?? "").split(separator: ",").map(String.init))
        if let style = env["LOUPE_IOS_STYLE"], !style.isEmpty { IOSStyle.install(style) }
    }
    guard let socket = env["LOUPE_SOCKET"], !socket.isEmpty else { return }
    // No window may reach the screen: window ordering is a no-op as soon as
    // AppKit loads, and windows are hidden whenever one appears.
    Headless.install()
    // A host is a hidden background app, which macOS naps: timers slow
    // down and work drops to background priority.
    appNapOff = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "loupe host")
    // Names the crash's frames in the host's log, for when macOS writes no crash report.
    loupe_install_crash_handler()
    RenderHost.install(socket: socket)
}

private var appNapOff: NSObjectProtocol?

/// An app started with `open` may keep 256 files open, and a test run with
/// hundreds of tests in parallel (each with its own store) needs more.
func raiseOpenFileLimit() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    let wanted = min(limit.rlim_max, rlim_t(OPEN_MAX), 10_240)
    if limit.rlim_cur < wanted {
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}

// MARK: - Bundle ids

/// The slot renames the app, its extensions and the watch app under its own
/// id. Code that reads their ids gets the original ones back: from
/// `bundleIdentifier`, and in Info.plist values (a watch app's companion id).
/// The app's own bundle keeps the slot's id (its preferences domain).
enum BundleIDs {
    static var slot = ""
    static var original = ""
    /// Whether the app's own bundle reports its original id too.
    static var includeMain = false

    /// The original id for one of the slot's ids, or nil for any other id.
    static func originalID(_ id: String) -> String? {
        if id == slot { return includeMain ? original : nil }
        guard id.hasPrefix(slot + ".") else { return nil }
        return original + id.dropFirst(slot.count)
    }

    /// The slot's id for an original one.
    static func slotID(_ id: String) -> String? {
        if id == original { return includeMain ? slot : nil }
        guard id.hasPrefix(original + ".") else { return nil }
        return slot + id.dropFirst(original.count)
    }

    static func restore(slot: String, original: String) {
        self.slot = slot
        self.original = original
        // bundleIdentifier
        let sel = NSSelectorFromString("bundleIdentifier")
        if let m = class_getInstanceMethod(Bundle.self, sel) {
            typealias Getter = @convention(c) (AnyObject, Selector) -> NSString?
            let call = unsafeBitCast(method_getImplementation(m), to: Getter.self)
            let block: @convention(block) (AnyObject) -> NSString? = { bundle in
                guard let id = call(bundle, sel) as String? else { return nil }
                return (originalID(id) ?? id) as NSString
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        // Bundle(identifier:) with an id the app now reports (asset catalogs look bundles up that way).
        let find = NSSelectorFromString("bundleWithIdentifier:")
        if let m = class_getClassMethod(Bundle.self, find) {
            typealias Find = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
            let call = unsafeBitCast(method_getImplementation(m), to: Find.self)
            let block: @convention(block) (AnyObject, NSString) -> AnyObject? = { cls, id in
                call(cls, find, id) ?? slotID(id as String).flatMap { call(cls, find, $0 as NSString) }
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        // Info.plist values: the plists were rewritten with the slot's ids.
        let info = NSSelectorFromString("infoDictionary")
        if let m = class_getInstanceMethod(Bundle.self, info) {
            typealias Info = @convention(c) (AnyObject, Selector) -> NSDictionary?
            let call = unsafeBitCast(method_getImplementation(m), to: Info.self)
            // Foundation writes into the dictionary it gets back (since macOS 27,
            // `_NSBundleGetPrincipalClassFromInfoDict` caches the principal class in
            // it, which Metal reaches when the first window opens), so this hands back
            // the bundle's own dictionary when no id changes, and a mutable copy when
            // one does. An immutable copy crashed every host at launch.
            let block: @convention(block) (AnyObject) -> NSDictionary? = { bundle in
                guard let d = call(bundle, info) else { return nil }
                var changes: [(key: Any, id: String)] = []
                for (k, v) in d { if let s = v as? String, let o = originalID(s) { changes.append((k, o)) } }
                guard !changes.isEmpty else { return d }
                let out = NSMutableDictionary(dictionary: d)
                for change in changes { out[change.key] = change.id }
                return out
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        let object = NSSelectorFromString("objectForInfoDictionaryKey:")
        if let m = class_getInstanceMethod(Bundle.self, object) {
            typealias Object = @convention(c) (AnyObject, Selector, NSString) -> AnyObject?
            let call = unsafeBitCast(method_getImplementation(m), to: Object.self)
            let block: @convention(block) (AnyObject, NSString) -> AnyObject? = { bundle, key in
                let v = call(bundle, object, key)
                if let s = v as? String, let o = originalID(s) { return o as NSString }
                return v
            }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
    }
}

// MARK: - Server

/// One thread per connection; work that touches UIKit hops to the main thread.
/// The socket is the slot's own (`LOUPE_SOCKET`): created mode 0600 in a
/// folder only the user can open, so only the user's processes can connect.
enum Server {
    static func start(socket path: String) {
        guard var fd = listenSocket(path) else { runtimeLog("can't listen on \(path)"); return }
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c >= 0 { let conn = highNumbered(c); Thread.detachNewThread { Connection(fd: conn).serve() }; continue }
                if errno == EINTR { continue }
                runtimeLog("listener on \(path) lost (\(String(cString: strerror(errno)))); listening again")
                // An app launched directly closes, while it starts, descriptors it
                // didn't open, this listener's among them: listen again. Its
                // number may be another file's by now, so it's closed only while
                // it's still a listening socket.
                if isListener(fd) { close(fd) }
                var again: Int32?
                for _ in 0..<100 {
                    again = listenSocket(path)
                    if again != nil { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                guard let again else { runtimeLog("can't listen on \(path)"); return }
                fd = again
            }
        }
    }

    private static func listenSocket(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        unlink(path)
        // Created with no permissions for group and others, then set to 0600.
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else { close(fd); return nil }
        return highNumbered(fd)
    }

    /// Moves a descriptor to a number above the ones that get reused. While an
    /// app started directly launches, something closes a descriptor number a
    /// second time after it was given out again: a socket that got that number
    /// died with EBADF. Numbers this high are never handed out by then.
    static func highNumbered(_ fd: Int32) -> Int32 {
        let high = fcntl(fd, F_DUPFD_CLOEXEC, 1000)
        guard high >= 0 else { return fd }
        close(fd)
        return high
    }

    /// Whether `fd` is a listening socket.
    private static func isListener(_ fd: Int32) -> Bool {
        var accepting: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &len) == 0 && accepting != 0
    }
}

final class Connection {
    let fd: Int32
    private let lock = NSLock()
    init(fd: Int32) {
        self.fd = fd
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    }

    /// JSONSerialization throws (an Objective-C exception, fatal) on NaN and
    /// infinity, which odd layouts do produce in frames.
    static func finite(_ value: Any) -> Any {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return n
        case let d as Double: return d.isFinite ? d : 0
        case let f as CGFloat: return f.isFinite ? Double(f) : 0
        case let a as [Any]: return a.map(finite)
        case let o as [String: Any]: return o.mapValues(finite)
        default: return value
        }
    }

    /// Writes one JSON line; safe from any thread.
    func send(_ object: [String: Any]) {
        var data = (try? JSONSerialization.data(withJSONObject: Self.finite(object)))
            ?? (try? JSONSerialization.data(withJSONObject: ["ok": false, "error": "the host couldn't encode its reply"]))!
        data.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    func serve() {
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            pending.append(contentsOf: buf[0..<n])
            while let nl = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<nl]
                pending.removeSubrange(pending.startIndex...nl)
                guard let req = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let cmd = req["cmd"] as? String else {
                    send(["ok": false, "error": "bad request"]); continue
                }
                handle(cmd, req)
            }
        }
        close(fd)
    }

    /// One request at a time per connection: the next line is read once this
    /// one is answered, so replies come back in order.
    private func handle(_ cmd: String, _ req: [String: Any]) {
        let done = DispatchSemaphore(value: 0)
        let reply: ([String: Any]) -> Void = { [self] answer in send(answer); done.signal() }
        if RenderHost.commands.contains(cmd) {
            RenderHost.handle(cmd, req, reply: reply)
        } else if UIAutomation.handles(cmd) {
            DispatchQueue.main.async { RenderHost.lastRequest = Date() }
            if let rid = req["rid"] as? String, Replies.answer(rid, on: self) { return }
            UIAutomation.handle(cmd, req, reply: reply)
        } else {
            return send(["ok": false, "error": "unknown cmd \(cmd)"])
        }
        done.wait()
    }
}

// MARK: - Tab sidebar

/// A tab view that adapts to a sidebar (`.sidebarAdaptable`) starts with the
/// sidebar open on the Mac, as in Mac Catalyst. iPadOS starts it closed, with
/// the floating tab bar, and opens it on request: so do the hosts.
enum TabSidebar {
    private static var started = Set<ObjectIdentifier>()

    static func install() {
        guard let cls = NSClassFromString("UITabBarController") else { return }
        let sel = NSSelectorFromString("viewWillAppear:")
        guard let m = class_getInstanceMethod(cls, sel) else { return }
        typealias F = @convention(c) (AnyObject, Selector, Bool) -> Void
        let original = unsafeBitCast(method_getImplementation(m), to: F.self)
        let block: @convention(block) (AnyObject, Bool) -> Void = { controller, animated in
            if started.insert(ObjectIdentifier(controller)).inserted, controller.responds(to: NSSelectorFromString("sidebar")),
               let sidebar = controller.value(forKey: "sidebar") as? NSObject, sidebar.responds(to: NSSelectorFromString("setHidden:")) {
                sidebar.setValue(true, forKey: "hidden")
            }
            original(controller, sel, animated)
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
    }
}
