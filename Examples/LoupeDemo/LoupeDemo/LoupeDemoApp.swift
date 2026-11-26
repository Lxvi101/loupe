// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.
// Modifications Copyright 2026 loupe contributors

import SwiftUI

@main
struct LoupeDemoApp: App {
    init() {
        RemoteConfig.fetch()
    }

    var body: some Scene {
        WindowGroup {
            // UI tests open one of the behaviour labs directly.
            if let lab = UserDefaults.standard.string(forKey: "LoupeDemoLab") {
                BehaviorLab(name: lab)
            } else {
                RootView()
            }
        }
    }
}

/// The app's real navigation. loupe renders the screens directly through
/// fixtures (Loupe/Fixtures.swift), so it never needs to navigate here.
struct RootView: View {
    var body: some View {
        TabView {
            FeedView(items: DemoData.feed).tabItem { Label("Feed", systemImage: "list.bullet") }
            ArticleView(article: DemoData.article).tabItem { Label("Article", systemImage: "doc.text") }
            ProfileView(profile: DemoData.profile).tabItem { Label("Profile", systemImage: "person.crop.circle") }
            SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }
        }
    }
}
