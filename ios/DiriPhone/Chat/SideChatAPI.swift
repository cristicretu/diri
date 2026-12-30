import Foundation

/// Questions about a chat that never enter it, as the Mac keeps them for this
/// phone (`phone_side.odin`).
struct SideChat: Decodable, Equatable, Sendable {
    /// Typed as "/btw question" in the message field.
    static let command = "btw"
    /// The Mac's `SIDE_QUOTE_SEND_MAX`: more is not sent to the agent.
    static let longestQuote = 6000

    struct Model: Decodable, Equatable, Sendable {
        var id: String
        var label: String
        var provider: String?
        var effort: String?
        var speed: String?
    }

    struct Item: Decodable, Equatable, Identifiable, Sendable {
        var id: String
        var quote: String?
        var question: String
        var agent: String?
        var answer: String?
        var error: String?
        var state: String?

        var isWaiting: Bool { answer == nil && error == nil }
    }

    /// Goes up with every change; 0 when the Mac has none.
    var seq: UInt64
    var model: Model
    var items: [Item]

    /// The question in "/btw question", empty for "/btw" alone; nil for any other message.
    static func question(in text: String) -> String? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines), mark = "/" + command
        guard words.hasPrefix(mark) else { return nil }
        let rest = words.dropFirst(mark.count)
        guard rest.first?.isWhitespace != false else { return nil }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension DiriClient {
    /// The Mac asks each `id` once, however often it is sent. `again` is the
    /// failed question this one replaces.
    func askSide(_ question: String, quote: String?, id: String, again: String?, sessionID: String) async throws -> SideChat {
        var body: [String: Any] = ["id": id, "question": question]
        if let quote { body["quote"] = quote }
        if let again { body["again"] = again }
        return try decode(SideChat.self, from: try await send(try request("/api/session/\(escape(sessionID))/side/ask", method: "POST", body: body)))
    }

    func setSideModel(_ model: String, effort: String?, speed: String?, sessionID: String) async throws -> SideChat {
        var body: [String: Any] = ["model": model]
        if let effort { body["effort"] = effort }
        if let speed { body["speed"] = speed }
        return try decode(SideChat.self, from: try await send(try request("/api/session/\(escape(sessionID))/side/model", method: "POST", body: body)))
    }
}
