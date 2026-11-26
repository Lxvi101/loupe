// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

// Calibration probes: screens built into the runtime, so `loupe calibrate`
// can compare the Mac backend with the simulator for any app. They use only
// system components (no app code): colours, text styles, a UIKit grouped
// table, a SwiftUI Form and List, and controls. Rendered by name
// (`loupe render loupe.probe.form`); `render all` leaves them out.

import SwiftUI
import UIKit

enum Probes {
    static let names = ["loupe.probe.colors", "loupe.probe.text", "loupe.probe.table", "loupe.probe.form",
                        "loupe.probe.list", "loupe.probe.controls"]

    static func make(_ name: String) -> UIViewController? {
        switch name {
        case "loupe.probe.colors": return ColorsProbe()
        case "loupe.probe.text": return TextProbe()
        case "loupe.probe.table": return UINavigationController(rootViewController: TableProbe(style: .insetGrouped))
        case "loupe.probe.form": return UIHostingController(rootView: NavigationStack { FormProbe() })
        case "loupe.probe.list": return UIHostingController(rootView: NavigationStack { ListProbe() })
        case "loupe.probe.controls": return ControlsProbe()
        default: return nil
        }
    }

    // MARK: - System colours

    /// The UIColor class properties loupe resolves in the simulator and
    /// returns on the Mac (Styles/ios-<version>.json).
    static let colorNames = [
        "systemRed", "systemOrange", "systemYellow", "systemGreen", "systemMint", "systemTeal", "systemCyan",
        "systemBlue", "systemIndigo", "systemPurple", "systemPink", "systemBrown",
        "systemGray", "systemGray2", "systemGray3", "systemGray4", "systemGray5", "systemGray6",
        "label", "secondaryLabel", "tertiaryLabel", "quaternaryLabel",
        "systemFill", "secondarySystemFill", "tertiarySystemFill", "quaternarySystemFill",
        "placeholderText", "link", "separator", "opaqueSeparator", "tintColor",
        "systemBackground", "secondarySystemBackground", "tertiarySystemBackground",
        "systemGroupedBackground", "secondarySystemGroupedBackground", "tertiarySystemGroupedBackground",
        "lightText", "darkText",
    ]

    /// Every colour above resolved for light/dark × base/elevated × normal/high
    /// contrast: name -> trait key ("light-base-normal") -> [r, g, b, a] (sRGB).
    /// The Objective-C class property behind a Swift name: systemRed -> systemRedColor.
    static func selector(_ name: String) -> Selector { NSSelectorFromString(name.hasSuffix("Color") ? name : name + "Color") }

    static func resolveColors() -> [String: [String: [Double]]] {
        var out: [String: [String: [Double]]] = [:]
        for name in colorNames {
            let sel = selector(name)
            guard UIColor.responds(to: sel), let color = UIColor.perform(sel)?.takeUnretainedValue() as? UIColor else { continue }
            var byTraits: [String: [Double]] = [:]
            for style in [UIUserInterfaceStyle.light, .dark] {
                for level in [UIUserInterfaceLevel.base, .elevated] {
                    for contrast in [UIAccessibilityContrast.normal, .high] {
                        let traits = UITraitCollection { t in
                            t.userInterfaceStyle = style
                            t.userInterfaceLevel = level
                            t.accessibilityContrast = contrast
                            t.userInterfaceIdiom = .phone
                        }
                        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                        let resolved = color.resolvedColor(with: traits)
                        let srgb = resolved.cgColor.converted(to: CGColorSpace(name: CGColorSpace.extendedSRGB)!, intent: .defaultIntent, options: nil)
                        if let c = srgb?.components, c.count >= 4 { (r, g, b, a) = (c[0], c[1], c[2], c[3]) }
                        else { resolved.getRed(&r, green: &g, blue: &b, alpha: &a) }
                        byTraits[traitKey(style, level, contrast)] = [r, g, b, a].map { (Double($0) * 10000).rounded() / 10000 }
                    }
                }
            }
            out[name] = byTraits
        }
        return out
    }

    static func traitKey(_ s: UIUserInterfaceStyle, _ l: UIUserInterfaceLevel, _ c: UIAccessibilityContrast) -> String {
        "\(s == .dark ? "dark" : "light")-\(l == .elevated ? "elevated" : "base")-\(c == .high ? "high" : "normal")"
    }

    // MARK: - Probe screens

