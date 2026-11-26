// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Foundation

/// Newline-delimited JSON over the host's Unix domain socket. The socket is
/// created by LoupeRuntime inside the host, mode 0600 in a 0700 folder: only
/// this user's processes can connect, and there's no port to collide on.
final class LineClient {
    let fd: Int32

    init(unixPath: String, timeout: Double = 15) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LoupeError("socket failed") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(unixPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw LoupeError("socket path too long: \(unixPath)") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { close(fd); throw LoupeError("host not reachable at \(unixPath)") }
        setTimeout(timeout)
    }

    deinit { close(fd) }

    func setTimeout(_ seconds: Double) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    var pending = Data()

    func call(_ request: [String: Any]) throws -> [String: Any] {
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(0x0A)
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                guard n > 0 else { throw LoupeError("write failed") }
                off += n
            }
        }
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        // Replies with PNGs run to megabytes: look for the newline only in what
        // arrived since the last look (a whole-buffer scan per read was quadratic).
        var scanned = 0
        while true {
            let nl: Int? = pending.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int? in
                guard let base = raw.baseAddress, scanned < raw.count,
                      let hit = memchr(base + scanned, 0x0A, raw.count - scanned) else { return nil }
                return base.distance(to: UnsafeRawPointer(hit))
            }
            if let nl {
                let line = pending.prefix(nl)
                pending = Data(pending.dropFirst(nl + 1))
                guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw LoupeError("bad response")
                }
                return obj
            }
            scanned = pending.count
            let n = read(fd, &buf, buf.count)
            guard n > 0 else { throw LoupeError(n == 0 ? "connection closed" : "timed out waiting for response") }
            pending.append(contentsOf: buf[0..<n])
        }
    }
}

extension LineClient {
    enum Next { case line([String: Any]), timeout, closed }

    /// Writes one request without waiting for a reply.
    func send(_ request: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: request)
        data.append(0x0A)
        try data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                guard n > 0 else { throw LoupeError("write failed") }
                off += n
            }
        }
    }

    /// The next line of a streamed reply; `.timeout` after the socket's receive
    /// timeout passes with nothing to read, `.closed` when the host is gone.
    func next() -> Next {
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            if let nl = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<nl]
                pending.removeSubrange(pending.startIndex...nl)
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { return .line(obj) }
                continue
            }
            let n = read(fd, &buf, buf.count)
            if n > 0 { pending.append(contentsOf: buf[0..<n]); continue }
            if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return .timeout }
            return .closed
        }
    }
}

extension SlotRecord {
    func client(timeout: Double = 15) throws -> LineClient { try LineClient(unixPath: socket, timeout: timeout) }

    /// stats from the host, or nil when it isn't running.
    func stats() -> [String: Any]? {
        guard let c = try? LineClient(unixPath: socket, timeout: 3), let r = try? c.call(["cmd": "stats"]),
              r["ok"] as? Bool == true else { return nil }
        return r
    }
}
