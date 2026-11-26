// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

import UIKit

/// A UIKit screen (programmatic layout): a quantity stepper made of buttons,
/// a summary label and a primary button. loupe renders it as a fixture next to
/// the SwiftUI screens, with no wrapper.
final class OrderViewController: UIViewController {
    struct Item { var name: String; var price: Decimal }

    private let item: Item
    private var quantity: Int
    private let titleLabel = UILabel()
    private let quantityLabel = UILabel()
    private let totalLabel = UILabel()
    private let minus = UIButton(type: .system)
    private let plus = UIButton(type: .system)
    private let order = UIButton(configuration: .borderedProminent())

    init(item: Item, quantity: Int = 1) {
        self.item = item
        self.quantity = quantity
        super.init(nibName: nil, bundle: nil)
        title = "Order"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        titleLabel.font = .preferredFont(forTextStyle: .title2)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.text = item.name
        quantityLabel.font = .monospacedDigitSystemFont(ofSize: 28, weight: .semibold)
        quantityLabel.textAlignment = .center
        quantityLabel.accessibilityIdentifier = "quantity"
        totalLabel.font = .preferredFont(forTextStyle: .body)
        totalLabel.textColor = .secondaryLabel
        totalLabel.accessibilityIdentifier = "total"
        minus.setImage(UIImage(systemName: "minus.circle.fill"), for: .normal)
        minus.accessibilityLabel = "Fewer"
        plus.setImage(UIImage(systemName: "plus.circle.fill"), for: .normal)
        plus.accessibilityLabel = "More"
        minus.addAction(UIAction { [weak self] _ in self?.change(-1) }, for: .touchUpInside)
        plus.addAction(UIAction { [weak self] _ in self?.change(1) }, for: .touchUpInside)
        order.configuration?.title = "Place order"
        order.accessibilityIdentifier = "placeOrder"

        let stepper = UIStackView(arrangedSubviews: [minus, quantityLabel, plus])
        stepper.spacing = 24
        stepper.alignment = .center
        let stack = UIStackView(arrangedSubviews: [titleLabel, stepper, totalLabel, order])
        stack.axis = .vertical
        stack.spacing = 20
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        for b in [minus, plus] {
            b.widthAnchor.constraint(equalToConstant: 44).isActive = true
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
            order.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, constant: -48),
            order.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
        ])
        update()
    }

    private func change(_ delta: Int) {
        quantity = max(1, quantity + delta)
        update()
    }

    private func update() {
        quantityLabel.text = "\(quantity)"
        let total = item.price * Decimal(quantity)
        totalLabel.text = "Total: " + total.formatted(.currency(code: "EUR"))
        minus.isEnabled = quantity > 1
    }
}
