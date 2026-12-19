import Foundation

/// One turn of a chat.
struct ChatMessage: Codable, Hashable, Identifiable, Sendable {
    struct Step: Codable, Hashable, Sendable {
        struct Detail: Codable, Hashable, Sendable {
            var tool: String?
            var command: String?
            var filePath: String?
            var pattern: String?
            var url: String?
            var output: String?
            var diff: String?
            var exitCode: Int?
            var add: Int?
            var del: Int?

            init(
                tool: String? = nil, command: String? = nil, filePath: String? = nil,
                pattern: String? = nil, url: String? = nil, output: String? = nil,
                diff: String? = nil, exitCode: Int? = nil, add: Int? = nil, del: Int? = nil
            ) {
                self.tool = tool
                self.command = command
                self.filePath = filePath
                self.pattern = pattern
                self.url = url
                self.output = output
                self.diff = diff
                self.exitCode = exitCode
                self.add = add
                self.del = del
            }

            private enum CodingKeys: String, CodingKey {
                case tool, command, filePath, pattern, url, output, diff, exitCode, add, del
            }

            init(from decoder: Decoder) throws {
                if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
                    self.init(output: text)
                    return
                }
                let c = try decoder.container(keyedBy: CodingKeys.self)
                self.init(
                    tool: try c.decodeIfPresent(String.self, forKey: .tool),
                    command: try c.decodeIfPresent(String.self, forKey: .command),
                    filePath: try c.decodeIfPresent(String.self, forKey: .filePath),
                    pattern: try c.decodeIfPresent(String.self, forKey: .pattern),
                    url: try c.decodeIfPresent(String.self, forKey: .url),
                    output: try c.decodeIfPresent(String.self, forKey: .output),
                    diff: try c.decodeIfPresent(String.self, forKey: .diff),
                    exitCode: try c.decodeIfPresent(Int.self, forKey: .exitCode),
                    add: try c.decodeIfPresent(Int.self, forKey: .add),
                    del: try c.decodeIfPresent(Int.self, forKey: .del)
                )
            }

            var hasBody: Bool {
                !(command ?? "").isEmpty || !(output ?? "").isEmpty || !(diff ?? "").isEmpty
                    || !(filePath ?? "").isEmpty || !(pattern ?? "").isEmpty || !(url ?? "").isEmpty
                    || exitCode != nil
            }
        }

        struct Subagent: Codable, Hashable, Sendable {
            var status: String
            var type: String?
            var durationMs: String?
            var steps: [String]?
            var report: String?
        }

        var label: String
        var kind: String?
        var detail: Detail?
        var subagent: Subagent?
        var running: Bool?
        var failed: Bool?

        var isInspectable: Bool {
            detail?.hasBody == true || subagent != nil
        }
    }

    struct Asked: Codable, Hashable, Sendable {
        var question: String
        var answer: String
        var denied: Bool?
    }

    struct Attachment: Codable, Hashable, Sendable {
        var name: String
        var url: String?
    }

    var id: String
    var role: String
    var text: String
    var model: String?
    var steps: [Step]?
    var asked: [Asked]?
    var startedAt: Double?
    var workedSeconds: Double?
    var state: String?
    var error: String?
    var attachments: [Attachment]?
    var seq: UInt64?

    var isQueued: Bool { state == "queued" }
    var isUser: Bool { role == "user" }
    var isStreaming: Bool { state == "streaming" }

    /// The text to show. Empty when it only points at the message's own
    /// pictures ("[Image 1] [Image 2]"): those stand alone, without a bubble.
    var shownText: String {
        let files = attachments ?? []
        guard files.contains(where: { $0.url != nil }) else { return text }
        let rest = text.replacing(#/\[Image ([1-9][0-9]{0,3})\]/#) { match in
            guard let number = Int(match.1), number <= files.count, files[number - 1].url != nil else { return String(match.0) }
            return ""
        }
        return rest.allSatisfy(\.isWhitespace) ? "" : text
    }
}

struct ChatTodo: Codable, Hashable, Sendable {
    var text: String
    var activeForm: String?
    var status: String

    var isCompleted: Bool { status == "completed" }
    var isInProgress: Bool { status == "in_progress" }
    var displayLabel: String {
        if isInProgress, let activeForm, !activeForm.isEmpty { return activeForm }
        return text
    }
}

struct FileChange: Codable, Hashable, Identifiable, Sendable {
    var path: String
    var oldPath: String?
    var status: String
    var added: Int
    var removed: Int
    var binary: Bool?
    var id: String { path }
}

enum ApprovalDecision: String, Sendable { case allow, always, deny }

/// The routes a newer Mac adds. Every caller checks its feature list first.
extension DiriClient {
    struct MessagePage: Decodable, Sendable {
        var messages: [ChatMessage]
        var todos: [ChatTodo]?
        var plan: String?
        var hasMore: Bool?
        var seq: UInt64?
    }

    func messages(sessionID: String, before: String? = nil) async throws -> MessagePage {
        var path = "/api/session/\(escape(sessionID))/messages?limit=40"
        if let before { path += "&before=\(escape(before))" }
        return try decode(MessagePage.self, from: try await send(try request(path)))
    }

