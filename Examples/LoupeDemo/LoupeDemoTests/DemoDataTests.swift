// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import Testing
@testable import LoupeDemo

struct DemoDataTests {
    @Test func feedIsDeterministic() {
        #expect(DemoData.feed.count == 24)
        #expect(DemoData.feed.first?.title == "Update 1: weekly summary")
    }

    @Test func profileHasThreeStats() {
        #expect(DemoData.profile.stats.map(\.label) == ["Posts", "Following", "Followers"])
    }
}
