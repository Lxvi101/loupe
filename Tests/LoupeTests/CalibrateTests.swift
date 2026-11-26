// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import XCTest
@testable import loupe

/// `loupe calibrate`'s regression metric: elements matched by role and label.
final class CalibrateTests: XCTestCase {
    func testTreesMatchByRoleAndLabelInOrder() {
        let sim: [[String: Any]] = [["role": "header", "label": "Settings", "frame": [16.0, 120, 133, 41]],
                                    ["role": "switch", "label": "Wi-Fi", "frame": [16.0, 208, 370, 52]],
                                    ["role": "text", "label": "Only on iOS", "frame": [0.0, 0, 10, 10]]]
        let mac: [[String: Any]] = [["role": "header", "label": "Settings", "frame": [16.0, 120, 133, 41]],
                                    ["role": "switch", "label": "Wi-Fi", "frame": [16.0, 208, 370, 58]],
                                    ["role": "button", "label": "Only on the Mac", "frame": [0.0, 0, 10, 10]]]
        var r = Calibrate.Result(fixture: "x")
        Calibrate.compareTrees(sim, mac, into: &r)
        XCTAssertEqual(r.matched, 2)
        XCTAssertEqual(r.unmatched, 2)
        XCTAssertEqual(r.frameDelta, 0.75, accuracy: 0.001)   // (0 + 6/4) / 2
    }
}
