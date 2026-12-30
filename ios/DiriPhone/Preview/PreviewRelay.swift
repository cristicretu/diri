import Foundation
import Network

/// A web server a session started on the Mac, as the Mac lists it.
struct PreviewServer: Decodable, Equatable, Sendable {
    var port: Int
    var title: String
    /// It listens on every interface of the Mac, so a browser that reaches
    /// the Mac directly can open it too.
    var everywhere: Bool?

    /// "5173 · Storefront", or the port alone.
    var label: String { title.isEmpty ? "\(port)" : "\(port) · \(title)" }
}

extension DiriClient {
    func previews(_ sessionID: String) async throws -> [PreviewServer] {
        struct Reply: Decodable { var servers: [Lossy<PreviewServer>] }
        let data = try await send(try request("/api/session/\(escape(sessionID))/preview"))
        return try decode(Reply.self, from: data).servers.compactMap(\.value)
    }

    /// The request that turns one gateway connection into a pipe to `port`
    /// on the Mac's loopback.
    nonisolated func tunnelHead(sessionID: String, port: Int, route: String = "preview") -> Data {
        let id = sessionID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? sessionID
        var host = endpoint.baseURL.host ?? "localhost"
        if host.contains(":") { host = "[\(host)]" }
        if let port = endpoint.baseURL.port { host += ":\(port)" }
        return Data(("GET /api/session/\(id)/\(route)/\(port) HTTP/1.1\r\nHost: \(host)\r\nX-Diri-Token: \(endpoint.token)\r\n"
            + "Upgrade: diri-preview\r\nConnection: Upgrade\r\n\r\n").utf8)
    }
}

/// Serves the Mac's dev servers on this iPhone's own loopback, at the same
/// port numbers, so the web view's `http://localhost:5173` is the Mac's.
///
/// Each connection the web view opens becomes one tunnel through the paired
/// gateway (`GET /api/session/<id>/preview/<port>`, upgraded), and bytes are
/// copied both ways untouched: absolute localhost links, root-relative assets,
/// redirects, cookies, streamed bodies and hot-reload WebSockets all work as
/// they do in a browser on the Mac.
///
/// Only the web view gets in: its first request on a connection must carry a
/// cookie with a secret made for this preview. The listeners exist only while
/// the preview is on screen and only on 127.0.0.1 and ::1.
///
/// A sign-in uses it too (`SignIn`): Safari has no such cookie, so there the
/// first request must be the one the tool on the Mac waits for.
final class PreviewRelay: @unchecked Sendable {
    enum Trouble: Sendable, Equatable {
        /// The Mac says nothing listens there any more (or never did).
        case stopped(Int)
        /// The Mac itself did not answer.
        case unreachable
    }

    static let cookieName = "diri_preview"
    let secret: String = (0 ..< 4).map { _ in String(UInt64.random(in: .min ... .max), radix: 16) }.joined()

    private let client: DiriClient
    private let sessionID: String
    private let queue = DispatchQueue(label: "dev.dirijor.preview")
    private var listeners: [NWListener] = []
    private var pipes: [ObjectIdentifier: Pipe] = [:]
    private var stopped = false
    /// Called on the main queue.
    var onTrouble: (@MainActor @Sendable (Trouble) -> Void)?
    /// The tool on the Mac has replied and the browser asks for nothing more. Called once, on the main queue.
    var onAnswered: (@MainActor @Sendable () -> Void)?
    private let waitingFor: SignInPage.Return?
    private var cameBack = false // these two on `queue` only
    private var answered = false
    private var finished = false
    private var moves = 0
    private var lost: [(NWEndpoint.Host, Int, Int)] = []

    init(client: DiriClient, sessionID: String, waitingFor: SignInPage.Return? = nil) {
        self.client = client
        self.sessionID = sessionID
        self.waitingFor = waitingFor
    }

    deinit {
        let listeners = listeners, pipes = Array(pipes.values)
        queue.async {
            for listener in listeners { listener.cancel() }
            for pipe in pipes { pipe.close() }
        }
    }

