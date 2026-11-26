// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation
import ObjectiveC
import CryptoKit

/// The host's network, by policy. A render host runs the app's real startup and
/// its screens' real loads, so by default nothing reaches the network: responses
/// come from files recorded earlier (Loupe/Network in the repo), and a request
/// with no recording fails at once and is reported in the render's issues.
///
/// Modes (`network` in .loupe.json, `--network` per command; the CLI sends the
/// mode with every render, so switching never relaunches the host):
/// - `replay` (default): serve recordings; a miss fails fast (`notConnectedToInternet`).
/// - `record`: go to the network and save every response (new or refreshed recordings).
/// - `allow`: go to the network, save nothing.
/// - `block`: fail everything (stubs and `allow` hosts aside), as simless did.
///
/// Every http(s) request through URL Loading goes through `LoupeURLProtocol`:
/// URLSession.shared (AsyncImage, `URLSession.shared.data(from:)`), sessions with
/// their own default or ephemeral configuration (Nuke, Kingfisher, Alamofire),
/// and NSURLConnection. WKWebView, Network.framework, WebSockets and non-Foundation
/// stacks (a Rust or C client) don't use URL Loading and aren't covered.
///
/// A recording is two files per request: `<dir>/<host>/<METHOD>-<path>-<hash>.json`
/// (human-readable metadata: request, redacted headers, response status and
/// headers) and the body next to it (`….body.json`, `.png`, `.jpg`, …). The hash
/// covers the method, the normalized URL (lowercased scheme and host, default
/// port dropped, query items sorted, no fragment) and the request body.
///
/// Config: LOUPE_NETWORK is JSON, `{"mode": "replay", "dir": "/abs/Loupe/Network",
/// "allow": ["api.example.com", "*.example.com"], "stub": {"https://x.com/config*": "/abs/config.json"}}`.
/// `allow` hosts always go to the network; stubs are always served.
enum NetworkGuard {
    static var allow: [String] = []
    static var stubs: [(pattern: String, file: String)] = []
    static var dir: String?
    private static let lock = NSLock()
    private static var _mode = "replay"
    private static var _events: [[String: Any]] = []

    static var mode: String {
        get { lock.lock(); defer { lock.unlock() }; return _mode }
        set { lock.lock(); _mode = newValue; lock.unlock() }
    }

    /// What happened since the last reset (a render's start): replayed, recorded,
    /// live, missed or blocked requests.
    static func note(_ kind: String, _ request: URLRequest, _ extra: [String: Any] = [:]) {
        var e: [String: Any] = ["kind": kind, "method": request.httpMethod ?? "GET", "url": request.url?.absoluteString ?? "?"]
        e.merge(extra) { $1 }
        lock.lock(); if _events.count < 200 { _events.append(e) }; lock.unlock()
    }

