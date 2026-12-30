import Foundation
import Observation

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

/// A chat's side chat on this phone: what the Mac last said, and the question
/// on its way there. The answer waits on the Mac, so nothing is lost while the
/// phone is away.
@MainActor
@Observable
final class SideChatStore {
    struct Ask: Codable, Equatable {
        enum State: Codable, Equatable { case sending, waiting, refused(String) }
        var id = UUID().uuidString
        var question: String
        var quote: String?
        /// The failed question it asks again.
        var again: String?
        var state = State.sending
    }

    /// What is kept while the app is closed.
    struct Kept: Codable, Equatable {
        var draft = ""
        var quote: String?
        var ask: Ask?
    }

    private(set) var chat: SideChat?
    private(set) var ask: Ask? { didSet { if ask != oldValue { onKeep() } } }
    var draft = "" { didSet { if draft != oldValue { onKeep() } } }
    /// One reply at a time, as on the Mac.
    var quote: String? { didSet { if quote != oldValue { onKeep() } } }

    @ObservationIgnored var onKeep: () -> Void = {}
    @ObservationIgnored private var delivering = false
    @ObservationIgnored private var gone = false
    private let sessionID: String
    private let model: AppModel

    init(sessionID: String, model: AppModel, kept: Kept?) {
        (self.sessionID, self.model) = (sessionID, model)
        guard let kept else { return }
        (draft, quote, ask) = (kept.draft, kept.quote, kept.ask)
        if ask != nil { Task { [weak self] in await self?.deliver() } }
    }

    var kept: Kept? {
        let kept = Kept(draft: draft, quote: quote, ask: ask)
        return kept == Kept() ? nil : kept
    }

    /// The Mac answers one question at a time.
    var isWaiting: Bool {
        if let ask { if case .refused = ask.state {} else { return true } }
        return chat?.items.last?.isWaiting == true
    }

    /// What the Mac has now. An older word that arrives late changes nothing.
    func take(_ new: SideChat) {
        if let chat, new.seq > 0, new.seq < chat.seq { return }
        // The Mac has it: nothing more to send.
        if let ask, new.items.contains(where: { $0.id == ask.id }) { self.ask = nil }
        // Diri quit before it answered, and side chats end with it.
        if ask == nil, new.seq == 0, let lost = chat?.items.last, lost.isWaiting {
            ask = Ask(question: lost.question, quote: lost.quote, state: .refused("Diri was closed before it answered."))
        }
        if chat != new { chat = new }
    }

    func quoting(_ words: String) {
        let words = Quotes.clip(words, to: SideChat.longestQuote)
        if !words.isEmpty { quote = words }
    }

    /// Asks, or keeps the question in the box while the last answer is still coming.
    @discardableResult
    func ask(_ words: String) -> Bool {
        let question = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return false }
        guard !isWaiting else { draft = question; return false }
        put(Ask(question: question, quote: quote))
        (draft, quote) = ("", nil)
        return true
    }

    func askAgain() {
        guard !isWaiting else { return }
        if var ask {
            ask.state = .sending
            put(ask)
        } else if let item = chat?.items.last, item.error != nil {
            put(Ask(question: item.question, quote: item.quote, again: item.id))
        }
    }

    private func put(_ ask: Ask) {
        self.ask = ask
        Task { await deliver() }
    }

    /// Takes back a question that did not get there.
    func takeBack() {
        guard let ask else { return }
        self.ask = nil
        if draft.isEmpty { draft = ask.question }
        if quote == nil { quote = ask.quote }
    }

    /// The Mac knows a question by its id, so one that may have arrived is sent again.
    private func deliver() async {
        guard !delivering else { return }
        delivering = true
        defer { delivering = false }
        while !gone, let ask, !isRefused(ask) {
            do {
                guard let client = model.client(for: sessionID), model.session(sessionID) != nil else { throw URLError(.notConnectedToInternet) }
                take(try await client.askSide(ask.question, quote: ask.quote, id: ask.id, again: ask.again, sessionID: sessionID))
                if self.ask?.id == ask.id { self.ask = nil }
            } catch {
                guard self.ask?.id == ask.id else { continue }
                if let sentence = (error as? DiriClient.Failure)?.sentence {
                    self.ask?.state = .refused(sentence)
                } else if model.isClosed(sessionID, on: model.gateway(of: sessionID)) {
                    self.ask?.state = .refused("This chat was closed.")
                } else {
                    self.ask?.state = .waiting
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func isRefused(_ ask: Ask) -> Bool { if case .refused = ask.state { true } else { false } }

    /// Shows the choice at once, and the old one again if the Mac refuses it.
    func pick(_ item: DiriClient.Model, effort: String?, speed: String?) async throws {
        let before = chat?.model
        let same = before?.id == item.id
        chat?.model = .init(id: item.id, label: item.label, provider: item.provider,
                            effort: effort ?? (same ? before?.effort : nil), speed: speed ?? (same ? before?.speed : nil))
        do {
            guard let client = model.client(for: sessionID) else { throw DiriClient.Failure.daemonUnreachable("Connect to your Mac first.") }
            take(try await client.setSideModel(item.id, effort: effort, speed: speed, sessionID: sessionID))
        } catch {
            if let before { chat?.model = before }
            throw error
        }
    }

    func forget() { gone = true }
}
