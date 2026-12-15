import Foundation

/// One turn of a chat.
struct ChatMessage: Codable, Hashable, Identifiable, Sendable {
    struct Step: Codable, Hashable, Sendable {
        var label: String
        var kind: String?
        var detail: String?
        var running: Bool?
        var failed: Bool?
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

    func stop(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/stop", method: "POST"))
    }

    func settle(sessionID: String, _ settled: Bool) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/settle", method: "POST", body: ["settled": settled]))
    }

    /// The chat's next message goes to this model, as the Mac's own picker sets it.
    func setModel(_ modelID: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/model", method: "POST", body: ["model": modelID]))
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
