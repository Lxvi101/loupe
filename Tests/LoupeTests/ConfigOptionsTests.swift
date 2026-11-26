// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import XCTest
@testable import loupe

/// .loupe.json's network, settle and locale settings, device scales, and how
/// network events and animation notes reach the render's issues.
final class ConfigOptionsTests: XCTestCase {
    func decode(_ json: String) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(json.utf8))
    }
    let base = #""scheme": "App", "appTarget": "App", "sourceDirs": ["App"], "device": "iphone""#

    func testNetworkIsAModeOrAnObject() throws {
        XCTAssertEqual(try decode("{\(base), \"network\": \"record\"}").network?.mode, "record")
        let object = try decode("{\(base), \"network\": {\"mode\": \"allow\", \"allow\": [\"api.x.com\"]}}").network
        XCTAssertEqual(object?.mode, "allow")
        XCTAssertEqual(object?.allow, ["api.x.com"])
        let ws = Workspace(root: "/tmp/r", config: try decode("{\(base), \"network\": {\"block\": false}}"))
        XCTAssertEqual(try ws.networkMode(nil), "allow")
        XCTAssertEqual(try ws.networkMode("block"), "block")
        XCTAssertThrowsError(try ws.networkMode("sometimes"))
        XCTAssertEqual(Workspace(root: "/tmp/r", config: try decode("{\(base)}")).networkDir, "/tmp/r/Loupe/Network")
    }

    func testSettleIsFinishOffOrMilliseconds() throws {
        XCTAssertEqual(try decode("{\(base), \"settle\": \"finish\"}").settle?.finish, true)
        XCTAssertEqual(try decode("{\(base), \"settle\": \"off\"}").settle?.finish, false)
        let ms = try decode("{\(base), \"settle\": 300}").settle
        XCTAssertEqual(ms?.finish, true)
        XCTAssertEqual(ms?.ms, 300)
        XCTAssertNil(Config.Settle.parse("soon"))
    }

    func testLocaleComesFromFlagThenConfig() throws {
        let ws = Workspace(root: "/tmp/r", config: try decode("{\(base), \"locale\": \"de\"}"))
        XCTAssertEqual(ws.locale(nil), "de")
        XCTAssertEqual(ws.locale("fr"), "fr")
    }

    func testCanvasesCarryTheDevicesScale() throws {
        XCTAssertEqual(try Render.canvas("iphone").scale, 3)
        XCTAssertEqual(try Render.canvas("iphone-max").scale, 3)
        XCTAssertEqual(try Render.canvas("iphone-small").scale, 2)
        XCTAssertEqual(try Render.canvas("ipad", landscape: true).scale, 2)
        let r = Render.request(fixture: "A", dark: false, canvas: try Render.canvas("iphone"), image: true)
        XCTAssertEqual(r["scale"] as? Double, 3)
    }

    func testNetworkMissesAndAnimationNotesAreIssues() throws {
        var options = Render.Options(dark: false, device: "iphone", json: false)
        options.network = "replay"
        let r: [String: Any] = ["ok": true, "nodes": [] as [[String: Any]], "renderMs": 1.0,
                                "network": [["kind": "missed", "method": "GET", "url": "https://api.x.com/items"],
                                            ["kind": "missed", "method": "GET", "url": "https://api.x.com/items"],
                                            ["kind": "replayed", "method": "GET", "url": "https://api.x.com/me"]],
                                "settleNotes": ["still animating after 1.5 s"]]
        let (text, issues) = try Render.format(r, fixture: "Feed", options: options, canvas: Render.canvas("iphone"))
        XCTAssertEqual(issues, 2)
        XCTAssertTrue(text.contains("network: GET https://api.x.com/items not recorded; run with --network record"))
        XCTAssertTrue(text.contains("network (replay): replayed 1"))
        XCTAssertTrue(text.contains("still animating after 1.5 s"))
    }
}
