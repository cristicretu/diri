import Foundation
import Security

/// The paired Macs as the share sheet and the widgets see them.
///
/// The app's own keychain item (`KeychainSecretStore`) stays what it always
/// was and is the only one the app reads. This is a copy, in a keychain group
/// the extensions are signed into, written whenever the app loads or changes
/// its list. So nobody pairs again after updating, an older build finds its
/// item untouched, and what an older build changed is copied on the next
/// launch. The tokens are nowhere else: not in the App Group, not in
/// preferences.
enum SharedPairing {
    /// Its own service, so the app's lookups can never match the copy.
    static let service = "com.cristicretu.diri.phone.shared"

    /// `<team>.dev.dirijor.ios.shared`, filled in when the build is signed.
    /// Nil in an unsigned one, which has no groups.
    static var group: String? {
        let value = Bundle.main.object(forInfoDictionaryKey: "DiriKeychainGroup") as? String
        return value.flatMap { $0.hasPrefix(".") || $0.hasPrefix("dev.") || $0.contains("$") ? nil : $0 }
    }

    /// Called with the app's list each time it is loaded or changed.
    @discardableResult
    static func publish(_ gateways: [Gateway], to store: SecretStore = SharedKeychain()) -> Bool {
        GatewayStore.save(gateways, to: store)
    }

    /// Reads only: a list this build can't read is the app's to deal with.
    static func gateways(from store: SecretStore = SharedKeychain()) -> [Gateway] {
        GatewayStore.peek(store)
    }
}

final class SharedKeychain: SecretStore, Sendable {
    private let group: String?

    init(group: String? = SharedPairing.group) { self.group = group }

    func read(_ account: String) -> Data? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func holds(_ account: String) -> Bool? {
        switch SecItemCopyMatching(base(account) as CFDictionary, nil) {
        case errSecSuccess: true
        case errSecInteractionNotAllowed: nil
        default: false
        }
    }

    @discardableResult
    func write(_ account: String, _ data: Data?) -> Bool {
        // Without a group it would land in the app's own, for nobody.
        guard group != nil else { return false }
        let query = base(account)
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        // Widgets refresh behind the lock screen. The copy never leaves this
        // iPhone: a new one gets its own from the app.
        let value: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    private func base(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedPairing.service,
            kSecAttrAccount as String: account,
        ]
        if let group { query[kSecAttrAccessGroup as String] = group }
        return query
    }
}
