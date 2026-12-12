import Network
import XCTest
@testable import DiriPhone

/// The relay against a fake gateway on this machine's loopback: the tunnel
/// request it makes, the bytes it carries, and who it lets in.
final class PreviewRelayTests: XCTestCase {
    func testCookieAndStatusParsing() {
        let head = Data("GET / HTTP/1.1\r\nHost: localhost:5173\r\nCookie: theme=dark; diri_preview=abc\r\n\r\n".utf8)
        XCTAssertTrue(PreviewRelay.admits(head, secret: "abc"))
        XCTAssertFalse(PreviewRelay.admits(head, secret: "abd"))
        XCTAssertFalse(PreviewRelay.admits(Data("GET / HTTP/1.1\r\nX-Cookie: diri_preview=abc\r\n\r\n".utf8), secret: "abc"))
        XCTAssertEqual(PreviewRelay.status(of: Data("HTTP/1.1 101 Switching Protocols\r\n\r\n".utf8)), 101)
        XCTAssertEqual(PreviewRelay.status(of: Data("nonsense".utf8)), 0)
    }

    func testTunnelHeadNamesSessionPortAndToken() throws {
        let client = DiriClient(endpoint: .init(baseURL: URL(string: "http://100.64.0.2:7380")!, token: "tok"))
        let head = String(decoding: client.tunnelHead(sessionID: "s_1/x", port: 5173), as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("GET /api/session/s%5F1%2Fx/preview/5173 HTTP/1.1\r\n"), head)
        XCTAssertTrue(head.contains("\r\nHost: 100.64.0.2:7380\r\n"))
        XCTAssertTrue(head.contains("\r\nX-Diri-Token: tok\r\n"))
        XCTAssertTrue(head.contains("\r\nUpgrade: diri-preview\r\n"))
    }

    func testCarriesRequestsThroughTheGateway() async throws {
        let gateway = try FakeGateway()
        let port = try await gateway.start()
        let client = DiriClient(endpoint: .init(baseURL: URL(string: "http://127.0.0.1:\(port)")!, token: "tok"))
        let relay = PreviewRelay(client: client, sessionID: "s_web")
        defer { relay.stop(); gateway.stop() }
        let mac = Int.random(in: 41000 ..< 42000)
        let addresses = await relay.start([mac])
        let address = try XCTUnwrap(addresses[mac])

        var request = URLRequest(url: URL(string: "http://\(address)/hello")!)
        let session = URLSession(configuration: { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 8; return c }())
        let (refused, refusal) = try await session.data(for: request)
        XCTAssertEqual((refusal as? HTTPURLResponse)?.statusCode, 403, String(decoding: refused, as: UTF8.self))

        request.setValue("diri_preview=\(relay.secret)", forHTTPHeaderField: "Cookie")
        let (body, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "GET /hello")
        let tunnel = try XCTUnwrap(gateway.heads.first)
        XCTAssertTrue(tunnel.hasPrefix("GET /api/session/s%5Fweb/preview/\(mac) HTTP/1.1"), tunnel)
        XCTAssertTrue(tunnel.contains("X-Diri-Token: tok"))
    }

    func testStoppedServerIsReported() async throws {
        let gateway = try FakeGateway(refuse: true)
        let port = try await gateway.start()
        let client = DiriClient(endpoint: .init(baseURL: URL(string: "http://127.0.0.1:\(port)")!, token: "tok"))
        let relay = PreviewRelay(client: client, sessionID: "s_web")
        defer { relay.stop(); gateway.stop() }
        let reported = expectation(description: "reported")
        relay.onTrouble = { trouble in
            if case .stopped = trouble { reported.fulfill() }
        }
        let mac = Int.random(in: 42000 ..< 43000)
        let started = await relay.start([mac])
        let address = try XCTUnwrap(started[mac])
        var request = URLRequest(url: URL(string: "http://\(address)/")!)
        request.setValue("diri_preview=\(relay.secret)", forHTTPHeaderField: "Cookie")
        let (_, response) = try await URLSession(configuration: { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 8; return c }()).data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 502)
        await fulfillment(of: [reported], timeout: 5)
    }
}

/// Answers the upgrade with 101 and then each request with "<method> <path>",
/// or refuses it as a Mac does when the server stopped.
private final class FakeGateway: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-gateway")
    private let refuse: Bool
    private(set) var heads: [String] = []

    init(refuse: Bool = false) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.refuse = refuse
    }

    func start() async throws -> Int {
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { done in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: done.resume(returning: Int(listener.port!.rawValue)); listener.stateUpdateHandler = nil
                case let .failed(error): done.resume(throwing: error); listener.stateUpdateHandler = nil
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, Data(), upgraded: false)
    }

    private func read(_ connection: NWConnection, _ got: Data, upgraded: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, complete, _ in
            var got = got
            if let data { got.append(data) }
            guard let end = got.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete { read(connection, got, upgraded: upgraded) }
                return
            }
            let head = String(decoding: got[..<end.lowerBound], as: UTF8.self)
            let rest = Data(got[end.upperBound...])
            if !upgraded {
                heads.append(head)
                if refuse {
                    let body = #"{"error":"the server on port 1 stopped"}"#
                    connection.send(content: Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8),
                                    completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                connection.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: diri-preview\r\nConnection: Upgrade\r\n\r\n".utf8),
                                completion: .contentProcessed { _ in })
                read(connection, rest, upgraded: true)
                return
            }
            let words = head.split(separator: " ")
            let body = "\(words[0]) \(words[1])"
            connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8),
                            completion: .contentProcessed { _ in })
            read(connection, rest, upgraded: true)
        }
    }
}
