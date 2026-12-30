import Foundation

/// Forking a chat, and sending one of its messages again, as the Mac does
/// (`phone_branch.odin`). Each request has an id, and the Mac does it once.
extension DiriClient {
    /// A new chat with everything up to `message`: a reply is in it, a sent
    /// message is not. The whole chat without one.
    func fork(at message: String?, id: String, sessionID: String) async throws -> SessionRecord {
        var body: [String: Any] = ["id": id]
        if let message { body["message"] = message }
        return try decode(SessionRecord.self, from: try await branch("fork", body, sessionID))
    }

    /// Sends the message behind `message` again. What came after it goes.
    func retry(_ message: String, id: String, sessionID: String) async throws {
        _ = try await branch("retry", ["id": id, "message": message], sessionID)
    }

    /// Puts another message in its place, and sends that.
    func edit(_ message: String, text: String, attachments: [String], id: String, sessionID: String) async throws {
        _ = try await branch("edit", ["id": id, "message": message, "text": text, "attachments": attachments], sessionID)
    }

    private func branch(_ what: String, _ body: [String: Any], _ sessionID: String) async throws -> Data {
        try await send(try request("/api/session/\(escape(sessionID))/\(what)", method: "POST", body: body))
    }
}

extension AppModel {
    func fork(_ id: String, at message: String? = nil) async throws -> SessionRecord {
        let made = try await once(id) { try await $0.fork(at: message, id: $1, sessionID: id) }
        await refreshOwner(of: id)
        return made
    }

    func retry(_ message: String, in id: String) async throws {
        try await once(id) { try await $0.retry(message, id: $1, sessionID: id) }
        await refreshOwner(of: id)
    }

    func edit(_ message: String, text: String, attachments: [String], in id: String) async throws {
        try await once(id) { try await $0.edit(message, text: text, attachments: attachments, id: $1, sessionID: id) }
        await refreshOwner(of: id)
    }

    /// A lost answer is asked for again under the same id. A refusal is not.
    private func once<Value: Sendable>(_ session: String, _ work: (DiriClient, String) async throws -> Value) async throws -> Value {
        let id = UUID().uuidString
        var tries = 0
        while true {
            do {
                guard let client = client(for: session) else { throw DiriClient.Failure.daemonUnreachable("Connect to your Mac first.") }
                return try await work(client, id)
            } catch {
                tries += 1
                if (error as? DiriClient.Failure)?.sentence != nil || tries == 3 { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}
