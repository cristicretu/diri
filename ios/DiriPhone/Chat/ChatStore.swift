import Foundation
import Observation

/// One chat as the phone holds it: what the Mac last said, plus what this
/// phone has sent that the Mac has not confirmed yet.
@MainActor
@Observable
final class ChatStore {
    enum Phase: Equatable {
        case loading
        case ready
        /// This session has no readable conversation; show its terminal.
        case terminalOnly
        case failed(String)
    }

    struct Entry: Identifiable, Equatable {
        var message: ChatMessage
        var blocks: [MarkdownBlock]
        var id: String { message.id }
    }

    struct Outgoing: Identifiable, Equatable, Codable {
        /// `sent`: the Mac took it, and its own copy is about to show.
        enum State: Equatable, Codable { case sending, sent, waiting, uncertain, refused(String) }
        let id: String
        let text: String
        var attachments: [String] = []
        var steer = false
        var state: State
        /// Messages here with the same words that are not this one.
        var others: Set<String>? = nil
        /// Its comments on the changes, which end `text`.
        var comments: [DiffComment]? = nil
        /// What was typed, without what it quotes: only there is an agent tagged with "@".
        var typed: String? = nil

        var sendMode: SendMode { steer ? .steer : .queue }
    }

    let sessionID: String
    private(set) var phase: Phase = .loading
    private(set) var entries: [Entry] = []
    private(set) var outbox: [Outgoing] = [] { didSet { if outbox != oldValue { keep() } } }
    private(set) var todos: [ChatTodo] = []
    private(set) var plan: String?
    private(set) var planLive = false
    private(set) var features: Set<String> = []
    private(set) var hasEarlier = false
    private var loadingEarlier = false
    var draft = "" { didSet { if draft != oldValue { written = draft; keep() } } }
    /// The draft, for a page that shows more than it and must not be laid out
    /// again for each letter.
    @ObservationIgnored private(set) var written = ""
    /// What the draft quotes, above its words.
    var quotes: [ChatQuote] = [] { didSet { if quotes != oldValue { keep() } } }
    /// Comments on the session's changes. They go with the next message, after its words.
    var comments: [DiffComment] = [] { didSet { if comments != oldValue { keep() } } }
    /// Files a fork took along from the message it starts before, for its field.
    @ObservationIgnored var carried: [ChatMessage.Attachment] = []
    /// Questions beside this chat.
    @ObservationIgnored let side: SideChatStore
    /// How far someone got with the agent's questions, while the chat is away.
    @ObservationIgnored var question: (ask: String, progress: QuestionCard.Progress)?

    /// A note or an answer on its way to the Mac. It goes back into the field
    /// if it doesn't get there, or if the app was closed meanwhile.
    private var held: [Held] = [] { didSet { if held != oldValue { keep() } } }
    struct Held: Codable, Equatable {
        let id: UUID
        let words: String
        var comments: [DiffComment]?
    }
    private var gateway: String?

    private let model: AppModel
    private var seq: UInt64 = 0
    /// The reply being written.
    @ObservationIgnored private var arriving: (id: String, reading: MarkdownBlock.Arriving)?
    private let saved: UserDefaults
    private var gone = false

    init(sessionID: String, model: AppModel, saved: UserDefaults = .standard) {
        self.sessionID = sessionID
        self.model = model
        self.saved = saved
        let kept = Unsent.all(saved)[sessionID]
        side = SideChatStore(sessionID: sessionID, model: model, kept: kept?.side)
        if let kept { // property observers are quiet in here
            let written = kept.held.reversed().reduce(Written(quotes: kept.quotes ?? [], words: kept.draft, comments: kept.comments ?? [])) {
                Self.returned($1.words, $1.comments, to: $0)
            }
            (quotes, draft, comments) = (written.quotes, written.words, written.comments)
            self.written = draft
            gateway = kept.gateway
            outbox = kept.outbox
            for index in outbox.indices where outbox[index].state == .sending { outbox[index].state = .waiting }
        }
        side.onKeep = { [weak self] in self?.keep() }
        let left = outbox.filter { $0.state == .waiting }.map(\.id)
        if !left.isEmpty { Task { [weak self] in await self?.resume(left) } }
    }

    // MARK: - Kept while the app is closed

