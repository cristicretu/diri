import Foundation

/// Talks to `diri-web`, which is a frontend on a `dirijord` control socket.
///
/// The phone deliberately does not speak the daemon's NDJSON protocol itself.
/// That protocol assumes a unix socket, a persistent connection and an event
/// cursor — all things a phone loses every time it changes cell tower. HTTP
/// against `diri-web` is stateless per request, so a reconnect is just the next
/// request succeeding.
actor DiriClient {
    struct Endpoint: Codable, Equatable, Sendable {
        var baseURL: URL
        var token: String

        /// Parses an enrolment link — `http://forge:7380/?token=…` — which is
        /// exactly what `diri-web url` prints, so the whole setup is one paste.
        init?(enrolmentURL: String) {
            let trimmed = enrolmentURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard var components = URLComponents(string: trimmed),
                  ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil,
                  components.fragment == nil,
                  components.queryItems?.filter({ $0.name == "token" }).count == 1
            else { return nil }
            let token = components.queryItems?.first { $0.name == "token" }?.value
            guard let token, !token.isEmpty else { return nil }
            components.queryItems = nil
            components.query = nil
            components.path = ""
            guard let baseURL = components.url else { return nil }
            self.baseURL = baseURL
            self.token = token
        }

        /// The enrolment link for an address typed by hand. `code` is the
        /// Mac's code, or the whole link it came in: only its token is used.
        static func enrolmentLink(address: String, code: String) -> String? {
            let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
            let token = code.contains("://") ? Endpoint(enrolmentURL: code)?.token : code
            guard let base = base(typed: address), var components = URLComponents(string: base),
                  let token, !token.isEmpty, !token.contains(where: \.isWhitespace)
            else { return nil }
            components.queryItems = [URLQueryItem(name: "token", value: token)]
            guard let link = components.string, Endpoint(enrolmentURL: link) != nil else { return nil }
            return link
        }

        /// A typed address as a URL. The Mac's rules (`phone_address_parse` in
        /// `phone_net.odin`): a name or IPv4 address, a port from 1 to 65535,
        /// and nothing that on this device means the device itself.
        static func base(typed: String) -> String? {
            var rest = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var scheme = "http"
            if let range = rest.range(of: "://") {
                scheme = String(rest[..<range.lowerBound])
                guard ["http", "https"].contains(scheme) else { return nil }
                rest = String(rest[range.upperBound...])
            }
            if rest.hasSuffix("/") { rest.removeLast() }
            func number(_ text: Substring, max: Int) -> Int? {
                guard (1...5).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(text), value <= max else { return nil }
                return value
            }
            var port = scheme == "https" ? 443 : 7380
            if let colon = rest.firstIndex(of: ":") {
                guard let typed = number(rest[rest.index(after: colon)...], max: 65535), typed > 0 else { return nil }
                port = typed
                rest = String(rest[..<colon])
            }
            let labels = rest.split(separator: ".", omittingEmptySubsequences: false)
            guard rest.utf8.count <= 253, let last = labels.last, last != "localhost",
                  labels.allSatisfy({ label in
                      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                          && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
                  })
            else { return nil }
            if last.first?.isNumber == true { // no name ends in a number: an IPv4 address, or a mistyped one
                let parts = labels.compactMap { number($0, max: 255) }
                guard labels.count == 4, parts.count == 4, parts[0] != 127, parts != [0, 0, 0, 0] else { return nil }
            }
            return scheme == "https" && port == 443 ? "https://\(rest)" : "\(scheme)://\(rest):\(port)"
        }

        init(baseURL: URL, token: String) {
            self.baseURL = baseURL
            self.token = token
        }
    }

    enum Failure: LocalizedError {
        case unauthorized
        case daemonUnreachable(String)
        case http(Int, String)
        /// `409`, with the body: the caller decides what the current state is.
        case conflict(Data)
        case malformed

        var errorDescription: String? {
            switch self {
            case .unauthorized: "That token was not accepted."
            case let .daemonUnreachable(detail): "The daemon is not reachable: \(detail)"
            case let .http(code, message): message.isEmpty ? "HTTP \(code)" : message
            case .conflict: sentence ?? "It changed on your Mac."
            case .malformed: "The response could not be read."
            }
        }

        /// The Mac's own words for why it said no, shown as they are.
        var sentence: String? {
            switch self {
            case let .conflict(data): Self.sentence(in: data)
            case let .http(_, message): message.isEmpty ? nil : message
            default: nil
            }
        }

        /// Someone answered on the Mac first: the list shows it, so there is
        /// nothing to say.
        var isAlreadyAnswered: Bool {
            if case .conflict = self { return sentence == "already answered" }
            return false
        }

        static func sentence(in body: Data) -> String? {
            let text = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? String
            return text?.isEmpty == false ? text : nil
        }
    }

    let endpoint: Endpoint
    let session: URLSession

    /// Enrollment must fail promptly with actionable setup guidance. Normal
    /// session traffic can wait across network changes; a first-time pairing
    /// must not inherit URLSession's multi-day resource timeout.
    static func pairingConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Health probes decide failover, so a silent host must cost seconds, not
    /// the minutes `waitsForConnectivity` would spend on it.
    static func probeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 4
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// `configuration` exists so tests can install a stub `URLProtocol`. The
    /// requests this builds are a contract with `diri-web` — a wrong path or a
    /// missing header fails identically to the daemon being down, which is the
    /// kind of bug that gets misdiagnosed for an hour.
    init(endpoint: Endpoint, configuration: URLSessionConfiguration? = nil) {
        self.endpoint = endpoint
        let configuration = configuration ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            // A phone on a tailnet reconnects constantly; waiting for
            // connectivity beats surfacing a failure the user can do nothing
            // about.
            configuration.waitsForConnectivity = true
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            return configuration
        }()
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    // MARK: - Requests

    func request(_ path: String, method: String = "GET", body: [String: Any]? = nil) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: endpoint.baseURL) else {
            throw Failure.malformed
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if path == "/api/spawn" { request.timeoutInterval = 330 }
        request.setValue(endpoint.token, forHTTPHeaderField: "X-Diri-Token")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    func send(_ request: URLRequest) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw Failure.daemonUnreachable(error.localizedDescription)
        }
        return try Self.answer(data, response)
    }

    static func answer(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else { throw Failure.malformed }
        switch http.statusCode {
        case 200 ..< 300:
            return data
        case 401:
            throw Failure.unauthorized
        case 409:
            throw Failure.conflict(data)
        default:
            throw Failure.http(http.statusCode, Failure.sentence(in: data) ?? "")
        }
    }

    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw Failure.malformed
        }
    }

    // MARK: - API

    struct SessionsResponse: Decodable {
        var host: String
        var sessions: [SessionRecord]
        /// Absent on older `diri-web` builds, in which case group headers fall
        /// back to a name derived from the path.
        var projects: [Project]?
        /// The Mac sidebar's order. Absent from a gateway with no Mac app
        /// behind it, which then orders the way the Mac would by default.
        var sidebar: SidebarLayout?
        /// Absent until someone makes one on the Mac.
        var spaces: [Space]?
        var implicitSpace: Space?

        init(host: String, sessions: [SessionRecord], projects: [Project]? = nil, sidebar: SidebarLayout? = nil, spaces: [Space]? = nil) {
            self.host = host
            self.sessions = sessions
            self.projects = projects
            self.sidebar = sidebar
            self.spaces = spaces
        }

        private enum CodingKeys: String, CodingKey { case host, sessions, projects, sidebar, spaces, implicitSpace }

        /// A row this build cannot read is left out, not the whole list: one
        /// odd session from a newer Mac must not empty the sidebar.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
            sessions = try container.decode([Lossy<SessionRecord>].self, forKey: .sessions).compactMap(\.value)
            projects = try container.decodeIfPresent([Lossy<Project>].self, forKey: .projects)?.compactMap(\.value)
            sidebar = try? container.decodeIfPresent(SidebarLayout.self, forKey: .sidebar)
            implicitSpace = try? container.decodeIfPresent(Space.self, forKey: .implicitSpace)
            spaces = (try? container.decodeIfPresent([Lossy<Space>].self, forKey: .spaces))?.compactMap(\.value)
        }

        /// Changes, adds or removes one event's row; false when the event does
        /// not carry everything the list would. `row` gets a row that only
        /// changed: every other row is where it was.
        mutating func apply(_ event: ServerEvent, changed row: inout SessionRecord?) -> Bool {
            struct Change: Decodable {
                struct Params: Decodable { var session: SessionRecord?; var sessionID: String? }
                var params: Params
            }
            guard ["session.created", "session.updated", "session.removed"].contains(event.name),
                  let change = try? JSONDecoder().decode(Change.self, from: Data(event.data.utf8)).params
            else { return false }
            if event.name == "session.removed" {
                guard let id = change.sessionID else { return false }
                sessions.removeAll { $0.id == id }
                return true
            }
            guard let session = change.session, session.origin == .odin,
                  projects?.contains(where: { $0.id == session.projectID }) != false else { return false }
            if let index = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[index] = session
                row = session
            } else {
                sessions.append(session)
            }
            return true
        }
    }

    /// `diri_web::SidebarLayout` — the order the Mac draws, not its raw
    /// preferences, so the phone cannot drift from it.
    struct SidebarLayout: Decodable, Equatable, Sendable {
        var projectOrder: [String]
    }

    // MARK: - Notes

    struct Note: Decodable, Equatable, Sendable {
        var noteId: String
        var title: String
        /// The title as a leading `# ` line, then the body. No front matter.
        var markdown: String
        /// Fingerprint of the file as loaded; a save sends it back.
        var version: String
    }

    /// Puts a note written on this phone on the Mac, as `note-<id>`. Asking
    /// twice makes one note.
    func spawnNote(id: String, folder: String?, markdown: String) async throws -> SessionRecord {
        let body: [String: Any] = ["kind": AgentKind.note.id, "id": id, "cwd": folder ?? "", "markdown": markdown]
        return try decode(SessionRecord.self, from: try await send(try request("/api/spawn", method: "POST", body: body)))
    }

    func projectIcon(_ id: String) async throws -> Data {
        try await send(try request("/api/project/icon?id=\(escape(id))"))
    }

    enum NoteSave: Equatable, Sendable {
        case saved(version: String)
        /// The Mac (or an agent) changed the note since it was loaded.
        case conflict(Note)
    }

    func note(sessionID: String) async throws -> Note {
        try decode(Note.self, from: try await send(try request("/api/session/\(escape(sessionID))/note")))
    }

    func saveNote(sessionID: String, markdown: String, version: String) async throws -> NoteSave {
        let request = try request(
            "/api/session/\(escape(sessionID))/note", method: "PUT",
            body: ["markdown": markdown, "version": version]
        )
        do {
            struct Saved: Decodable { var version: String }
            return .saved(version: try decode(Saved.self, from: try await send(request)).version)
        } catch let Failure.conflict(data) {
            return .conflict(try decode(Note.self, from: data))
        }
    }

    func sessions() async throws -> SessionsResponse {
        try decode(SessionsResponse.self, from: try await send(try request("/api/sessions")))
    }

    struct Health: Decodable {
        var ok: Bool
        var host: String
        var daemon: String
        /// What this Mac can do beyond the first API. Absent on Diri 1.0.
        var features: [String]?
    }

    func health() async throws -> Health {
        try decode(Health.self, from: try await send(try request("/api/health")))
    }

    struct Screen: Decodable {
        var text: String
        var cols: Int
        var rows: Int
    }

    func screen(sessionID: String) async throws -> Screen {
        let path = "/api/session/\(escape(sessionID))/screen"
        return try decode(Screen.self, from: try await send(try request(path)))
    }

    struct Diff: Decodable, Sendable {
        var patch: String
        var repoRoot: String
        var truncated: Bool
    }

    func diff(sessionID: String) async throws -> Diff {
        try decode(Diff.self, from: try await send(try request("/api/session/\(escape(sessionID))/diff")))
    }

    struct AgentReadiness: Decodable {
        struct Item: Decodable {
            var kind: AgentKind
            var binary: String?
            var path: String?
        }

        var agents: [Item]
    }

    func agents(host: String? = nil) async throws -> [AgentReadiness.Item] {
        let payload = try decode(
            AgentReadiness.self, from: try await send(try request(queryPath("/api/agents", ["host": host])))
        )
        // `path` is set only when the daemon actually found the binary, so this
        // offers what this host can really start rather than the whole catalog.
        return payload.agents.filter { $0.path != nil || $0.kind.id == "shell" }
    }

    struct Host: Decodable, Identifiable, Sendable {
        var id: String
        var name: String
        var defaultCwd: String?
    }

    func hosts() async throws -> [Host] {
        struct Payload: Decodable { var hosts: [Host] }
        return try decode(Payload.self, from: try await send(try request("/api/hosts"))).hosts
    }

    struct DirectoryListing: Decodable, Sendable {
        struct Entry: Decodable, Identifiable, Sendable {
            var name: String
            var path: String
            var id: String { path }
        }
        var path: String
        var parent: String?
        var entries: [Entry]
        var truncated: Bool
    }

    func directories(host: String?, path: String) async throws -> DirectoryListing {
        try decode(DirectoryListing.self, from: try await send(try request(
            queryPath("/api/directories", ["host": host, "path": path])
        )))
    }

    func queryPath(_ path: String, _ values: [String: String?]) -> String {
        var components = URLComponents()
        components.path = path
        components.queryItems = values.sorted { $0.key < $1.key }.compactMap { key, value in
            value.map { URLQueryItem(name: key, value: $0) }
        }
        return components.string ?? path
    }

    /// `paste` asks a terminal to take it in one piece, or say that it can't.
    func send(text: String, to sessionID: String, submit: Bool = true, paste: Bool = false) async throws {
        let path = "/api/session/\(escape(sessionID))/send"
        var body: [String: Any] = ["text": text, "submit": submit]
        if paste { body["paste"] = true }
        _ = try await send(try request(path, method: "POST", body: body))
    }

    func send(key: TerminalKey, to sessionID: String) async throws {
        let path = "/api/session/\(escape(sessionID))/key"
        _ = try await send(try request(path, method: "POST", body: ["key": key.wireName]))
    }

    func kill(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/kill", method: "POST"))
    }

    func markSeen(sessionID: String) async throws {
        _ = try await send(try request("/api/session/\(escape(sessionID))/seen", method: "POST"))
    }

    /// What Odin understands on top of the first spawn call; an older Mac
    /// ignores it.
    struct StartOptions: Sendable {
        var spaceID: String?
        var surface: String?
        var model: String?
        var effort: String?
        var permission: String?
        var id: String?
        var attachments: [String] = []
    }

    func spawn(kind: String, cwd: String, prompt: String?, host: String? = nil,
               worktree: Bool = false, branch: String? = nil, base: String? = nil,
               title: String? = nil, start: StartOptions = .init()) async throws -> SessionRecord {
        var body: [String: Any] = ["kind": kind, "cwd": cwd]
        if let space = start.spaceID { body["spaceID"] = space }
        if let surface = start.surface { body["surface"] = surface }
        if let model = start.model { body["model"] = model }
        if let effort = start.effort, !effort.isEmpty { body["effort"] = effort }
        if let permission = start.permission { body["permMode"] = permission }
        if let id = start.id { body["id"] = id }
        if !start.attachments.isEmpty { body["attachments"] = start.attachments }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { body["title"] = title }
        if let host { body["host"] = host }
        if worktree {
            body["worktree"] = true
            body["base"] = base ?? "main"
            if let branch, !branch.isEmpty { body["branch"] = branch }
        }
        if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["prompt"] = prompt
        }
        return try decode(
            SessionRecord.self, from: try await send(try request("/api/spawn", method: "POST", body: body))
        )
    }

    // MARK: - Conversation as text

    struct Turn: Codable, Equatable, Sendable {
        var role: String
        var text: String
        var turn: Int?

        var isAgent: Bool { role == "agent" }
    }

    /// Oldest-first conversation turns.
    func transcript(sessionID: String, limit: Int = 20) async throws -> [Turn] {
        struct Payload: Decodable { var turns: [Turn] }
        // Not `queryPath`: URLComponents would percent-encode the already
        // escaped id a second time.
        let path = "/api/session/\(escape(sessionID))/transcript?limit=\(limit)"
        return try decode(Payload.self, from: try await send(try request(path))).turns
    }

    // MARK: - Events

    struct ServerEvent: Equatable, Sendable {
        var name: String
        var data: String
    }

    /// Server-sent events.
    ///
    /// The list treats every event as *refetch*: applying deltas would risk
    /// leaving it subtly wrong after a dropped stream, where a refetch cannot.
    func events() -> AsyncStream<ServerEvent> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    var request = try request("/api/events")
                    // The Mac says "still here" every 15 seconds.
                    request.timeoutInterval = 40
                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                        continuation.finish()
                        return
                    }
                    var parser = SSEParser()
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        for event in parser.feed(line) { continuation.yield(event) }
                    }
                } catch {
                    // A dropped stream is normal on a phone. The caller's
                    // polling backstop keeps the list moving until it returns.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    // MARK: - Live Computer Use Streams

    func liveStreams() async throws -> [DiscoveredLiveStream] {
        struct Payload: Decodable { var streams: [Lossy<DiscoveredLiveStream>] }
        let data = try await send(try request("/api/cua/streams"))
        return try decode(Payload.self, from: data).streams.compactMap(\.value)
    }

    func startLiveStream(
        windowID: UInt32,
        maxFPS: Int = 30,
        maxWidth: Int = 1280,
        bitrateKbps: Int = 2500,
        bind: String = "lan",
        interactive: Bool = true
    ) async throws -> DiscoveredLiveStream {
        let body: [String: Any] = [
            "window_id": Int(windowID),
            "max_fps": maxFPS,
            "max_width": maxWidth,
            "bitrate_kbps": bitrateKbps,
            "bind": bind,
            "interactive": interactive,
        ]
        let data = try await send(try request("/api/cua/stream/start", method: "POST", body: body))
        return try decode(DiscoveredLiveStream.self, from: data)
    }
}

