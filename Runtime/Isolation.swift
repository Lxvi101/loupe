// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

// Isolation for native hosts on shared machines (LOUPE_ISOLATE=1, or
// "isolate": true in .loupe.json). A native host runs outside the app
// sandbox, so the app's code could read and write anything its user can: on
// a build machine serving many projects as one user, other projects' files.
// Before the app's own code runs, the runtime puts the process in a sandbox
// of its own (the mechanism behind sandbox-exec, no entitlement needed):
// - it writes only into its slot (home, tmp) and the system's temporary folders;
// - in the user's home folder it reads only its slot, its worktree, its build
//   folder, and loupe's runtime;
// - it can't connect to other loupe hosts' sockets on this machine.
// Everything else (frameworks, Xcode, the network) works as before.

import Foundation

@_silgen_name("loupe_sandbox_apply")
private func loupe_sandbox_apply(_ profile: UnsafePointer<CChar>, _ error: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

enum Isolation {
    static func apply(env: [String: String]) {
        guard let slot = env["LOUPE_ISOLATE_SLOT"], let home = env["LOUPE_ISOLATE_USER_HOME"] else { return }
        let readable = (env["LOUPE_ISOLATE_READ"] ?? "").split(separator: "\n").map(String.init)
        let sockets = env["LOUPE_ISOLATE_SOCKETS"] ?? "/nonexistent"
        let own = env["LOUPE_SOCKET"] ?? "/nonexistent"
        func regex(_ dir: String) -> String {
            let escaped = dir.map { "\\^$.|?*+()[]{}".contains($0) ? "\\\($0)" : String($0) }.joined()
            return "#\"^" + escaped + "/\""
        }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let profile = """
            (version 1)
            (allow default)
            (deny file-write* (subpath \(q(home))) (subpath "/private/tmp") (subpath "/Volumes"))
            (allow file-write* (subpath \(q(slot))))
            (deny file-read* (subpath \(q(home))))
            (allow file-read* (literal \(q(home))) (subpath \(q(slot))) \(readable.map { "(subpath \(q($0)))" }.joined(separator: " ")))
            (allow file-write* (literal \(q(own))) (literal \(q(sockets))))
            (allow file-read* (literal \(q(sockets))) (literal \(q(own))))
            (deny network-outbound (remote unix-socket (path-regex \(regex(sockets)))))
            """
        if env["LOUPE_ISOLATE_DEBUG"] == "1" { runtimeLog("isolation profile:\n" + profile) }
        var error: UnsafeMutablePointer<CChar>?
        let rc = loupe_sandbox_apply(profile, &error)
        if rc != 0 {
            runtimeLog("isolation failed: \(error.map { String(cString: $0) } ?? "?")")
            exit(70)   // never run unisolated when isolation was asked for
        }
    }
}
