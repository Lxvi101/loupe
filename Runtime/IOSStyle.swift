// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

// The iOS style pack for the Mac backend. On the Mac, UIKit and SwiftUI
// resolve system colours to Mac Catalyst's values (a flat grey grouped
// background, a different green and blue). `loupe calibrate --update`
// resolves every system colour in loupe's simulator, across light/dark,
// base/elevated and normal/high contrast, into Styles/ios-<version>.json;
// here each UIColor class property in that table returns a dynamic colour
// that resolves to iOS's value for the trait collection it's drawn with.

import Foundation
import UIKit
import ObjectiveC

enum IOSStyle {
    static var active = false
    static var parts: Set<String> = []
    private static var table: [String: [String: [Double]]] = [:]
    private static var cache: [String: UIColor] = [:]
    static var colorsOn = false
    /// iOS's inset grouped table margin (Styles/ios-<version>.json `metrics.insetGroupedMargin`).
    static var tableMargin: CGFloat = 0

    static func install(_ path: String) {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let colors = json["colors"] as? [String: [String: [Double]]] else {
            runtimeLog("iOS style: can't read \(path); Mac colours stay")
            return
        }
        table = colors
        colorsOn = true
        if let m = (json["metrics"] as? [String: Any])?["insetGroupedMargin"] as? Double { tableMargin = CGFloat(m) }
        // tintColor follows each view's tint; it stays as UIKit resolves it.
        for name in colors.keys where name != "tintColor" {
            let sel = Probes.selector(name)
            guard let m = class_getClassMethod(UIColor.self, sel) else { continue }
            let block: @convention(block) (AnyObject) -> UIColor = { _ in IOSStyle.color(name) }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        active = true
    }

    /// Metrics (`metrics` part): iOS 26 insets inset-grouped table sections 20 pt
    /// from the sides, the Mac 16 (`metrics.insetGroupedMargin` in the table).
    static func fixTableMargins(_ root: UIView) {
        guard tableMargin > 0 else { return }
        var budget = 600
        func visit(_ v: UIView) {
            budget -= 1
            guard budget > 0, !v.isHidden else { return }
            if let t = v as? UITableView, t.style == .insetGrouped {
                t.preservesSuperviewLayoutMargins = false
                t.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: tableMargin, bottom: 0, trailing: tableMargin)
            }
            v.subviews.forEach(visit)
        }
        visit(root)
        root.layoutIfNeeded()
    }

    /// iOS's value for `name`, as a colour that follows the traits it's drawn with.
    static func color(_ name: String) -> UIColor {
        if let c = cache[name] { return c }
        let values = table[name] ?? [:]
        let c = UIColor { traits in
            let key = "\(traits.userInterfaceStyle == .dark ? "dark" : "light")-\(traits.userInterfaceLevel == .elevated ? "elevated" : "base")-\(traits.accessibilityContrast == .high ? "high" : "normal")"
            let v = values[key] ?? values["light-base-normal"] ?? [0, 0, 0, 1]
            return UIColor(displayP3Red: 0, green: 0, blue: 0, alpha: 0).withSRGB(v)
        }
        cache[name] = c
        return c
    }
}

private extension UIColor {
    /// An extended-sRGB colour from [r, g, b, a].
    func withSRGB(_ v: [Double]) -> UIColor {
        guard v.count >= 4, let space = CGColorSpace(name: CGColorSpace.extendedSRGB),
              let cg = CGColor(colorSpace: space, components: v.map { CGFloat($0) }) else { return .black }
        return UIColor(cgColor: cg)
    }
}