    /// Starts listening for each Mac port. The result maps a Mac port to the
    /// address to load: `localhost:<same port>` when it was free here, else
    /// `127.0.0.1:<another port>` (absolute localhost links then miss).
    func start(_ ports: [Int]) async -> [Int: String] {
        var found: [Int: String] = [:]
        for port in ports {
            if let v4 = await listen(.ipv4(.loopback), port: port, mac: port) {
                // ::1 too: WebKit may try it first for "localhost".
                _ = await listen(.ipv6(.loopback), port: port, mac: port)
                found[port] = "localhost:\(v4)"
            } else if let other = await listen(.ipv4(.loopback), port: 0, mac: port) {
                found[port] = "127.0.0.1:\(other)"
            }
        }
        return found
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            for listener in listeners { listener.cancel() }
            listeners = []
            for pipe in pipes.values { pipe.close() }
            pipes = [:]
        }
    }

    /// iOS may close the listeners of an app that was away: opens them again.
    func revive() {
        queue.async { [self] in
            let again = lost
            lost = []
            guard !stopped else { return }
            for (host, port, mac) in again { listenAgain(host, port, mac, tries: 5) }
        }
    }

    private func listenAgain(_ host: NWEndpoint.Host, _ port: Int, _ mac: Int, tries: Int) {
        Task {
            guard await listen(host, port: port, mac: mac) == nil else { return }
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !stopped else { return }
                if tries > 1 { listenAgain(host, port, mac, tries: tries - 1) } else { lost.append((host, port, mac)) }
            }
        }
    }

    private func listen(_ host: NWEndpoint.Host, port: Int, mac: Int) async -> Int? {
        guard let local = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: local)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, mac: mac) }
        return await withCheckedContinuation { (done: CheckedContinuation<Int?, Never>) in
            final class Once: @unchecked Sendable { var done = false } // touched on `queue` only
            let answered = Once()
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                if answered.done {
                    if case .failed = state, let self, let listener, listeners.contains(where: { $0 === listener }) {
                        listeners.removeAll { $0 === listener }
                        listener.cancel()
                        // This can come after the app is back, when nobody calls `revive` any more.
                        listenAgain(host, port, mac, tries: 5)
                    }
                    return
                }
                guard let listener else { return }
                switch state {
                case .ready:
                    answered.done = true
                    guard let self, !stopped else {
                        listener.cancel()
                        return done.resume(returning: nil)
                    }
                    listeners.append(listener)
                    done.resume(returning: listener.port.map { Int($0.rawValue) })
                case .failed, .cancelled, .waiting:
                    answered.done = true
                    listener.cancel()
                    done.resume(returning: nil)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection, mac: Int) {
        guard !stopped else { connection.cancel(); return }
        let pipe = Pipe(relay: self, local: connection, mac: mac)
        pipes[ObjectIdentifier(pipe)] = pipe
        pipe.start()
    }

    fileprivate func ended(_ pipe: Pipe) { pipes[ObjectIdentifier(pipe)] = nil }

    fileprivate func trouble(_ trouble: Trouble) {
        // The tool may stop as soon as it has its answer; the browser still asks for an icon.
        guard let onTrouble, !answered else { return }
        Task { @MainActor in onTrouble(trouble) }
    }

    fileprivate func upstream() -> NWConnection? {
        let base = client.endpoint.baseURL
        guard let host = base.host, !host.isEmpty else { return nil }
        let https = base.scheme?.lowercased() == "https"
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: base.port ?? (https ? 443 : 80))) else { return nil }
        let parameters = https ? NWParameters(tls: .init()) : NWParameters.tcp
        return NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
    }

    fileprivate func head(port: Int) -> Data { client.tunnelHead(sessionID: sessionID, port: port, route: waitingFor == nil ? "preview" : "login") }

    /// Whether the first request of a connection may go through.
    fileprivate func admits(_ head: Data) -> Bool {
        guard let waitingFor else { return Self.admits(head, secret: secret) }
        if waitingFor.matches(head) { cameBack = true }
        return cameBack // then also what the tool's own page loads
    }

    /// The browser asked for something, or the tool replied (`reply`). Once
    /// the tool has replied and it is quiet, the sign-in is done: a moment
    /// later, so that the tool's own "you're signed in" can be seen.
    fileprivate func moved(reply: Data? = nil) {
        guard waitingFor != nil, !finished else { return }
        if reply != nil { answered = true }
        guard answered else { return }
        moves += 1
        let now = moves
        let more = reply.map(Self.redirectsHere) ?? false
        queue.asyncAfter(deadline: .now() + (more ? 10 : 1.5)) { [weak self] in
            guard let self, moves == now else { return }
            guard pipes.values.contains(where: \.waits) else { return finish() }
            queue.asyncAfter(deadline: .now() + 8.5) { [weak self] in
                if let self, moves == now { finish() }
            }
        }
    }

    private func finish() {
        guard !finished, !stopped, let onAnswered else { return }
        finished = true
        Task { @MainActor in onAnswered() }
    }

    /// Whether a response sends the browser to another page of the tool's.
    static func redirectsHere(_ head: Data) -> Bool {
        guard 300 ..< 400 ~= status(of: head) else { return false }
        for line in String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n").dropFirst() {
            if line.isEmpty { break }
            guard line.lowercased().hasPrefix("location:") else { continue }
            let to = line.dropFirst(9).trimmingCharacters(in: .whitespaces)
            if let host = URLComponents(string: to)?.host { return ["localhost", "127.0.0.1", "[::1]"].contains(host.lowercased()) }
            return true
        }
        return false
    }

    fileprivate var queueForPipes: DispatchQueue { queue }

    /// Whether a request head carries this preview's cookie.
    static func admits(_ head: Data, secret: String) -> Bool {
        guard let text = String(data: head, encoding: .utf8) else { return false }
        for line in text.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "cookie" else { continue }
            for pair in line[line.index(after: colon)...].split(separator: ";") {
                let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0] == cookieName, parts[1] == secret { return true }
            }
        }
        return false
    }

    /// The status code of a response head.
    static func status(of head: Data) -> Int {
        guard let line = String(data: head, encoding: .utf8)?.split(separator: "\r\n").first else { return 0 }
        let words = line.split(separator: " ")
        return words.count > 1 ? Int(words[1]) ?? 0 : 0
    }
}