    /// What was typed or sent here and the Mac does not have yet. iOS ends the
    /// app whenever it likes, and takes everything in memory with it.
    struct Unsent: Codable {
        static let key = "chat.unsent"
        var draft = ""
        var quotes: [ChatQuote]?
        var comments: [DiffComment]?
        var held: [Held] = []
        var outbox: [Outgoing] = []
        var gateway: String?
        var side: SideChatStore.Kept?
        var at = Date()

        static func all(_ saved: UserDefaults) -> [String: Unsent] {
            let all = saved.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Unsent].self, from: $0) } ?? [:]
            return all.filter { isRecent($0.value.at) }
        }

        static func write(_ all: [String: Unsent], _ saved: UserDefaults) {
            saved.set(all.isEmpty ? nil : try? JSONEncoder().encode(all), forKey: key)
        }

        /// Each chat's part of what is written, and the whole it makes.
        private struct Parts {
            var whole = Data()
            var each: [String: (at: Date, json: Data)] = [:]
        }
        @MainActor private static var parts = Parts()

        /// Keeps one chat's, or nothing of it. This runs on every letter, so the
        /// other chats' parts are read again only when they are not what was
        /// last written here.
        @MainActor static func keep(_ kept: Unsent?, of sessionID: String, _ saved: UserDefaults) {
            var parts = parts
            if (saved.data(forKey: key) ?? Data()) != parts.whole {
                parts.each = all(saved).compactMapValues { one in (try? JSONEncoder().encode(one)).map { (one.at, $0) } }
            }
            let json = kept.flatMap { try? JSONEncoder().encode($0) }
            parts.each[sessionID] = json.map { (kept!.at, $0) }
            parts.each = parts.each.filter { isRecent($0.value.at) }
            parts.whole = Data()
            for (id, part) in parts.each {
                guard let name = try? JSONEncoder().encode(id) else { continue }
                parts.whole += Data((parts.whole.isEmpty ? "{" : ",").utf8) + name + Data(":".utf8) + part.json
            }
            if !parts.whole.isEmpty { parts.whole += Data("}".utf8) }
            saved.set(parts.whole.isEmpty ? nil : parts.whole, forKey: key)
            Self.parts = parts
        }

        private static func isRecent(_ at: Date) -> Bool { at > .now - 30 * 24 * 3600 }
    }

    private func keep() {
        guard !gone else { return }
        let left = outbox.filter { $0.state != .sent }
        gateway = model.gateway(of: sessionID) ?? gateway
        let side = side.kept
        let kept = draft.isEmpty && quotes.isEmpty && comments.isEmpty && held.isEmpty && left.isEmpty && side == nil ? nil
            : Unsent(draft: draft, quotes: quotes.isEmpty ? nil : quotes, comments: comments.isEmpty ? nil : comments,
                     held: held, outbox: left, gateway: gateway, side: side)
        Unsent.keep(kept, of: sessionID, saved)
    }

    private static func joined(_ first: String, _ second: String) -> String {
        first.isEmpty || second.isEmpty ? first + second : first + "\n" + second
    }

    /// A message being written.
    private struct Written {
        var quotes: [ChatQuote] = []
        var words = ""
        var comments: [DiffComment] = []
    }

    /// Words that did not arrive go back in front of the draft, and what they
    /// quoted is quotes again. More quotes than fit stay text. Comments sent
    /// with them wait again.
    private static func returned(_ message: String, _ comments: [DiffComment]?, to draft: Written) -> Written {
        let comments = comments ?? [], back = Set(comments.map(\.id))
        let words = comments.isEmpty ? message : DiffComments.split(message).words
        let waiting = comments + draft.comments.filter { !back.contains($0.id) }
        let (quotes, _, typed) = Quotes.split(words)
        guard quotes.count + draft.quotes.count <= Quotes.most else {
            return Written(quotes: draft.quotes, words: joined(words, draft.words), comments: waiting)
        }
        return Written(quotes: quotes + draft.quotes, words: joined(typed, draft.words), comments: waiting)
    }

    private func putBack(_ message: String, _ comments: [DiffComment]?) {
        let written = Self.returned(message, comments, to: Written(quotes: quotes, words: draft, comments: self.comments))
        (quotes, draft, self.comments) = (written.quotes, written.words, written.comments)
    }

    /// Takes the field's words, what they quote and the comments that end
    /// them, for a note or an answer.
    func hold(_ words: String, comments sent: [DiffComment] = []) -> UUID {
        let item = Held(id: UUID(), words: words, comments: sent.isEmpty ? nil : sent)
        held.append(item)
        draft = ""
        quotes = []
        drop(sent)
        return item.id
    }

    /// These comments are on their way.
    func drop(_ sent: [DiffComment]) {
        let ids = Set(sent.map(\.id))
        comments.removeAll { ids.contains($0.id) }
    }

    func release(_ id: UUID, arrived: Bool) {
        guard let item = held.first(where: { $0.id == id }) else { return }
        if !arrived { putBack(item.words, item.comments) }
        held.removeAll { $0.id == id }
    }

    /// The Mac takes a message as the answer while an agent asks something.
    /// One written before the question must not be that answer.
    private var isAsked: Bool {
        let session = model.session(sessionID)
        return session?.approval != nil || session?.ask != nil
    }

    /// Messages that were on their way when the app was closed. A chat on the
    /// Mac keeps every message's id, so one that did arrive is not sent twice;
    /// a terminal can't tell, so there the person decides.
    private func resume(_ ids: [String]) async {
        while model.client(for: sessionID) == nil || model.session(sessionID) == nil {
            // Closed on the Mac meanwhile: there is nowhere to send it.
            if gone || model.isClosed(sessionID, on: gateway) { return }
            try? await Task.sleep(for: .seconds(1))
        }
        for _ in 0 ..< 5 where features.isEmpty { // empty too when the Mac did not answer
            features = await model.features(for: sessionID)
            if features.isEmpty { try? await Task.sleep(for: .seconds(1)) }
        }
        let sure = keepsIDs
        for id in ids {
            guard let index = outbox.firstIndex(where: { $0.id == id }) else { continue }
            if sure { await deliver(id, again: true) } else { outbox[index].state = .uncertain }
        }
    }

    // MARK: - Reading

    /// Runs while the chat is on screen.
    func run() async {
        // Opened before any Mac answered (a cold launch into a chat).
        while model.client(for: sessionID) == nil || model.session(sessionID) == nil {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(150))
        }
        gateway = model.gateway(of: sessionID) ?? gateway
        features = await model.features(for: sessionID)
        var delay: Duration = .seconds(1)
        while !Task.isCancelled {
            guard let client = model.client(for: sessionID) else { return }
            if await load(client) { delay = .seconds(1) }
            if phase == .terminalOnly { return }
            if features.contains("messages"), phase == .ready {
                for await event in await client.messageStream(sessionID: sessionID, after: seq) { apply(event) }
            }
            try? await Task.sleep(for: features.contains("messages") ? delay : .seconds(3))
            delay = min(delay * 2, .seconds(15))
        }
    }

    private func load(_ client: DiriClient) async -> Bool {
        do {
            if features.contains("messages") {
                let page = try await client.messages(sessionID: sessionID)
                seq = page.seq ?? 0
                hasEarlier = page.hasMore ?? false
                todos = page.todos ?? []
                plan = page.plan.flatMap { $0.isEmpty ? nil : $0 }
                planLive = page.planLive == true
                replace(page.messages)
            } else {
                // A Diri 1.0 Mac: the plain transcript of the terminal agent.
                let turns = try await client.transcript(sessionID: sessionID, limit: 40)
                guard !turns.isEmpty else { phase = .terminalOnly; return true }
                replace(turns.enumerated().map { index, turn in
                    ChatMessage(id: "t\(turn.turn ?? index)-\(turn.role)-\(index)", role: turn.isAgent ? "agent" : "user", text: turn.text)
                })
            }
            phase = .ready
            return true
        } catch DiriClient.Failure.http(404, _) {
            phase = .terminalOnly
            return true
        } catch {
            // What is already on screen stays; only an empty chat says so.
            if entries.isEmpty { phase = .failed(error.localizedDescription) }
            return false
        }
    }

    private func replace(_ messages: [ChatMessage]) {
        let known = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        entries = messages.map { message in
            if let old = known[message.id], old.message.text == message.text {
                return Entry(message: message, blocks: old.blocks)
            }
            return Entry(message: message, blocks: MarkdownBlock.parse(message.text))
        }
        confirmSent()
        // Taken and not here: used as an answer, or further up than this page.
        if keepsIDs { outbox.removeAll { $0.state == .sent } }
    }

    private func read(_ message: ChatMessage) -> [MarkdownBlock] {
        var reading = arriving?.id == message.id ? arriving!.reading : .init()
        arriving = nil
        let blocks = reading.read(message.text)
        if message.isStreaming { arriving = (message.id, reading) }
        return blocks
    }

    private func apply(_ event: DiriClient.ChatEvent) {
        switch event {
        case let .message(message):
            // Reconnecting with the highest number brings exactly what was missed.
            seq = max(seq, message.seq ?? 0)
            let entry = Entry(message: message, blocks: read(message))
            if let index = entries.lastIndex(where: { $0.id == message.id }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
            confirmSent()
        case let .removed(id):
            entries.removeAll { $0.id == id }
        case .session:
            Task { await model.refreshOwner(of: sessionID) }
        case let .meta(todos, plan, planLive):
            self.todos = todos
            self.plan = plan.flatMap { $0.isEmpty ? nil : $0 }
            self.planLive = planLive
        case let .side(chat): side.take(chat)
        case .reset:
            seq = 0
        }
    }

    func clearPlan() {
        plan = nil
        planLive = false
    }

    /// Drops outbox rows the Mac now shows as messages of its own.
    private func confirmSent() {
        let here = Set(entries.suffix(40).map(\.id))
        outbox.removeAll { here.contains($0.id) }
        // The message keeps the id it was sent under. By its words, a second
        // "continue" would pass for the first and never be sent.
        guard !keepsIDs else { return }
        for entry in entries.suffix(6) where entry.message.isUser {
            guard let index = outbox.firstIndex(where: {
                [.sending, .sent, .uncertain].contains($0.state) && $0.text == entry.message.text && $0.others?.contains(entry.id) != true
            }) else { continue }
            let item = outbox.remove(at: index)
            for index in outbox.indices where outbox[index].text == item.text { outbox[index].others = (outbox[index].others ?? []).union([entry.id]) }
        }
    }

    private var keepsIDs: Bool { features.contains("sendOnce") && model.session(sessionID)?.surface == .chat }

    private func same(_ text: String) -> Set<String> {
        Set(entries.suffix(40).filter { $0.message.isUser && $0.message.text == text }.map(\.id))
    }

    // MARK: - Sending

    /// Older turns, when the top of the chat comes near.
    func loadEarlier() async {
        guard hasEarlier, !loadingEarlier, let first = entries.first, let client = model.client(for: sessionID) else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let page = try? await client.messages(sessionID: sessionID, before: first.id) else { return }
        let known = Set(entries.map(\.id))
        entries.insert(contentsOf: page.messages.filter { !known.contains($0.id) }
            .map { Entry(message: $0, blocks: MarkdownBlock.parse($0.text)) }, at: 0)
        hasEarlier = page.hasMore ?? false
    }

    func send(attachments: [String] = [], mode: SendMode = .queue) {
        let text = DiffComments.compose(Quotes.compose(quotes, draft, attachments: !attachments.isEmpty), comments)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        let sent = comments, typed = draft
        draft = ""
        quotes = []
        comments = []
        let item = Outgoing(
            id: UUID().uuidString,
            text: text,
            attachments: attachments,
            steer: mode == .steer,
            state: .sending,
            others: same(text),
            comments: sent.isEmpty ? nil : sent,
            typed: features.contains("mentions") && typed.contains("@") ? typed : nil
        )
        outbox.append(item)
        Task { await deliver(item.id) }
    }

    func send(attachments: [String] = [], steer: Bool) {
        send(attachments: attachments, mode: steer ? .steer : .queue)
    }

    /// Words said in voice mode, under the id voice mode chose for them. The
    /// draft is left alone.
    func sendSpoken(_ text: String, id: String) {
        guard !text.isEmpty, !outbox.contains(where: { $0.id == id }) else { return }
        outbox.append(Outgoing(id: id, text: text, state: .sending, others: same(text)))
        Task { await deliver(id) }
    }

    /// Words shared into this chat to be sent later, behind any there already.
    func addShared(_ words: String, gateway: String) {
        self.gateway = self.gateway ?? gateway
        draft = Self.joined(draft, words)
    }

    /// A message from the share sheet, under the id it may already have been
    /// sent with.
    func sendShared(_ text: String, id: String, attachments: [String], gateway: String) {
        guard !outbox.contains(where: { $0.id == id }), !entries.contains(where: { $0.id == id }) else { return }
        self.gateway = self.gateway ?? gateway
        outbox.append(Outgoing(id: id, text: text, attachments: attachments, state: .waiting, others: same(text)))
        Task { await resume([id]) }
    }

    /// With a Mac that delivers each id once, a lost reply is simply retried.
    /// Without that promise the person decides: it may have arrived.
    func deliver(_ id: String, again: Bool = false) async {
        var again = again
        while !gone, let index = outbox.firstIndex(where: { $0.id == id }) {
            if again, isAsked { outbox[index].state = .uncertain; return }
            again = true
            if model.isClosed(sessionID, on: gateway) { outbox[index].state = .refused("This chat was closed."); return }
            outbox[index].state = .sending
            guard model.session(sessionID) != nil, let client = model.client(for: sessionID) else {
                // No Mac answering right now: wait for one rather than sit at "sending".
                outbox[index].state = features.contains("sendOnce") ? .waiting : .uncertain
                guard features.contains("sendOnce") else { return }
                try? await Task.sleep(for: .seconds(3))
                continue
            }
            do {
                try await client.sendMessage(
                    outbox[index].text, to: sessionID, id: id, mode: outbox[index].sendMode, attachments: outbox[index].attachments,
                    typed: outbox[index].typed
                )
                guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
                outbox[index].state = .sent
                // Not on the Mac's page either: it was used as an answer.
                try? await Task.sleep(for: .seconds(3))
                guard !gone, keepsIDs, outbox.contains(where: { $0.id == id }), let page = try? await client.messages(sessionID: sessionID) else { return }
                if !page.messages.contains(where: { $0.id == id }) { outbox.removeAll { $0.id == id } }
                return
            } catch {
                guard let index = outbox.firstIndex(where: { $0.id == id }) else { return }
                // The Mac answered, and the answer was no. Trying again every
                // few seconds would only hide the reason.
                if let sentence = (error as? DiriClient.Failure)?.sentence {
                    outbox[index].state = .refused(sentence)
                    return
                }
                guard features.contains("sendOnce") else { outbox[index].state = .uncertain; return }
                outbox[index].state = .waiting
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Nothing more is sent or kept from here.
    func forget() {
        gone = true
        side.forget()
    }

    func discard(_ id: String) {
        guard let item = outbox.first(where: { $0.id == id }) else { return }
        outbox.removeAll { $0.id == id }
        // A draft written since then stays as it is, but comments always wait again.
        putBack(draft.isEmpty && quotes.isEmpty ? item.text : "", item.comments)
    }
}

/// Chats stay in memory so going back to one shows it at once.
@MainActor
final class ChatRegistry {
    static let shared = ChatRegistry()
    private var stores: [String: ChatStore] = [:]

    /// Chats with messages still to send, without waiting to be opened.
    func resume(model: AppModel) {
        let all = ChatStore.Unsent.all(.standard)
        ChatStore.Unsent.write(all, .standard) // without what got too old
        for (id, kept) in all where !kept.outbox.isEmpty || kept.side?.ask != nil { _ = store(for: id, model: model) }
    }

    /// A Mac was unpaired: its chats' words go with it.
    func forget(gatewaysExcept kept: Set<String>, saved: UserDefaults = .standard) {
        let all = ChatStore.Unsent.all(saved)
        let left = kept.isEmpty ? [:] : all.filter { $0.value.gateway.map(kept.contains) ?? true }
        guard left.count != all.count else { return }
        for id in all.keys where left[id] == nil {
            stores[id]?.forget()
            stores[id] = nil
        }
        ChatStore.Unsent.write(left, saved)
    }

    func store(for sessionID: String, model: AppModel) -> ChatStore {
        if let store = stores[sessionID] { return store }
        let store = ChatStore(sessionID: sessionID, model: model)
        stores[sessionID] = store
        return store
    }
}
