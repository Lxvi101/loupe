// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import SwiftUI
import UIKit

/// Content that animates in on appear (a spring and a fade, started with
/// `withAnimation` in `onAppear`). loupe's default `settle: finish` renders the
/// end state; `--frames 0,100,200,400` shows the motion.
struct MotionView: View {
    @State private var shown = false

    var body: some View {
        VStack(spacing: 24) {
            RoundedRectangle(cornerRadius: 28)
                .fill(.blue.gradient)
                .frame(width: 200, height: 200)
                .scaleEffect(shown ? 1 : 0.4)
                .opacity(shown ? 1 : 0)
                .accessibilityLabel("Card")
            Text("Welcome back")
                .font(.title.bold())
                .opacity(shown ? 1 : 0)
                .offset(y: shown ? 0 : 40)
        }
        .onAppear {
            withAnimation(.spring(duration: 0.8, bounce: 0.3)) { shown = true }
        }
    }
}

/// A UIKit screen that springs its banner in from viewDidAppear
/// (`UIView.animate` with spring damping). `--frames` shows the overshoot.
final class ToastViewController: UIViewController {
    private let banner = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        banner.text = "Saved to your plan"
        banner.textAlignment = .center
        banner.backgroundColor = .systemGreen
        banner.textColor = .white
        banner.layer.cornerRadius = 12
        banner.layer.masksToBounds = true
        banner.alpha = 0
        banner.transform = CGAffineTransform(translationX: 0, y: 60)
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            banner.widthAnchor.constraint(equalToConstant: 260),
            banner.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A bouncy spring: the banner overshoots its resting place, then settles.
        UIView.animate(withDuration: 0.8, delay: 0, usingSpringWithDamping: 0.45, initialSpringVelocity: 0.5) {
            self.banner.alpha = 1
            self.banner.transform = .identity
        }
    }
}
