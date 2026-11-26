// Fixtures for `loupe render`: each one builds a screen in a fixed example state.
// Compiled by loupe into its own dylib (`@testable import LoupeDemo`); not part of the app.
#if LOUPE_FIXTURES
import SwiftUI
import UIKit

@MainActor
func loupeFixtures(_ r: LoupeRegistry) {
    r.add("Welcome") { WelcomeView() }
    r.add("Feed") { FeedView(items: DemoData.feed) }
    r.add("Article") { ArticleView(article: DemoData.article) }
    r.add("Settings") { SettingsView() }
    r.add("Login") { LoginView() }
    r.add("Login.error") { LoginView(showError: true) }
    r.add("Profile") { ProfileView(profile: DemoData.profile) }
    r.add("Tabs") { TabsView() }
    // UIKit view controllers, as they are:
    // Animates in on appear (settle: finish renders the end state; --frames shows the motion).
    r.add("Motion") { MotionView() }
    r.add("Toast") { ToastViewController() }
    // Loads JSON and an image over the network (replayed from Loupe/Network).
    r.add("RemoteFeed") { NavigationStack { RemoteFeedView(baseURL: URL(string: "http://127.0.0.1:8765/api")!) } }
    // A bare UIKit switch: its frame shows which platform's control renders (iOS 51×31 pt).
    r.add("Switch") { SwitchSample() }
    r.add("Order") { UINavigationController(rootViewController: OrderViewController(item: .init(name: "Espresso beans", price: 12.5), quantity: 2)) }
}

final class SwitchSample: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let toggle = UISwitch()
        toggle.isOn = true
        toggle.accessibilityLabel = "Wi-Fi"
        toggle.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toggle)
        NSLayoutConstraint.activate([toggle.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                     toggle.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
}
#endif