    enum ChatEvent: Sendable {
        case message(ChatMessage)
        case removed(String)
        case session(SessionRecord)
        case meta(todos: [ChatTodo], plan: String?)
        case reset
    }

    /// Ends when the connection drops; the caller refetches and resubscribes.
    func messageStream(sessionID: String, after: UInt64) -> AsyncStream<ChatEvent> {
        AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                do {
                    var request = try request("/api/session/\(escape(sessionID))/messages/stream?after=\(after)")
                    request.timeoutInterval = 40
                    let (bytes, response) = try await session.bytes(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { return }
                    var parser = SSEParser()
                    let decoder = JSONDecoder()
                    for try await line in bytes.lines {
                        if Task.isCancelled { return }
                        for event in parser.feed(line) {
                            let data = Data(event.data.utf8)
                            switch event.name {
                            case "message":
                                if let value = try? decoder.decode(ChatMessage.self, from: data) { continuation.yield(.message(value)) }
                            case "session":
                                if let value = try? decoder.decode(SessionRecord.self, from: data) { continuation.yield(.session(value)) }
                            case "removed":
                                struct Removed: Decodable { var id: String }
                                if let value = try? decoder.decode(Removed.self, from: data) { continuation.yield(.removed(value.id)) }
                            case "meta":
                                struct Meta: Decodable { var todos: [ChatTodo]?; var plan: String? }
                                if let value = try? decoder.decode(Meta.self, from: data) {
                                    continuation.yield(.meta(todos: value.todos ?? [], plan: value.plan))
                                }
                            case "reset":
                                continuation.yield(.reset)
                            default: break
                            }
                        }
                    }
                } catch {
                    // Dropped; the caller reconnects.
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// With `sendOnce` the Mac delivers each id once, so a lost reply can be
    /// retried safely. `steer` reaches the running turn instead of waiting.
    func sendMessage(_ text: String, to sessionID: String, id: String, steer: Bool = false, attachments: [String] = []) async throws {
        var body: [String: Any] = ["text": text, "submit": true, "id": id]
        if steer { body["mode"] = "steer" }
        if !attachments.isEmpty { body["attachments"] = attachments }
        _ = try await send(try request("/api/session/\(escape(sessionID))/send", method: "POST", body: body))
    }

    func unqueue(_ messageID: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/unqueue", method: "POST", body: ["messageId": messageID]))
    }

    /// Takes a JPEG and answers with the id `send` and `spawn` attach.
    func upload(_ jpeg: Data) async throws -> String {
        struct Payload: Decodable { var id: String }
        var upload = try request("/api/upload", method: "POST")
        upload.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        upload.timeoutInterval = 120
        upload.httpBody = jpeg
        return try decode(Payload.self, from: try await send(upload)).id
    }

    func picture(_ path: String) async throws -> Data {
        try await send(try request(path))
    }

    func decide(_ decision: ApprovalDecision, approval: String, note: String? = nil, sessionID: String) async throws {
        var body: [String: Any] = ["id": approval, "decision": decision.rawValue]
        if let note { body["message"] = note }
        _ = try await send(try request("/api/session/\(escape(sessionID))/approval", method: "POST", body: body))
    }

    func dismiss(ask: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/answer", method: "POST", body: ["id": ask, "dismiss": true]))
    }

    func answer(ask: String, answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        let list: [[String: Any]] = answers.map { answer in
            var item: [String: Any] = ["question": answer.question, "labels": answer.labels]
            if let text = answer.text { item["text"] = text }
            return item
        }
        _ = try await send(try request("/api/session/\(escape(sessionID))/answer", method: "POST",
                                       body: ["id": ask, "answers": list]))
    }

    /// However the agent that asked is answered.
    func answer(_ ask: AgentAsk, _ answers: [(question: String, labels: [String], text: String?)], sessionID: String) async throws {
        guard ask.isTerminalMenu else { return try await answer(ask: ask.id, answers: answers, sessionID: sessionID) }
        guard let label = answers.first?.labels.first,
              let index = ask.questions.first?.options.firstIndex(where: { $0.label == label }) else { return }
        try await input(Array(String(index + 1).utf8), to: sessionID, batchID: UUID().uuidString)
    }

    func stop(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/stop", method: "POST"))
    }

    func plan(_ action: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/plan", method: "POST", body: ["action": action]))
    }

    func settle(sessionID: String, _ settled: Bool) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/settle", method: "POST", body: ["settled": settled]))
    }

    func pin(_ pinned: Bool, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/pin", method: "POST", body: ["pinned": pinned]))
    }

    func rename(_ title: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/rename", method: "POST", body: ["title": title]))
    }

    func markUnread(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/unread", method: "POST"))
    }

    func snooze(until unixSeconds: Int64, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/snooze", method: "POST", body: ["until": unixSeconds]))
    }

    func setPermission(_ mode: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/permission", method: "POST", body: ["mode": mode]))
    }

    struct UsageSummary: Decodable, Sendable {
        struct Today: Decodable, Sendable {
            var costUsd: Double
            var inputTokens: Int64
            var outputTokens: Int64
            var cacheReadTokens: Int64
            var cacheWriteTokens: Int64
            var turns: Int
            var cacheSavingsUsd: Double

            var totalTokens: Int64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
        }

        struct Provider: Decodable, Identifiable, Sendable {
            var id: String
            var name: String
            var costUsd: Double
            var tokens: Int64
            var turns: Int
        }

        struct ModelRow: Decodable, Identifiable, Sendable {
            var name: String
            var provider: String
            var costUsd: Double
            var tokens: Int64
            var turns: Int
            var id: String { "\(provider):\(name)" }
        }

        struct Day: Decodable, Sendable {
            var dayUnix: Double
            var costUsd: Double
            var tokens: Int64
            var turns: Int
        }

        var today: Today
        var providers: [Provider]
        var models: [ModelRow]
        var days: [Day]
    }

    func usage() async throws -> UsageSummary {
        try decode(UsageSummary.self, from: try await send(try request("/api/usage")))
    }

    /// The chat's next message goes to this model, as the Mac's own picker sets it.
    func setModel(_ modelID: String, effort: String? = nil, sessionID: String) async throws {
        var body: [String: Any] = ["model": modelID]
        if let effort, !effort.isEmpty { body["effort"] = effort }
        _ = try await send(try request("/api/session/\(escape(sessionID))/model", method: "POST", body: body))
    }

    func changedFiles(sessionID: String) async throws -> [FileChange] {
        struct Payload: Decodable { var files: [FileChange] }
        return try decode(Payload.self, from: try await send(try request("/api/session/\(escape(sessionID))/changes?scope=all"))).files
    }

    func patch(sessionID: String, path: String, oldPath: String? = nil) async throws -> String {
        struct Payload: Decodable { var patch: String }
        var url = "/api/session/\(escape(sessionID))/changes/file?scope=all&path=\(escape(path))"
        if let oldPath { url += "&oldPath=\(escape(oldPath))" }
        return try decode(Payload.self, from: try await send(try request(url))).patch
    }

    struct Model: Decodable, Hashable, Identifiable, Sendable {
        var id: String
        var label: String
        var provider: String
        var available: Bool?
        var efforts: [String]?
        var defaultEffort: String?
        var effort: String?

        static func effortLabel(_ raw: String) -> String {
            switch raw {
            case "minimal": "Minimal"
            case "low": "Low"
            case "medium": "Medium"
            case "high": "High"
            case "xhigh": "Extra high"
            case "max": "Max"
            case "ultra": "Ultra"
            case "persistent": "Persistent"
            case "default": "Default"
            default: raw.capitalized
            }
        }
    }

    struct ModelList: Decodable, Sendable {
        var models: [Model]
        var `default`: String?
    }

    func models() async throws -> ModelList {
        try decode(ModelList.self, from: try await send(try request("/api/models")))
    }

    // MARK: - Session history (⌘Y)

    struct HistoryItem: Decodable, Hashable, Sendable {
        var key: String
        var sid: String?
        var kind: String
        var origin: String
        var agent: String
        var section: String
        var action: String
        var altAction: String?
        var title: String
        var project: String?
        var cwd: String?
        var ts: Double
        var archived: Bool
        var closed: Bool
        var working: Bool
        var resumable: Bool
        var highlights: [[Int]]?
    }

    struct HistoryList: Decodable, Sendable {
        var items: [HistoryItem]
        var total: Int
    }

    func history(query: String = "", limit: Int = 200) async throws -> HistoryList {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = queryPath("/api/history", [
            "q": trimmed.isEmpty ? nil : trimmed,
            "limit": String(limit),
        ])
        return try decode(HistoryList.self, from: try await send(try request(path)))
    }

    func openHistory(key: String, kind: String, mode: String = "default") async throws -> SessionRecord {
        let body: [String: Any] = ["key": key, "kind": kind, "mode": mode]
        return try decode(
            SessionRecord.self,
            from: try await send(try request("/api/history/open", method: "POST", body: body))
        )
    }

    // MARK: - Quick folders (⌘P)

    struct FolderItem: Decodable, Hashable, Sendable {
        var name: String
        var path: String
        var displayPath: String
        var section: String
        var git: Bool
        var projectID: String?
        var highlights: [[Int]]?
    }

    struct FolderList: Decodable, Sendable {
        var indexing: Bool
        var items: [FolderItem]
    }

    struct OpenedFolder: Decodable, Equatable, Sendable {
        var path: String
        var projectID: String?
        var name: String
    }

    func folders(query: String = "", limit: Int = 40) async throws -> FolderList {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = queryPath("/api/folders", [
            "q": trimmed.isEmpty ? nil : trimmed,
            "limit": String(limit),
        ])
        return try decode(FolderList.self, from: try await send(try request(path)))
    }

    func openFolder(path: String) async throws -> OpenedFolder {
        try decode(
            OpenedFolder.self,
            from: try await send(try request("/api/folders/open", method: "POST", body: ["path": path]))
        )
    }
}
