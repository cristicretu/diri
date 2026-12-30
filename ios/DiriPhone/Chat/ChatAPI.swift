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
            /// Pictures and videos the step showed or made, as paths on the Mac.
            var media: [String]?

            init(
                tool: String? = nil, command: String? = nil, filePath: String? = nil,
                pattern: String? = nil, url: String? = nil, output: String? = nil,
                diff: String? = nil, exitCode: Int? = nil, add: Int? = nil, del: Int? = nil,
                media: [String]? = nil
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
                self.media = media
            }

            private enum CodingKeys: String, CodingKey {
                case tool, command, filePath, pattern, url, output, diff, exitCode, add, del, media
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
                    del: try c.decodeIfPresent(Int.self, forKey: .del),
                    media: try c.decodeIfPresent([String].self, forKey: .media)
                )
            }

            var hasBody: Bool {
                !(command ?? "").isEmpty || !(output ?? "").isEmpty || !(diff ?? "").isEmpty
                    || !(filePath ?? "").isEmpty || !(pattern ?? "").isEmpty || !(url ?? "").isEmpty
                    || exitCode != nil || !(media ?? []).isEmpty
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
        var kind: String?
        var mime: String?

        var isImage: Bool {
            if let kind { return kind == "image" }
            let ext = (name as NSString).pathExtension.lowercased()
            if ext.isEmpty { return url != nil }
            return ["png", "jpg", "jpeg", "gif", "webp", "heic", "svg", "bmp", "avif"].contains(ext)
        }

        var isVideo: Bool {
            if let kind { return kind == "video" }
            let ext = (name as NSString).pathExtension.lowercased()
            return ["mp4", "mov", "m4v", "webm", "mkv"].contains(ext)
        }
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
    /// The turn failed because its agent is signed out, on the Mac itself.
    var signIn: SignInNeed?
    var attachments: [Attachment]?
    var steer: Bool?
    var seq: UInt64?

    var isQueued: Bool { state == "queued" }
    var isSteeringNext: Bool { isQueued && steer == true }
    var isUser: Bool { role == "user" }
    var isStreaming: Bool { state == "streaming" }

    /// The text to show. Empty when it only points at the message's own
    /// pictures ("[Image 1] [Image 2]"): those stand alone, without a bubble.
    var shownText: String {
        let files = attachments ?? []
        guard files.contains(where: { $0.url != nil && $0.isImage }) else { return text }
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

enum SendMode: String, Codable, Hashable, Sendable {
    case queue
    case steer
}

struct SessionFileItem: Codable, Hashable, Identifiable, Sendable {
    var path: String
    var name: String
    var size: Int64
    var kind: String
    var status: String?
    var id: String { path }
}

struct SessionFileList: Codable, Hashable, Sendable {
    var root: String
    var files: [SessionFileItem]
    var truncated: Bool?
}

struct SessionFileInfo: Codable, Hashable, Sendable {
    var path: String
    var name: String
    var size: Int64
    var mime: String
    var kind: String
}

/// The routes a newer Mac adds. Every caller checks its feature list first.
extension DiriClient {
    struct MessagePage: Decodable, Sendable {
        var messages: [ChatMessage]
        var todos: [ChatTodo]?
        var plan: String?
        var planLive: Bool?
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
        case meta(todos: [ChatTodo], plan: String?, planLive: Bool)
        case side(SideChat)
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
                                struct Meta: Decodable { var todos: [ChatTodo]?; var plan: String?; var planLive: Bool? }
                                if let value = try? decoder.decode(Meta.self, from: data) {
                                    continuation.yield(.meta(todos: value.todos ?? [], plan: value.plan, planLive: value.planLive == true))
                                }
                            case "side":
                                if let value = try? decoder.decode(SideChat.self, from: data) { continuation.yield(.side(value)) }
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
    /// retried safely. `mode` steers into the running turn or queues behind it.
    /// `typed` is the part of it a person wrote, where "@" tags an agent.
    func sendMessage(
        _ text: String,
        to sessionID: String,
        id: String,
        mode: SendMode = .queue,
        attachments: [String] = [],
        typed: String? = nil
    ) async throws {
        var body: [String: Any] = ["text": text, "submit": true, "id": id]
        if let typed { body["typed"] = typed }
        if mode != .queue { body["mode"] = mode.rawValue }
        if !attachments.isEmpty { body["attachments"] = attachments }
        _ = try await send(try request("/api/session/\(escape(sessionID))/send", method: "POST", body: body))
    }

    func sendMessage(_ text: String, to sessionID: String, id: String, steer: Bool, attachments: [String] = []) async throws {
        try await sendMessage(text, to: sessionID, id: id, mode: steer ? .steer : .queue, attachments: attachments)
    }

    func unqueue(_ messageID: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/unqueue", method: "POST", body: ["messageId": messageID]))
    }

    func steerQueued(_ messageID: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/steer", method: "POST", body: ["messageId": messageID]))
    }

    func editQueued(_ messageID: String, text: String, sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/edit-queued", method: "POST",
                                       body: ["messageId": messageID, "text": text]))
    }

    // MARK: - Files & media

    private nonisolated static func sessionRoute(_ sessionID: String, _ suffix: String, query: [String: String?] = [:]) -> String {
        let escapedID = sessionID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? sessionID
        var components = URLComponents()
        components.percentEncodedPath = "/api/session/\(escapedID)/\(suffix)"
        let items = query.sorted { $0.key < $1.key }.compactMap { key, value in
            value.map { URLQueryItem(name: key, value: $0) }
        }
        if !items.isEmpty { components.queryItems = items }
        return components.string ?? "/api/session/\(escapedID)/\(suffix)"
    }

    func sessionFiles(sessionID: String, query: String = "", limit: Int = 500) async throws -> SessionFileList {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = Self.sessionRoute(sessionID, "files", query: [
            "q": trimmed.isEmpty ? nil : trimmed,
            "limit": String(limit),
        ])
        return try decode(SessionFileList.self, from: try await send(try request(path)))
    }

    /// `messageID`: the message the path was tapped in, whose folders the Mac
    /// tries when a bare name isn't in the chat's own.
    func sessionFileInfo(sessionID: String, path filePath: String, messageID: String? = nil) async throws -> SessionFileInfo {
        let route = Self.sessionRoute(sessionID, "file/info", query: ["path": filePath, "message": messageID])
        return try decode(SessionFileInfo.self, from: try await send(try request(route)))
    }

    nonisolated func sessionFileRoute(sessionID: String, path filePath: String, messageID: String? = nil) -> String {
        Self.sessionRoute(sessionID, "file", query: ["path": filePath, "message": messageID])
    }

    struct RawFileResponse: Sendable {
        var data: Data
        var mime: String
        var statusCode: Int
        var contentRange: String?
        var totalSize: Int64?
        var version: String?
    }

    /// Which writing of a file an answer holds. An older Mac sends no
    /// ETag, and there its size has to do.
    private nonisolated static func fileVersion(_ http: HTTPURLResponse) -> String? {
        http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "X-Diri-File-Size")
    }

    /// Whether the Mac now has another file at `route` than the one of `version`.
    /// No answer within `limit` counts as no, so what the phone has still opens offline.
    func fileChanged(route: String, since version: String?, limit: Duration = .seconds(4)) async -> Bool {
        // One byte, not HEAD: the Mac refuses HEAD for a file over 8 MB.
        guard var req = try? request(route) else { return false }
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let probe = req
        let session = session
        let now = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                guard let (_, response) = try? await session.data(for: probe),
                      let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else { return nil }
                return Self.fileVersion(http)
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return now != nil && now != version
    }

    /// Reads a file (or byte range) from a session or direct gateway path (e.g. `/api/session/.../attachment/...`).
    func fetchRawFile(route: String, range: String? = nil) async throws -> RawFileResponse {
        var req = try request(route)
        req.timeoutInterval = 120
        if let range, !range.isEmpty { req.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw Failure.malformed }
        guard (200 ... 299).contains(http.statusCode) else {
            throw Failure.http(http.statusCode, parseErrorMessage(data))
        }
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let contentRange = http.value(forHTTPHeaderField: "Content-Range")
        let total = http.value(forHTTPHeaderField: "X-Diri-File-Size").flatMap(Int64.init)
        return RawFileResponse(data: data, mime: mime, statusCode: http.statusCode, contentRange: contentRange, totalSize: total,
                               version: Self.fileVersion(http))
    }

    /// Downloads a potentially large file (such as an MP4 recording) straight to a local temporary file
    /// without buffering the entire payload in memory.
    func downloadFileToDisk(route: String, suggestedExtension ext: String) async throws -> (url: URL, version: String?) {
        var req = try request(route)
        req.timeoutInterval = 180
        let (tempURL, response) = try await session.download(for: req)
        guard let http = response as? HTTPURLResponse else {
            try? FileManager.default.removeItem(at: tempURL)
            throw Failure.malformed
        }
        guard (200 ... 299).contains(http.statusCode) else {
            let errData = (try? Data(contentsOf: tempURL)) ?? Data()
            try? FileManager.default.removeItem(at: tempURL)
            throw Failure.http(http.statusCode, parseErrorMessage(errData))
        }
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("diri-media-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let cleanExt = ext.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let filename = UUID().uuidString + (cleanExt.isEmpty ? "" : ".\(cleanExt)")
        let dest = cacheDir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return (dest, Self.fileVersion(http))
    }

    private func parseErrorMessage(_ data: Data) -> String {
        struct ErrBody: Decodable { var error: String? }
        if let msg = (try? JSONDecoder().decode(ErrBody.self, from: data))?.error, !msg.isEmpty { return msg }
        return "Request failed."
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

    /// Sends a file from disk without reading it into memory. With a name it
    /// can be any file, on a Mac that lists `uploadFiles`; without, a picture.
    func upload(file: URL, name: String?) async throws -> String {
        struct Payload: Decodable { var id: String }
        // Not `queryPath`, which leaves "+": the Mac reads it as a space.
        var upload = try request(name.map { "/api/upload?name=\(escape($0))" } ?? "/api/upload", method: "POST")
        upload.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        upload.timeoutInterval = 120
        // A missing file must not look like a missing Mac.
        guard FileManager.default.isReadableFile(atPath: file.path) else { throw CocoaError(.fileReadNoSuchFile) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: upload, fromFile: file)
        } catch {
            throw Failure.daemonUnreachable(error.localizedDescription)
        }
        return try decode(Payload.self, from: try Self.answer(data, response)).id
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
            var unpricedTokens: Int64?

            var totalTokens: Int64 { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
        }

        struct Provider: Decodable, Identifiable, Sendable {
            var id: String
            var name: String
            var costUsd: Double
            var tokens: Int64
            var turns: Int
            var unpricedTokens: Int64?
        }

        struct ModelRow: Decodable, Identifiable, Sendable {
            var name: String
            var provider: String
            var costUsd: Double
            var tokens: Int64
            var turns: Int
            var unpricedTokens: Int64?
            var id: String { "\(provider):\(name)" }
        }

        struct Day: Decodable, Sendable {
            var dayUnix: Double
            var costUsd: Double
            var tokens: Int64
            var turns: Int
            var unpricedTokens: Int64?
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
    func setModel(_ modelID: String, effort: String? = nil, speed: String? = nil, sessionID: String) async throws {
        var body: [String: Any] = ["model": modelID]
        if let effort, !effort.isEmpty { body["effort"] = effort }
        if let speed, !speed.isEmpty { body["speed"] = speed }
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
        struct Tier: Decodable, Hashable, Identifiable, Sendable {
            var id: String
            var name: String
        }

        var id: String
        var label: String
        var provider: String
        var available: Bool?
        var efforts: [String]?
        var defaultEffort: String?
        var effort: String?
        var tiers: [Tier]?

        /// The `kind` that starts a chat with it. In a chat the model decides
        /// what runs, but the Mac refuses a kind it has no name for, and
        /// "acp" (OpenCode and the like) is none.
        var chatKind: String {
            ["claude": "claude-code", "openai": "codex", "acp": "claude-code"][provider] ?? provider
        }

        var title: ModelTitle { ModelTitle(label, id: id, provider: provider) }

        /// The levels it can run at, or none when there is nothing to choose.
        /// The Mac writes its own default as an empty string.
        var levels: [String] {
            guard let efforts, efforts.count > 1 else { return [] }
            return efforts.map { $0.isEmpty ? "default" : $0 }
        }

        /// The level a chat runs it at, when the chat says `effort`: one that
        /// says none, or "default", runs at the model's own.
        func level(_ effort: String?) -> String? {
            let said = effort.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } ?? defaultEffort ?? "default"
            return levels.contains(said) ? said : nil
        }

        /// What stands beside its name: the level, and a speed other than the standard one.
        static func said(_ effort: String?, _ speed: String?, of model: Model?) -> [String] {
            let level = model.map { $0.level(effort) } ?? effort.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 }
            let fast = speed.flatMap { ["", "default", "unset"].contains($0) ? nil : $0 }
            return [level.map(effortLabel), fast.map { id in model?.tiers?.first { $0.id == id }?.name ?? id.capitalized }].compactMap(\.self)
        }

        static func effortLabel(_ raw: String) -> String {
            switch raw {
            case "none": "Off"
            case "minimal": "Minimal"
            case "low": "Low"
            case "medium": "Medium"
            case "high": "High"
            case "xhigh": "Extra high"
            case "max": "Max"
            case "ultra": "Ultra"
            case "persistent": "Persistent"
            case "default", "": "Default"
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

    // MARK: - Commands and skills

    /// What can be typed as "/command" and ":skill", in a Mac that lists
    /// `skills` among its features.
    struct SkillList: Decodable, Equatable, Sendable {
        struct Command: Decodable, Equatable, Sendable {
            var name: String
            var description: String
            var argumentHint: String?

            private enum CodingKeys: String, CodingKey { case name, description, argumentHint }

            init(name: String, description: String = "", argumentHint: String? = nil) {
                (self.name, self.description, self.argumentHint) = (name, description, argumentHint)
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                self.init(name: try c.decode(String.self, forKey: .name),
                          description: try c.decodeIfPresent(String.self, forKey: .description) ?? "",
                          argumentHint: try c.decodeIfPresent(String.self, forKey: .argumentHint))
            }
        }

        struct Skill: Decodable, Equatable, Sendable {
            var name: String
            var description: String
        }

        var commands: [Command]
        var skills: [Skill]

        private enum CodingKeys: String, CodingKey { case commands, skills }

        init(commands: [Command] = [], skills: [Skill] = []) { (self.commands, self.skills) = (commands, skills) }

        /// A row this build cannot read is left out, not the whole list.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            commands = try c.decodeIfPresent([Lossy<Command>].self, forKey: .commands)?.compactMap(\.value) ?? []
            skills = try c.decodeIfPresent([Lossy<Skill>].self, forKey: .skills)?.compactMap(\.value) ?? []
        }
    }

    /// A skill's instructions, without its front matter.
    struct ExpandedSkill: Decodable, Equatable, Sendable {
        var name: String
        var body: String
    }

    func skills(sessionID: String, model: String? = nil) async throws -> SkillList {
        try decode(SkillList.self, from: try await send(try request(
            skillsPath("/api/session/\(escape(sessionID))/skills", [("model", model)])
        )))
    }

    /// For a chat that has not started yet.
    func skills(cwd: String?, model: String?, agent: String?) async throws -> SkillList {
        try decode(SkillList.self, from: try await send(try request(
            skillsPath("/api/skills", [("agent", agent), ("cwd", cwd), ("model", model)])
        )))
    }

    func expandSkill(_ name: String, sessionID: String) async throws -> ExpandedSkill {
        try decode(ExpandedSkill.self, from: try await send(try request(
            "/api/session/\(escape(sessionID))/skills/expand", method: "POST", body: ["name": name]
        )))
    }

    func expandSkill(_ name: String, cwd: String?) async throws -> ExpandedSkill {
        try decode(ExpandedSkill.self, from: try await send(try request(
            "/api/skills/expand", method: "POST", body: ["name": name, "cwd": cwd ?? ""]
        )))
    }

    /// Not `queryPath`: it would escape an escaped id again, and leaves "+",
    /// which the Mac reads as a space.
    private func skillsPath(_ path: String, _ values: [(String, String?)]) -> String {
        let query = values.compactMap { key, value in value.flatMap { $0.isEmpty ? nil : "\(key)=\(escape($0))" } }
        return query.isEmpty ? path : path + "?" + query.joined(separator: "&")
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