/// One element of a list, or nil when it does not decode.
struct Lossy<Value: Decodable>: Decodable {
    var value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

/// Line-at-a-time SSE framing. `AsyncLineSequence` drops empty lines, so a
/// frame cannot wait for its blank terminator: `diri-web` writes exactly one
/// `data:` line per event, so the frame is complete when its data arrives.
struct SSEParser {
    private var name: String?

    mutating func feed(_ line: String) -> [DiriClient.ServerEvent] {
        if let value = line.strippingField("event") {
            name = value
            return []
        }
        if let value = line.strippingField("data"), let name {
            self.name = nil
            return [DiriClient.ServerEvent(name: name, data: value)]
        }
        if line.isEmpty, let name {
            self.name = nil
            return [DiriClient.ServerEvent(name: name, data: "")]
        }
        return []
    }
}

private extension String {
    func strippingField(_ field: String) -> String? {
        guard hasPrefix(field + ":") else { return nil }
        let rest = dropFirst(field.count + 1)
        return String(rest.hasPrefix(" ") ? rest.dropFirst() : rest)
    }
}

/// The keys the daemon knows how to write to a PTY. Names match `key_sequence`
/// in `diri-web`; an unknown name is refused there rather than guessed.
enum TerminalKey: String, CaseIterable, Sendable {
    case enter, escape, tab, shiftTab, backspace
    case up, down, left, right, pageUp, pageDown
    case ctrlC, ctrlD, ctrlU, ctrlR, altEnter
    case yes, no
    case digit1, digit2, digit3

    var wireName: String {
        switch self {
        case .shiftTab: "shift-tab"
        case .pageUp: "page-up"
        case .pageDown: "page-down"
        case .ctrlC: "ctrl-c"
        case .ctrlD: "ctrl-d"
        case .ctrlU: "ctrl-u"
        case .ctrlR: "ctrl-r"
        case .altEnter: "alt-enter"
        case .digit1: "digit-1"
        case .digit2: "digit-2"
        case .digit3: "digit-3"
        default: rawValue
        }
    }

    var label: String {
        switch self {
        case .enter: "⏎"
        case .escape: "esc"
        case .tab: "⇥"
        case .shiftTab: "⇧⇥"
        case .backspace: "⌫"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .pageUp: "⇞"
        case .pageDown: "⇟"
        case .ctrlC: "^C"
        case .ctrlD: "^D"
        case .ctrlU: "^U"
        case .ctrlR: "^R"
        case .altEnter: "⌥⏎"
        case .yes: "y"
        case .no: "n"
        case .digit1: "1"
        case .digit2: "2"
        case .digit3: "3"
        }
    }
}
