// Fixtures for `loupe render`: each one builds a screen in a fixed example state.
// Written by `loupe init`. This file is yours; edit it freely.
//
// It is never part of your app's build. loupe compiles it on its own, with
// `@testable import <YourApp>` added at the top (so internal types work), into
// a dylib that the render host loads. Hot reload recompiles it together with
// the edited view files, so fixtures always render the latest code.
// Keep it to building screens: seed data, fixed dates, no network.
#if LOUPE_FIXTURES
import SwiftUI
import UIKit

@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    // SwiftUI views:
    // r.add("Settings") { SettingsView(model: .preview) }
    // r.add("Paywall.trialEnded") { PaywallView(state: .trialEnded).environmentObject(Store.preview) }
    //
    // UIKit view controllers (wrap in a UINavigationController for a navigation bar):
    // r.add("Profile") { UINavigationController(rootViewController: ProfileViewController(user: .sample)) }
    //
    // A plain UIView fills the canvas:
    // r.add("Badge") { BadgeView(count: 3) }
}
#endif