/// One web view connection and its tunnel. Lives on the relay's queue.
private final class Pipe: @unchecked Sendable {
    private weak var relay: PreviewRelay?
    private let local: NWConnection
    private var remote: NWConnection?
    private let mac: Int
    private var buffered = Data()
    private var closed = false
    private var open = 2 // directions still running
    /// A request went to the Mac and nothing came back yet.
    private(set) var waits = false

    init(relay: PreviewRelay, local: NWConnection, mac: Int) {
        self.relay = relay
        self.local = local
        self.mac = mac
    }

    func start() {
        guard let relay else { return }
        local.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        local.start(queue: relay.queueForPipes)
        readRequestHead()
    }

    /// Reads the web view's first request head and checks it is the web view.
    private func readRequestHead() {
        local.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data { buffered.append(data) }
            if let end = buffered.range(of: Data("\r\n\r\n".utf8)) {
                guard let relay, relay.admits(buffered[..<end.upperBound]) else {
                    return refuse("403 Forbidden", "")
                }
                return dial()
            }
            if error != nil || complete || buffered.count > 65536 { return close() }
            readRequestHead()
        }
    }

    private func dial() {
        waits = true
        relay?.moved()
        guard let relay, let remote = relay.upstream() else { return refuse("502 Bad Gateway", "", trouble: .unreachable) }
        self.remote = remote
        remote.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self, let relay = self.relay else { return }
                remote.send(content: relay.head(port: mac), completion: .contentProcessed { _ in })
                self.readTunnelHead(Data())
            case .failed, .waiting:
                self?.refuse("502 Bad Gateway", "", trouble: .unreachable)
            default: break
            }
        }
        remote.start(queue: relay.queueForPipes)
    }

    /// The gateway's answer: 101 and then the server's bytes, or why not.
    private func readTunnelHead(_ got: Data) {
        remote?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            var got = got
            if let data { got.append(data) }
            guard let end = got.range(of: Data("\r\n\r\n".utf8)) else {
                if error != nil || complete || got.count > 65536 { return refuse("502 Bad Gateway", "", trouble: .unreachable) }
                return readTunnelHead(got)
            }
            let status = PreviewRelay.status(of: got[..<end.upperBound])
            guard status == 101 else {
                return refuse(status == 401 ? "401 Unauthorized" : "502 Bad Gateway", "", trouble: status == 401 ? .unreachable : .stopped(mac))
            }
            let early = got[end.upperBound...]
            remote?.send(content: buffered, completion: .contentProcessed { _ in })
            buffered = Data()
            if !early.isEmpty { waits = false; relay?.moved(reply: Data(early)); local.send(content: Data(early), completion: .contentProcessed { _ in }) }
            if let remote { copy(from: local, to: remote); copy(from: remote, to: local) }
        }
    }

    private func copy(from source: NWConnection, to target: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data, !data.isEmpty {
                waits = source === local
                relay?.moved(reply: waits ? nil : data)
                target.send(content: data, completion: .contentProcessed { [weak self] sent in
                    if sent != nil { self?.close() }
                })
            }
            if error != nil { return close() }
            if complete {
                target.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
                open -= 1
                if open == 0 { close() }
                return
            }
            copy(from: source, to: target)
        }
    }

    private func refuse(_ status: String, _ body: String, trouble: PreviewRelay.Trouble? = nil) {
        guard !closed else { return }
        if let trouble { relay?.trouble(trouble) }
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        local.send(content: Data(reply.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        local.cancel()
        remote?.cancel()
        relay?.ended(self)
    }
}
