import Foundation

/// Forking a chat, and sending one of its messages again, as the Mac does
/// (`phone_branch.odin`). Each request has an id, and the Mac does it once.
extension DiriClient {
    fileprivate func branch(_ what: String, _ body: [String: Any], sessionID: String) async throws -> Data {
        try await send(try request("/api/session/\(escape(sessionID))/\(what)", method: "POST", body: body))
    }
}

extension AppModel {
    /// A new chat with everything up to `message`: a reply is in it, a sent
    /// message is not. The whole chat without one.
    func fork(_ id: String, at message: String? = nil) async throws -> SessionRecord {
        var body: [String: Any] = ["id": UUID().uuidString]
        if let message { body["message"] = message }
        let data = try await branch("fork", body, id)
        guard let client = client(for: id) else { throw DiriClient.Failure.malformed }
        let record = try client.decode(SessionRecord.self, from: data)
        await refreshOwner(of: id)
        return record
    }

    /// Sends the message behind `message` again. What came after it goes.
    func retry(_ message: String, in id: String) async throws {
        _ = try await branch("retry", ["id": UUID().uuidString, "message": message], id)
        await refreshOwner(of: id)
    }

    /// Puts another message in its place, and sends that.
    func edit(_ message: String, text: String, attachments: [String], in id: String) async throws {
        _ = try await branch("edit", ["id": UUID().uuidString, "message": message, "text": text, "attachments": attachments], id)
        await refreshOwner(of: id)
    }

    /// A lost answer is asked for again under the same id. A refusal is not.
    private func branch(_ what: String, _ body: [String: Any], _ id: String) async throws -> Data {
        var tries = 0
        while true {
            do {
                guard let client = client(for: id) else { throw DiriClient.Failure.daemonUnreachable("Connect to your Mac first.") }
                return try await client.branch(what, body, sessionID: id)
            } catch {
                tries += 1
                if (error as? DiriClient.Failure)?.sentence != nil || tries == 3 { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}
