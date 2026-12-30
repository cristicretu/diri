import Foundation

extension DiriClient {
    /// What "@" and a few letters find on the Mac, best first
    /// (`phone_mentions.odin`).
    struct MentionList: Decodable, Equatable, Sendable {
        struct Item: Decodable, Equatable, Sendable {
            enum Kind: String, Decodable, Sendable { case agent, folder, file }
            var kind: Kind
            /// An agent's, with its "@".
            var name: String?
            var detail: String?
            var provider: String?
            /// Of a file or folder, from the session's own folder. A folder's ends in "/".
            var path: String?
        }

        var items: [Item]
        /// The Mac is still reading the folder: asking again finds more.
        var indexing: Bool

        private enum CodingKeys: String, CodingKey { case items, indexing }

        init(items: [Item], indexing: Bool = false) { (self.items, self.indexing) = (items, indexing) }

        /// A kind this build doesn't know is left out, not the whole list.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            items = try c.decode([Lossy<Item>].self, forKey: .items).compactMap(\.value)
            indexing = try c.decodeIfPresent(Bool.self, forKey: .indexing) ?? false
        }
    }

    func mentions(_ query: String, sessionID: String) async throws -> MentionList {
        try decode(MentionList.self, from: try await send(try request("/api/session/\(escape(sessionID))/mentions?q=\(escape(query))")))
    }

    /// For a chat that has not started yet.
    func mentions(_ query: String, cwd: String) async throws -> MentionList {
        try decode(MentionList.self, from: try await send(try request("/api/mentions?cwd=\(escape(cwd))&q=\(escape(query))")))
    }
}

extension CompletionItem {
    /// Named by its last part, over the folder it is in.
    init?(_ item: DiriClient.MentionList.Item) {
        switch item.kind {
        case .agent:
            guard let name = item.name, name.hasPrefix("@"), name.count > 1 else { return nil }
            self.init(kind: .mention, name: String(name.dropFirst()), hint: nil, detail: item.detail ?? "",
                      label: name, icon: .agent(item.provider ?? ""))
        case .file, .folder:
            guard let path = item.path, !path.isEmpty else { return nil }
            let parts = path as NSString, folder = item.kind == .folder
            self.init(kind: .mention, name: path, hint: nil, detail: parts.deletingLastPathComponent,
                      label: parts.lastPathComponent + (folder ? "/" : ""), icon: folder ? .folder : .file)
        }
    }
}

/// The Mac's answers for the "@" word being typed. A repository can hold
/// hundreds of thousands of files, so the Mac does the looking, one question
/// at a time, and what it said for fewer letters fills in until it answers.
@MainActor
final class MentionFinder {
    var ask: ((String) async throws -> DiriClient.MentionList)? { didSet { forget() } }
    var onFound: () -> Void = {}
    /// Before asking again while the Mac still reads the folder.
    var pause: Duration = .milliseconds(400)

    private var found: [String: [CompletionItem]] = [:]
    private var unfinished: Set<String> = []
    private var wanted: String?
    private var asking: Task<Void, Never>?

    /// The word ended. Files change, so the next one starts from nothing.
    func forget() {
        asking?.cancel()
        asking = nil
        wanted = nil
        found = [:]
        unfinished = []
    }

    func want(_ query: String) {
        guard wanted != query else { return }
        wanted = query
        next()
    }

    /// What is known for `query` now.
    func items(_ query: String) -> [CompletionItem] {
        if let exact = found[query] { return exact }
        var shorter = query
        while !shorter.isEmpty {
            shorter.removeLast()
            guard let some = found[shorter] else { continue }
            return some.filter { CompletionMatch.score(query, in: $0.name) != nil }
        }
        return []
    }

    private func next() {
        guard asking == nil, let ask, let query = wanted, found[query] == nil || unfinished.contains(query) else { return }
        let again = unfinished.contains(query), pause = pause
        asking = Task { [weak self] in
            if again { try? await Task.sleep(for: pause) }
            // Without an answer there is nothing new to offer; the next letter asks again.
            let list = Task.isCancelled ? nil : try? await ask(query)
            guard let self, !Task.isCancelled else { return }
            asking = nil
            if let list {
                found[query] = list.items.compactMap(CompletionItem.init)
                if list.indexing { unfinished.insert(query) } else { unfinished.remove(query) }
                onFound()
            } else if wanted == query {
                wanted = nil
                return
            }
            next()
        }
    }
}
