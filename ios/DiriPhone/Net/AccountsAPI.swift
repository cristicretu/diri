import Foundation

/// The agent a chat stopped for, as the Mac names it: "claude", "Claude".
struct SignInNeed: Codable, Hashable, Sendable {
    var agent: String
    var name: String
}

/// A login to run on the Mac.
enum AgentLogin: Equatable, Sendable {
    /// The account the agent uses now.
    case again(agent: String)
    case another(agent: String)
    case account(String)

    var body: [String: Any] {
        switch self {
        case let .again(agent): ["agent": agent]
        case let .another(agent): ["agent": agent, "add": true]
        case let .account(id): ["id": id]
        }
    }
}

/// The agents' accounts, in a Mac that lists `accounts` among its features
/// (`phone_accounts.odin`). Names only: no login leaves the Mac.
extension DiriClient {
    struct AccountList: Decodable, Equatable, Sendable {
        struct Account: Decodable, Equatable, Identifiable, Sendable {
            var id: String
            var agent: String
            var name: String
            var active: Bool
            var signedIn: Bool
            var removable: Bool
            /// Milliseconds since 1970.
            var limitedUntil: Double?
            var hosts: [String]?
        }

        struct Agent: Decodable, Equatable, Identifiable, Sendable {
            var id: String
            var name: String
            var installed: Bool
        }

        var rotate: Bool
        var accounts: [Account]
        var agents: [Agent]

        func name(of agent: String) -> String { agents.first { $0.id == agent }?.name ?? agent }

        /// Whether there is another account to go on with when one runs out.
        var canRotate: Bool { Set(accounts.map(\.agent)).contains { agent in accounts.count { $0.agent == agent } > 1 } }

        /// The account its agent goes on with once `account` is removed: the
        /// Mac takes the first that is signed in (`accounts_remove`).
        func successor(of account: Account) -> Account? {
            guard account.active else { return nil }
            return accounts.first { $0.agent == account.agent && $0.id != account.id && $0.signedIn }
        }
    }

    func accounts() async throws -> AccountList {
        try decode(AccountList.self, from: try await send(try request("/api/accounts")))
    }

    func useAccount(_ id: String) async throws -> AccountList { try await change("use", ["id": id]) }
    func removeAccount(_ id: String) async throws -> AccountList { try await change("remove", ["id": id]) }
    func rotateAccounts(_ on: Bool) async throws -> AccountList { try await change("rotate", ["on": on]) }

    private func change(_ what: String, _ body: [String: Any]) async throws -> AccountList {
        try decode(AccountList.self, from: try await send(try request("/api/accounts/\(what)", method: "POST", body: body)))
    }

    /// Opens a terminal for the login. Nothing runs in it until `runSignIn`.
    func startSignIn(_ login: AgentLogin) async throws -> SessionRecord {
        var body = login.body
        body["cols"] = 60 // a phone's width, at a size that can be read
        return try decode(SessionRecord.self, from: try await send(try request("/api/accounts/signin", method: "POST", body: body)))
    }

    /// The Mac types the login once, however often this is asked.
    func runSignIn(_ sessionID: String) async throws {
        _ = try await send(try request("/api/accounts/signin/run", method: "POST", body: ["session": sessionID]))
    }

    @discardableResult
    func endSignIn(_ sessionID: String) async throws -> AccountList { try await change("signin/end", ["session": sessionID]) }

    /// The failed turn again, as the Mac's Retry.
    func retry(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/try-again", method: "POST"))
    }
}
