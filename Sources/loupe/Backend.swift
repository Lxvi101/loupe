// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import Foundation

/// Where fixtures render. `mac`: the app's iOS device build as a hidden Mac
/// Catalyst process (fast, many side by side, no simulator runtime needed).
/// `sim`: the app's simulator build in loupe's one shared iOS Simulator
/// device, with iOS's own frameworks (iPhone-exact controls and text). Same
/// runtime, fixtures, reload, act, network and settle logic in both.
enum Backend: String {
    case mac, sim

    /// The backend of this command: `--backend`, then `backend` in .loupe.json,
    /// then LOUPE_BACKEND, then sim when an iOS simulator runtime is installed.
    nonisolated(unsafe) static var current: Backend = .mac

    static func resolve(flag: String?, config: Config?) throws -> Backend {
        let raw = flag ?? config?.backend ?? ProcessInfo.processInfo.environment["LOUPE_BACKEND"]
        if let raw {
            guard let b = Backend(rawValue: raw) else { throw LoupeError("unknown backend '\(raw)'; mac or sim") }
            return b
        }
        return Simulator.runtimeAvailable ? .sim : .mac
    }

    /// Build products, settings and snapshots are kept apart per backend.
    var suffix: String { self == .mac ? "" : "-sim" }
    var platform: String { self == .mac ? "iphoneos" : "iphonesimulator" }
    var destination: String { self == .mac ? "generic/platform=iOS" : "generic/platform=iOS Simulator" }
    /// The clang/swiftc target triple suffix.
    func target(_ version: String) -> String { "arm64-apple-ios\(version)" + (self == .sim ? "-simulator" : "") }
}
