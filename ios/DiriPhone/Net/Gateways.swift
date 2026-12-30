import Foundation
import Security

/// One paired `diri-web` — "Mac", "forge". The list is ordered by priority:
/// the first reachable gateway is the live one, which new sessions, agents and
/// folders come from. Sessions are shown from every reachable gateway.
struct Gateway: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var endpoint: DiriClient.Endpoint

    init(id: String = UUID().uuidString, name: String, endpoint: DiriClient.Endpoint) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
    }

    /// The fallback name before the gateway has introduced itself.
    static func provisionalName(for endpoint: DiriClient.Endpoint) -> String {
        endpoint.baseURL.host ?? "Mac"
    }
}

// MARK: - Storage

/// Where bearer credentials live. The keychain in the app, memory in tests.
protocol SecretStore: AnyObject, Sendable {
    func read(_ account: String) -> Data?
    /// `nil` deletes. Returns whether the store now holds `data`.
    @discardableResult func write(_ account: String, _ data: Data?) -> Bool
    /// Nil when it can't tell, as before the iPhone is first unlocked.
    func holds(_ account: String) -> Bool?
}

extension SecretStore {
    func holds(_ account: String) -> Bool? { read(account) != nil }
}

final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    private let service: String

    init(service: String = "com.cristicretu.diri.phone") {
        self.service = service
    }

    func read(_ account: String) -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    func holds(_ account: String) -> Bool? {
        switch SecItemCopyMatching(baseQuery(account) as CFDictionary, nil) {
        case errSecSuccess: true
        case errSecItemNotFound: false
        default: nil
        }
    }

    /// Replaces in place: deleting first would unpair the phone if adding
    /// then failed.
    @discardableResult
    func write(_ account: String, _ data: Data?) -> Bool {
        let query = baseQuery(account)
        guard let data else {
            SecItemDelete(query as CFDictionary)
            return true
        }
        let value: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        return SecItemAdd(query.merging(value) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// The gateway list lives in the keychain: each entry carries a bearer token
/// that can start and kill processes on a real machine.
enum GatewayStore {
    static let listAccount = "gateways"
    /// The single-endpoint slot every build before multi-host used.
    static let legacyAccount = "endpoint"

    /// A list this build could not read, as it was. Credentials too, so it goes
    /// when the last Mac is removed.
    static let unreadableAccount = "gateways.unreadable"
    static let schemaVersion = 1

    /// The stored list: version 1 is the live `Gateway`.
    private struct V1: Codable {
        var schemaVersion = GatewayStore.schemaVersion
        var gateways: [Gateway]
    }

    static func load(from store: SecretStore) -> [Gateway] {
        if let data = store.read(listAccount) {
            do {
                return try read(data, from: store)
            } catch {
                store.write(unreadableAccount, data)
                Stored.log.error("the paired Macs could not be read and were put aside: \((error as? Stored.Problem).map { "\($0)" } ?? "no access", privacy: .public)")
            }
        }
        guard let data = store.read(legacyAccount) else { return [] }
        guard let endpoint = try? migrate0To1(Stored.decode(EndpointV0.self, from: data)) else {
            Stored.log.error("the first paired Mac could not be read")
            return []
        }
        let migrated = [Gateway(name: Gateway.provisionalName(for: endpoint), endpoint: endpoint)]
        // The old slot is only removed once the new one is safely written, so
        // a failed write cannot unpair the phone.
        if save(migrated, to: store) { store.write(legacyAccount, nil) }
        return migrated
    }

    /// The list as it is, changing nothing. Empty when it can't be read.
    static func peek(_ store: SecretStore) -> [Gateway] {
        guard let data = store.read(listAccount), (try? Stored.version(of: data)) == 1 else { return [] }
        return (try? Stored.decode(V1.self, from: data).gateways) ?? []
    }

    private static func read(_ data: Data, from store: SecretStore) throws -> [Gateway] {
        switch try Stored.version(of: data) {
        case 0:
            let gateways = try Stored.decode([GatewayV0].self, from: data).map(migrate0To1)
            // Not written: the old list is still there and is read again next time.
            store.write(listAccount, try Stored.checked(gateways, encode: encode) { try Stored.decode(V1.self, from: $0).gateways })
            return gateways
        case 1: return try Stored.decode(V1.self, from: data).gateways
        case let version where version > schemaVersion: throw Stored.Problem.newer(version)
        case let version: throw Stored.Problem.unreadable("version \(version)")
        }
    }

    private static func encode(_ gateways: [Gateway]) throws -> Data {
        try JSONEncoder().encode(V1(gateways: gateways))
    }

    @discardableResult
    static func save(_ gateways: [Gateway], to store: SecretStore) -> Bool {
        if gateways.isEmpty {
            store.write(unreadableAccount, nil)
            return store.write(listAccount, nil)
        }
        guard let data = try? encode(gateways) else { return false }
        return store.write(listAccount, data)
    }

    // MARK: Version 0, frozen

    /// The list as written before it had a version: a bare array of these.
    /// Neither type ever changes.
    struct GatewayV0: Codable {
        var id: String
        var name: String
        var endpoint: EndpointV0
    }

    /// Also what `legacyAccount` holds.
    struct EndpointV0: Codable {
        var baseURL: URL
        var token: String
    }

    static func migrate0To1(_ old: GatewayV0) -> Gateway {
        Gateway(id: old.id, name: old.name, endpoint: migrate0To1(old.endpoint))
    }

    private static func migrate0To1(_ old: EndpointV0) -> DiriClient.Endpoint {
        .init(baseURL: old.baseURL, token: old.token)
    }

    /// Adds a newly paired gateway, or refreshes the token of one already
    /// paired at the same address (a re-pair keeps its priority).
    static func adding(_ gateway: Gateway, to list: [Gateway]) -> [Gateway] {
        var list = list
        if let index = list.firstIndex(where: { $0.endpoint.baseURL == gateway.endpoint.baseURL }) {
            list[index].endpoint = gateway.endpoint
            list[index].name = gateway.name
        } else {
            list.append(gateway)
        }
        return list
    }
}

// MARK: - Selection

enum GatewayProbe {
    enum Outcome: Equatable, Sendable {
        case reachable(host: String)
        case unauthorized
        case unreachable(String)

        var isReachable: Bool {
            if case .reachable = self { return true }
            return false
        }
    }

    /// Probes every gateway at once. A gateway that has not answered within
    /// `timeout` is unreachable — one dead tailnet peer must not hold the app
    /// on a spinner while another host is right there.
    static func probeAll(
        _ gateways: [Gateway],
        timeout: Duration,
        probe: @escaping @Sendable (Gateway) async -> Outcome
    ) async -> [String: Outcome] {
        await withTaskGroup(of: (String, Outcome).self) { group in
            for gateway in gateways {
                group.addTask {
                    let outcome = await withTaskGroup(of: Outcome?.self) { race in
                        race.addTask { await probe(gateway) }
                        race.addTask {
                            try? await Task.sleep(for: timeout)
                            return Task.isCancelled ? nil : .unreachable("No answer in time")
                        }
                        var first: Outcome?
                        for await result in race {
                            if let result { first = result; break }
                        }
                        race.cancelAll()
                        return first ?? .unreachable("No answer in time")
                    }
                    return (gateway.id, outcome)
                }
            }
            var outcomes: [String: Outcome] = [:]
            for await (id, outcome) in group { outcomes[id] = outcome }
            return outcomes
        }
    }

    /// The highest-priority reachable gateway.
    static func live(_ gateways: [Gateway], outcomes: [String: Outcome]) -> Gateway? {
        gateways.first { outcomes[$0.id]?.isReachable == true }
    }
}
