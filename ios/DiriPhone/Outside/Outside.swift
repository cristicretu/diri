import Foundation
import WidgetKit

/// What the app hands to its widgets and its share sheet.
@MainActor
enum Outside {
    /// The app's own list was loaded. An empty one is only believed when the
    /// keychain says there is none: right after a restart it can't be read.
    static func loaded(_ gateways: [Gateway], from store: SecretStore) {
        guard !gateways.isEmpty || store.holds(GatewayStore.listAccount) == false else { return }
        SharedPairing.publish(gateways)
    }

    /// A Mac was paired, unpaired, moved or renamed.
    static func changed(_ gateways: [Gateway], unpaired: Bool) {
        SharedPairing.publish(gateways)
        if unpaired {
            let kept = gateways.map(\.id), box = ShareBox.shared
            ShareCatalog.load(box).keeping(kept).save(box)
            ShareInbox.shared.forget(gatewaysExcept: Set(kept))
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// The app goes out of sight: the widgets look now rather than when iOS
    /// next lets them, and the share sheet has today's chats.
    static func leaving(_ model: AppModel, defaults: UserDefaults = .standard) {
        guard model.isPaired else { return }
        if let box = ShareBox.shared {
            var catalog = ShareCatalog.load(box).keeping(model.gatewayIDs)
            model.shareMacs().forEach { catalog.put($0) }
            catalog.start = .init(model: defaults.string(forKey: "newTask.model"), effort: defaults.string(forKey: "newTask.effort"),
                                  permission: defaults.string(forKey: "newTask.permission"))
            catalog.save(box)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