    static func events() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return _events }
    static func reset(mode newMode: String?) {
        lock.lock(); _events = []; if let newMode, ["replay", "record", "allow", "block"].contains(newMode) { _mode = newMode }; lock.unlock()
    }

    static func install(_ json: String) {
        if let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            allow = o["allow"] as? [String] ?? []
            stubs = ((o["stub"] as? [String: String]) ?? [:]).sorted { $0.key.count > $1.key.count }.map { ($0.key, $0.value) }
            dir = o["dir"] as? String
            if let m = o["mode"] as? String { _mode = m }
        }
        URLProtocol.registerClass(LoupeURLProtocol.self)
        // Sessions with their own configuration only use the protocols in it:
        // every new default or ephemeral configuration gets this one first.
        for name in ["defaultSessionConfiguration", "ephemeralSessionConfiguration"] {
            let sel = NSSelectorFromString(name)
            guard let cls = object_getClass(URLSessionConfiguration.self),
                  let method = class_getClassMethod(URLSessionConfiguration.self, sel) else { continue }
            typealias Make = @convention(c) (AnyClass, Selector) -> URLSessionConfiguration
            let original = unsafeBitCast(method_getImplementation(method), to: Make.self)
            if name == "ephemeralSessionConfiguration" { originalEphemeral = { original(URLSessionConfiguration.self, sel) } }
            let block: @convention(block) (AnyClass) -> URLSessionConfiguration = { me in
                let config = original(me, sel)
                config.protocolClasses = [LoupeURLProtocol.self] + (config.protocolClasses ?? []).filter { $0 != LoupeURLProtocol.self }
                return config
            }
            class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method))
        }
    }

    private static var originalEphemeral: (() -> URLSessionConfiguration)?

    /// The session that really goes to the network (record and allow modes):
    /// a configuration without loupe's protocol, so it doesn't loop.
    static let liveSession: URLSession = {
        let config = originalEphemeral?() ?? URLSessionConfiguration.ephemeral
        config.protocolClasses = (config.protocolClasses ?? []).filter { $0 != LoupeURLProtocol.self }
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func matches(_ pattern: String, _ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return fnmatch(pattern.lowercased(), host, 0) == 0 || fnmatch(pattern, url.absoluteString, 0) == 0
    }

    static func stub(for url: URL) -> String? { stubs.first { matches($0.pattern, url) }?.file }

    /// Whether a request is left alone (not http(s), or a host the project allows).
    static func passes(_ request: URLRequest) -> Bool {
        guard let url = request.url, let scheme = url.scheme?.lowercased() else { return true }
        if URLProtocol.property(forKey: LoupeURLProtocol.liveKey, in: request) != nil { return true }
        let m = mode
        if ["ws", "wss"].contains(scheme) {
            // A WebSocket can't be recorded: live in record and allow modes, blocked otherwise.
            return m == "record" || m == "allow"
        }
        guard ["http", "https"].contains(scheme) else { return true }
        if stub(for: url) != nil { return false }
        if allow.contains(where: { matches($0, url) }) { return true }
        let host = url.host?.lowercased() ?? ""
        // Loopback is a dev server: live, except where recordings are in use.
        if m == "block", host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".localhost") { return true }
        return false
    }

    // MARK: - Recordings

    static func normalized(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
        c.fragment = nil
        if let items = c.queryItems, !items.isEmpty {
            c.queryItems = items.sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        }
        if c.path.isEmpty { c.path = "/" }
        return c.string ?? url.absoluteString
    }

    static func body(of request: URLRequest) -> Data? {
        if let b = request.httpBody { return b }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buf = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if data.count > 8 << 20 { break }
        }
        return data
    }

    static func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// The recording's metadata file for a request (it may not exist).
    static func recordingPath(_ request: URLRequest, body: Data?) -> String? {
        guard let dir, let url = request.url else { return nil }
        let method = (request.httpMethod ?? "GET").uppercased()
        let bodyHash = body.map { hex(SHA256.hash(data: $0)) } ?? ""
        let hash = hex(SHA256.hash(data: Data("\(method) \(normalized(url)) \(bodyHash)".utf8)).prefix(6))
        let host = (url.host ?? "local").lowercased()
        var slug = url.path.split(separator: "/").joined(separator: "_")
            .map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." ? String($0) : "-" }.joined()
        if slug.isEmpty { slug = "root" }
        if slug.count > 60 { slug = String(slug.prefix(60)) }
        return "\(dir)/\(host)/\(method)-\(slug)-\(hash).json"
    }

    static let redacted: Set<String> = ["authorization", "cookie", "set-cookie", "proxy-authorization", "x-api-key"]

    static func redact(_ headers: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in headers { out[k] = redacted.contains(k.lowercased()) ? "<redacted>" : v }
        return out
    }

    static func bodyExtension(_ contentType: String?) -> String {
        let t = (contentType ?? "").lowercased()
        let known: [(String, String)] = [("json", "json"), ("image/png", "png"), ("image/jpeg", "jpg"), ("image/jpg", "jpg"),
                                        ("image/gif", "gif"), ("image/webp", "webp"), ("image/heic", "heic"), ("svg", "svg"),
                                        ("html", "html"), ("xml", "xml"), ("text/", "txt")]
        return known.first { t.contains($0.0) }?.1 ?? "bin"
    }

    static func load(_ path: String) -> (status: Int, headers: [String: String], data: Data)? {
        guard let d = FileManager.default.contents(atPath: path),
              let meta = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let response = meta["response"] as? [String: Any] else { return nil }
        let bodyFile = meta["body"] as? String
        let data = bodyFile.flatMap { FileManager.default.contents(atPath: "\((path as NSString).deletingLastPathComponent)/\($0)") } ?? Data()
        var headers = response["headers"] as? [String: String] ?? [:]
        headers["Content-Length"] = "\(data.count)"
        return (response["status"] as? Int ?? 200, headers, data)
    }

    static func save(_ path: String, request: URLRequest, body: Data?, response: HTTPURLResponse, data: Data) {
        var headers: [String: String] = [:]
        for (k, v) in response.allHeaderFields { if let k = k as? String, let v = v as? String { headers[k] = v } }
        // The body is stored decoded and whole.
        for drop in ["Content-Encoding", "Transfer-Encoding", "Content-Length"] {
            for k in headers.keys where k.caseInsensitiveCompare(drop) == .orderedSame { headers[k] = nil }
        }
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let bodyName = "\(base).body.\(bodyExtension(response.value(forHTTPHeaderField: "Content-Type")))"
        var meta: [String: Any] = [
            "request": ["method": request.httpMethod ?? "GET", "url": request.url?.absoluteString ?? "",
                        "headers": redact(request.allHTTPHeaderFields ?? [:])] as [String: Any],
            "response": ["status": response.statusCode, "headers": redact(headers)] as [String: Any],
            "body": bodyName, "recordedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        if let body, !body.isEmpty {
            var r = meta["request"] as! [String: Any]
            r["bodySHA256"] = hex(SHA256.hash(data: body))
            if let text = String(data: body, encoding: .utf8), body.count < 4096 { r["body"] = text }
            meta["request"] = r
        }
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: "\(folder)/\(bodyName)"))
        if let json = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            try? json.write(to: URL(fileURLWithPath: path))
        }
    }
}

