// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors
import PackageDescription

let package = Package(
    name: "loupe",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "loupe", targets: ["loupe"]),
    ],
    targets: [
        .executableTarget(
            name: "loupe",
            path: "Sources/loupe",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoupeTests",
            dependencies: ["loupe"],
            path: "Tests/LoupeTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
