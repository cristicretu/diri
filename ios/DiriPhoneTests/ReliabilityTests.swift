import UIKit
import XCTest
@testable import DiriPhone

/// The list and the project icons against a Mac that misbehaves: requests
/// that fail, streams that drop, the app going away and coming back.
@MainActor
final class ReliabilityTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FakeMac.reset()
    }

    /// Every model a test made: put to sleep after it, or its checks and
    /// streams would ask the next test's Mac.
    private var models: [AppModel] = []

    override func tearDown() {
        MainActor.assumeIsolated {
            models.forEach { $0.setActive(false) }
            models = []
        }
        FakeMac.reset()
        super.tearDown()
    }

    // MARK: - Decoding

    func testOneUnreadableRowDoesNotEmptyTheList() throws {
        let json = """
        {"host":"Studio","sessions":[\(FakeMac.row("s_a", "A")),
         {"id":"s_odd","kind":{"claudeCode":{}},"title":"no cwd, no times"},
         \(FakeMac.row("s_b", "B"))],
         "projects":[{"id":"p","name":"app"},{"name":"no id"}]}
        """
        let list = try JSONDecoder().decode(DiriClient.SessionsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(list.sessions.map(\.id), ["s_a", "s_b"])
        XCTAssertEqual(list.projects?.map(\.id), ["p"])
    }

    // MARK: - Sidebar

    func testArchivedRowsFromDiri1AreSettledNotHidden() throws {
        let json = #"""
        {"id":"s_old","kind":{"codex":{}},"cwd":"/c","projectID":"p","title":"Archived on 1.0",
         "status":{"exited":{"_0":{"code":0}}},"createdAt":1,"updatedAt":2,"pinned":false,"archivedAt":3}
        """#
        let archived = try JSONDecoder().decode(SessionRecord.self, from: Data(json.utf8))
        let items = SidebarOutline.build([archived], projects: [:], state: .init(settledOpen: true))
        let rows = items.compactMap { item -> String? in if case let .session(row) = item { row.id } else { nil } }
        XCTAssertEqual(rows, ["s_old"], "a row archived on Diri 1.0 shows nowhere")
        XCTAssertTrue(items.contains(.settled(count: 1, open: true)))
    }

    // MARK: - Icons

    func testIconFetchThatFailsIsTriedAgain() async throws {
        FakeMac.fail("/api/project/icon", times: 1, status: 503)
        let icons = ProjectIcons()
        let project = Project(id: "p_\(UUID().uuidString)", name: "storefront", icon: "0", gateway: "g")
        XCTAssertNil(icons.image(project, from: FakeMac.client()))
        try await until("the icon after one failure", timeout: 6) { icons.image(project, from: FakeMac.client()) != nil }
        XCTAssertEqual(FakeMac.hits("/api/project/icon"), 2)
    }

    func testIconTheMacDoesNotHaveIsAskedForOnce() async throws {
        FakeMac.fail("/api/project/icon", times: 10, status: 404)
        let icons = ProjectIcons()
        let project = Project(id: "p_\(UUID().uuidString)", name: "plain", icon: "0", gateway: "g")
        for _ in 0 ..< 5 {
            _ = icons.image(project, from: FakeMac.client())
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(FakeMac.hits("/api/project/icon"), 1)
    }

    // MARK: - The list

    private func model() -> AppModel {
        let store = MemoryStore()
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        model.firstRetry = .milliseconds(200)
        model.streamRetry = .milliseconds(200)
        model.backstopInterval = .seconds(60) // anything the tests see comes sooner
        models.append(model)
        return model
    }

    func testFailedListFetchIsTriedAgainSoon() async throws {
        FakeMac.fail("/api/sessions", times: 3, status: 503)
        let model = model()
        try await until("the list", timeout: 5) { model.sessions.count == 2 }
    }

    func testAMissedProbeKeepsTheList() async throws {
        let model = model()
        try await until("the list") { model.sessions.count == 2 }
        FakeMac.fail("/api/health", times: 1, status: 0)
        await model.refresh()
        XCTAssertEqual(model.connection, .offline("No paired computer answered"))
        XCTAssertEqual(model.sessions.count, 2, "one missed answer emptied the list")
        try await until("back online") { model.connection == .online(host: "Studio") }
    }

    func testAMacGoneForLongLosesItsSessions() async throws {
        let model = model()
        model.keepUnreachable = .milliseconds(300)
        try await until("the list") { model.sessions.count == 2 }
        FakeMac.fail("/api/health", times: 1000, status: 0)
        FakeMac.dropStreams() // how a Mac going away usually shows
        try await until("the list to go", timeout: 5) { model.sessions.isEmpty }
    }

    func testComingBackKeepsTheListAndAsksAgain() async throws {
        let model = model()
        try await until("the list") { model.sessions.count == 2 }
        try await Task.sleep(for: .milliseconds(500)) // what opening asks for is answered
        model.setActive(false)
        FakeMac.sessions = [FakeMac.row("s_a", "A"), FakeMac.row("s_b", "B"), FakeMac.row("s_c", "C")]
        FakeMac.fail("/api/health", times: 2, status: 0)
        let before = FakeMac.hits(nil)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(FakeMac.hits(nil), before, "asked the Mac while in the background: \(FakeMac.log)")
        model.setActive(true)
        XCTAssertEqual(model.sessions.count, 2, "the list emptied on coming back")
        try await until("the new list") { model.sessions.count == 3 }
    }

    func testAStreamThatComesBackWithAFailedFetchStillCatchesUp() async throws {
        let model = model()
        try await until("the list and the stream") { model.sessions.count == 2 && FakeMac.openStreams == 1 }
        try await Task.sleep(for: .milliseconds(300))
        // A change no event announces, then a stream restart whose first
        // lists are refused.
        FakeMac.sessions = [FakeMac.row("s_a", "Renamed"), FakeMac.row("s_b", "B")]
        FakeMac.fail("/api/sessions", times: 2, status: 503)
        FakeMac.dropStreams()
        try await until("the change", timeout: 5) { model.session("s_a")?.title == "Renamed" }
    }

    func testRowEventsApplyWithoutAFetch() async throws {
        let model = model()
        try await until("the list and the stream") { model.sessions.count == 2 && FakeMac.openStreams == 1 }
        try await Task.sleep(for: .milliseconds(300))
        let fetches = FakeMac.hits("/api/sessions")
        FakeMac.push("session.updated", #"{"seq":2,"params":{"session":\#(FakeMac.row("s_b", "Moved on"))}}"#)
        try await until("the change") { model.session("s_b")?.title == "Moved on" }
        XCTAssertEqual(FakeMac.hits("/api/sessions"), fetches)
    }

    private func until(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

private final class MemoryStore: SecretStore, @unchecked Sendable {
    var items: [String: Data] = [:]
    func read(_ account: String) -> Data? { items[account] }
    func write(_ account: String, _ data: Data?) -> Bool {
        items[account] = data
        return true
    }
}

/// A Mac in memory, behind `URLProtocol`.
final class FakeMac: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _sessions: [String] = []
    /// What every chat holds, as `/messages` answers it; none by default.
    nonisolated(unsafe) private static var _messages: String?
    nonisolated(unsafe) private static var rules: [String: [Int]] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var streams: [FakeMac] = []

    static let endpoint = DiriClient.Endpoint(baseURL: URL(string: "http://fake-mac:7380")!, token: "t")

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeMac.self]
        return configuration
    }

    static func client() -> DiriClient { DiriClient(endpoint: endpoint, configuration: configuration()) }

    static func row(_ id: String, _ title: String) -> String {
        #"{"id":"\#(id)","kind":{"claudeCode":{}},"cwd":"/c/app","projectID":"/c/app","title":"\#(title)","status":{"idle":{}},"createdAt":1,"updatedAt":2,"pinned":false,"surface":"chat"}"#
    }

    static var sessions: [String] {
        get { lock.withLock { _sessions } }
        set { lock.withLock { _sessions = newValue } }
    }

    static var messages: String? {
        get { lock.withLock { _messages } }
        set { lock.withLock { _messages = newValue } }
    }

    static func reset() {
        messages = nil
        let open = lock.withLock {
            _sessions = [row("s_a", "A"), row("s_b", "B")]
            rules = [:]
            counts = [:]
            defer { streams = [] }
            return streams
        }
        for stream in open { stream.client?.urlProtocolDidFinishLoading(stream) }
    }

    /// The next `times` requests to `path` answer `status`; 0 is a dropped link.
    static func fail(_ path: String, times: Int, status: Int) {
        lock.withLock { rules[path, default: []] += Array(repeating: status, count: times) }
    }

    /// Requests made to `path`, or to any path.
    static func hits(_ path: String?) -> Int {
        lock.withLock { path.map { counts[$0] ?? 0 } ?? counts.values.reduce(0, +) }
    }

    static var log: [String: Int] { lock.withLock { counts } }

    static var openStreams: Int { lock.withLock { streams.count } }

    static func dropStreams() {
        let open = lock.withLock { defer { streams = [] }; return streams }
        for stream in open { stream.client?.urlProtocolDidFinishLoading(stream) }
    }

    static func push(_ event: String, _ data: String) {
        let open = lock.withLock { streams }
        for stream in open { stream.client?.urlProtocol(stream, didLoad: Data("event: \(event)\ndata: \(data)\n\n".utf8)) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let (rule, list) = Self.lock.withLock { () -> (Int?, [String]) in
            Self.counts[path, default: 0] += 1
            let rule = Self.rules[path]?.isEmpty == false ? Self.rules[path]!.removeFirst() : nil
            return (rule, Self._sessions)
        }
        if let rule {
            if rule == 0 { return client!.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
            return answer(rule, Data(#"{"error":"busy"}"#.utf8))
        }
        switch path {
        case "/api/health":
            answer(200, Data(#"{"ok":true,"host":"Studio","daemon":"connected","features":["messages"]}"#.utf8))
        case "/api/sessions":
            answer(200, Data(#"{"host":"Studio","sessions":[\#(list.joined(separator: ","))],"projects":[{"id":"/c/app","name":"app","root":"/c/app"}]}"#.utf8))
        case "/api/events":
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            Self.lock.withLock { Self.streams.append(self) }
            client?.urlProtocol(self, didLoad: Data("event: ready\ndata: {}\n\n".utf8))
        case "/api/project/icon":
            let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { context in
                UIColor.orange.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            answer(200, image)
        case "/api/agents":
            answer(200, Data(#"{"agents":[]}"#.utf8))
        case _ where path.hasSuffix("/messages") && Self.messages != nil:
            answer(200, Data(#"{"messages":[\#(Self.messages!)],"seq":1}"#.utf8))
        default:
            answer(404, Data(#"{"error":"no such endpoint"}"#.utf8))
        }
    }

    private func answer(_ status: Int, _ body: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.withLock { Self.streams.removeAll { $0 === self } }
    }
}
