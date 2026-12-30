import UIKit

/// The models a chat or its side chat can go on with, under the current one's
/// level and speed.
@MainActor
enum ModelMenu {
    static func make(
        _ models: [DiriClient.Model], current: String?, effort: String?, speed: String?, speeds: Bool,
        pick: @escaping (_ model: DiriClient.Model, _ effort: String?, _ speed: String?) -> Void
    ) -> UIMenu {
        let active = models.first { $0.id == current }
        let effort = effort ?? active?.effort ?? active?.defaultEffort
        let speed = speed ?? "default"
        var children: [UIMenuElement] = []
        if let active, let efforts = active.efforts, efforts.count > 1 {
            children.append(UIMenu(title: "Reasoning effort", options: .displayInline, children: efforts.map { level in
                UIAction(title: DiriClient.Model.effortLabel(level), state: (effort ?? "medium") == level ? .on : .off) { _ in pick(active, level, nil) }
            }))
        }
        if speeds, let active, let tiers = active.tiers, !tiers.isEmpty {
            let standard = UIAction(title: "Standard", state: ["default", "unset"].contains(speed) ? .on : .off) { _ in pick(active, nil, "default") }
            children.append(UIMenu(title: "Speed", options: .displayInline, children: [standard] + tiers.map { tier in
                UIAction(title: tier.name, state: speed == tier.id ? .on : .off) { _ in pick(active, nil, tier.id) }
            }))
        }
        var order: [String] = []
        for item in models where !order.contains(item.provider) { order.append(item.provider) }
        children.append(contentsOf: order.map { provider in
            UIMenu(options: .displayInline, children: models.filter { $0.provider == provider }.map { item in
                let logo = OdinLogo(kind: provider)
                let image = logo.map { $0.image(15).withTintColor($0.tint, renderingMode: .alwaysOriginal) }
                return UIAction(title: item.label, image: image, state: item.id == current ? .on : .off) { _ in pick(item, nil, nil) }
            })
        })
        return UIMenu(children: children)
    }
}