    final class ColorsProbe: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            let names = colorNames.filter { $0 != "lightText" && $0 != "darkText" }
            let stack = UIStackView()
            stack.axis = .vertical
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false
            var row: UIStackView?
            for (i, name) in names.enumerated() {
                if i % 4 == 0 {
                    row = UIStackView()
                    row!.distribution = .fillEqually
                    row!.spacing = 2
                    stack.addArrangedSubview(row!)
                }
                let swatch = UILabel()
                swatch.backgroundColor = UIColor.perform(selector(name))?.takeUnretainedValue() as? UIColor
                swatch.text = name.replacingOccurrences(of: "system", with: "")
                swatch.font = .systemFont(ofSize: 9)
                swatch.textAlignment = .center
                swatch.heightAnchor.constraint(equalToConstant: 64).isActive = true
                row!.addArrangedSubview(swatch)
            }
            view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            ])
        }
    }

    final class TextProbe: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            let styles: [(String, UIFont.TextStyle)] = [("Large Title", .largeTitle), ("Title 1", .title1), ("Title 2", .title2),
                ("Title 3", .title3), ("Headline", .headline), ("Body text in a paragraph", .body), ("Callout", .callout),
                ("Subheadline", .subheadline), ("Footnote", .footnote), ("Caption 1", .caption1), ("Caption 2", .caption2)]
            let stack = UIStackView()
            stack.axis = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
            for (text, style) in styles {
                let l = UILabel()
                l.text = text
                l.font = .preferredFont(forTextStyle: style)
                l.adjustsFontForContentSizeCategory = true
                stack.addArrangedSubview(l)
            }
            let paragraph = UILabel()
            paragraph.numberOfLines = 0
            paragraph.font = .preferredFont(forTextStyle: .body)
            paragraph.text = "The quick brown fox jumps over the lazy dog. Pack my box with five dozen liquor jugs, 0123456789."
            stack.addArrangedSubview(paragraph)
            view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
                stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
            ])
        }
    }

    final class TableProbe: UITableViewController {
        let rows = [["Wi-Fi", "Bluetooth", "Cellular"], ["Notifications", "Sounds & Haptics", "Focus", "Screen Time"]]
        override func viewDidLoad() {
            super.viewDidLoad()
            title = "Settings"
            navigationController?.navigationBar.prefersLargeTitles = true
            tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
        }
        override func numberOfSections(in tableView: UITableView) -> Int { rows.count }
        override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows[section].count }
        override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { section == 0 ? "Connections" : "General" }
        override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
            var c = UIListContentConfiguration.valueCell()
            c.text = rows[indexPath.section][indexPath.row]
            c.secondaryText = indexPath.section == 0 ? "On" : nil
            c.image = UIImage(systemName: ["wifi", "dot.radiowaves.left.and.right", "antenna.radiowaves.left.and.right", "bell.badge", "speaker.wave.2", "moon", "hourglass"][min(indexPath.row + indexPath.section * 3, 6)])
            cell.contentConfiguration = c
            cell.accessoryType = .disclosureIndicator
            return cell
        }
    }

    struct FormProbe: View {
        @State private var on = true
        @State private var off = false
        @State private var choice = 1
        var body: some View {
            Form {
                Section("Notifications") {
                    Toggle("Push notifications", isOn: $on)
                    Toggle("Weekly summary", isOn: $off)
                }
                Section("Appearance") {
                    Picker("Theme", selection: $choice) { Text("Light").tag(0); Text("System").tag(1); Text("Dark").tag(2) }
                    LabeledContent("Version", value: "1.0")
                    NavigationLink("Privacy") { Text("Privacy") }
                }
                Section { Button("Sign out", role: .destructive) {} }
            }
            .navigationTitle("Settings")
        }
    }

    struct ListProbe: View {
        var body: some View {
            List {
                Section("Today") {
                    ForEach(0..<5) { i in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Update \(i + 1): weekly summary").font(.headline)
                            Text("Engineering · \(i + 1)h ago").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Plain rows") { ForEach(["Inbox", "Drafts", "Sent", "Archive"], id: \.self) { Label($0, systemImage: "tray") } }
            }
            .navigationTitle("Feed")
        }
    }

    final class ControlsProbe: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            let toggle = UISwitch(); toggle.isOn = true; toggle.accessibilityLabel = "Switch on"
            let toggleOff = UISwitch(); toggleOff.accessibilityLabel = "Switch off"
            let segments = UISegmentedControl(items: ["Day", "Week", "Month"]); segments.selectedSegmentIndex = 1
            let filled = UIButton(configuration: .filled()); filled.configuration?.title = "Filled"
            let tinted = UIButton(configuration: .tinted()); tinted.configuration?.title = "Tinted"
            let plain = UIButton(type: .system); plain.setTitle("Plain button", for: .normal)
            let slider = UISlider(); slider.value = 0.4; slider.accessibilityLabel = "Slider"
            let field = UITextField(); field.borderStyle = .roundedRect; field.placeholder = "Text field"
            let stack = UIStackView(arrangedSubviews: [toggle, toggleOff, segments, filled, tinted, plain, slider, field])
            stack.axis = .vertical
            stack.alignment = .leading
            stack.spacing = 16
            stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
            for v in [segments, slider, field] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
                stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            ])
        }
    }
}