final class LoupeURLProtocol: URLProtocol {
    static let liveKey = "dev.loupe.live"
    private var liveTask: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool { !NetworkGuard.passes(request) }

    override class func canInit(with task: URLSessionTask) -> Bool {
        guard let request = task.currentRequest ?? task.originalRequest else { return false }
        return !NetworkGuard.passes(request)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func serve(_ url: URL, status: Int, headers: [String: String], data: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail(_ url: URL, _ message: String) {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorFailingURLErrorKey: url, NSLocalizedDescriptionKey: message,
        ]))
    }

    override func startLoading() {
        guard let url = request.url else { return }
        if let file = NetworkGuard.stub(for: url), let data = FileManager.default.contents(atPath: file) {
            let type = ["json": "application/json", "html": "text/html", "txt": "text/plain", "png": "image/png",
                        "jpg": "image/jpeg", "jpeg": "image/jpeg", "svg": "image/svg+xml"][(file as NSString).pathExtension.lowercased()]
            NetworkGuard.note("stubbed", request)
            return serve(url, status: 200, headers: ["Content-Type": type ?? "application/octet-stream"], data: data)
        }
        let mode = NetworkGuard.mode
        if mode == "block" || ["ws", "wss"].contains(url.scheme?.lowercased() ?? "") {
            FileHandle.standardError.write(Data("loupe-network: blocked \(request.httpMethod ?? "GET") \(url.absoluteString)\n".utf8))
            NetworkGuard.note("blocked", request)
            return fail(url, "loupe blocks the network in this host (network: block); allow this host in .loupe.json \"network.allow\"")
        }
        let body = NetworkGuard.body(of: request)
        let path = NetworkGuard.recordingPath(request, body: body)
        if mode == "replay", let path, let r = NetworkGuard.load(path) {
            NetworkGuard.note("replayed", request, ["file": path])
            return serve(url, status: r.status, headers: r.headers, data: r.data)
        }
        guard mode == "record" || mode == "allow" else {
            NetworkGuard.note("missed", request)
            return fail(url, "loupe: no recording of \(request.httpMethod ?? "GET") \(url.absoluteString); run with --network record")
        }
        var live = request
        if let body { live.httpBody = body; live.httpBodyStream = nil }
        let mutable = (live as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: Self.liveKey, in: mutable)
        let original = request
        liveTask = NetworkGuard.liveSession.dataTask(with: mutable as URLRequest) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                NetworkGuard.note("failed", original, ["error": error.localizedDescription])
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let http = response as? HTTPURLResponse
            if mode == "record", let http, let path {
                NetworkGuard.save(path, request: original, body: body, response: http, data: data ?? Data())
                NetworkGuard.note("recorded", original, ["file": path, "status": http.statusCode])
            } else {
                NetworkGuard.note("live", original, ["status": http?.statusCode ?? 0])
            }
            if let response { self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
            if let data { self.client?.urlProtocol(self, didLoad: data) }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        liveTask?.resume()
    }

    override func stopLoading() { liveTask?.cancel() }
}
