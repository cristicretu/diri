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

    func testChatModelsComeFromTheMacThatOwnsTheSession() async throws {
        let store = MemoryStore()
        let other = DiriClient.Endpoint(baseURL: try XCTUnwrap(URL(string: "http://laptop:7380")), token: "t")
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint),
                           Gateway(id: "other", name: "Laptop", endpoint: other)], to: store)
        FakeMac.on("/api/sessions") { request, _ in
            let rows = request.url?.host == "laptop" ? FakeMac.row("s_a", "A") : ""
            return (200, #"{"host":"Mac","sessions":[\#(rows)]}"#)
        }
        FakeMac.on("/api/models") { request, _ in
            let id = request.url?.host ?? ""
            return (200, #"{"models":[{"id":"\#(id)","label":"A","provider":"codex"}]}"#)
        }
        let model = AppModel(store: store, transport: FakeMac.configuration())
        models.append(model)
        try await until("both Macs") { model.hasList(of: "g") && model.gateway(of: "s_a") == "other" }
        let chat = try await model.models(for: "s_a")
        let fresh = try await model.models()
        XCTAssertEqual(chat.models.first?.id, "laptop")
        XCTAssertEqual(fresh.models.first?.id, "fake-mac")
    }

    func testModelsThatFailedToLoadAreAskedForAgainWithoutATap() async throws {
        FakeMac.fail("/api/models", times: 1, status: 503)
        FakeMac.answer("/api/models", with: #"{"models":[{"id":"gpt-5.6","label":"GPT-5.6","provider":"codex"}]}"#)
        let model = model()
        try await until("the list") { model.sessions.count == 2 }
        let composer = ComposerView(kind: .chat)
        // As the chat does each time something in it changes.
        try await until("the models after one failure", timeout: 8) {
            composer.offerModels(from: model, for: "s_a", current: { "gpt-5.6" }) { UIMenu() }
            return !composer.models.isEmpty
        }
        XCTAssertEqual(FakeMac.hits("/api/models"), 2, "not once for every change")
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
        XCTAssertEqual(model.sessions.map(\.title), ["A", "Moved on"])
    }

    /// An open chat is not drawn again for each step of every other agent,
    /// but a whole list wakes it: what failed is tried again then.
    func testOneSessionIsFollowedAlone() async throws {
        let model = model()
        try await until("the list and the stream") { model.sessions.count == 2 && FakeMac.openStreams == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.session("s_a")?.title, "A")
        var heard = 0
        let follower = Follower()
        follower.follow { _ = model.session("s_a"); heard += 1 }
        heard = 0
        FakeMac.push("session.updated", #"{"seq":2,"params":{"session":\#(FakeMac.row("s_b", "Moved on"))}}"#)
        try await until("the other row") { model.session("s_b")?.title == "Moved on" }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(heard, 0, "another chat's change")
        FakeMac.push("session.updated", #"{"seq":3,"params":{"session":\#(FakeMac.row("s_a", "Mine"))}}"#)
        try await until("its own change") { heard > 0 && model.session("s_a")?.title == "Mine" }
        heard = 0
        await model.refresh()
        try await until("a whole list") { heard > 0 }
        FakeMac.push("session.removed", #"{"seq":4,"params":{"sessionID":"s_a"}}"#)
        try await until("its end") { model.session("s_a") == nil }
        XCTAssertEqual(model.session("s_b")?.title, "Moved on", "looked up where it was before a row went")
    }

    // MARK: - What was typed

    private func chat() async throws -> (AppModel, UserDefaults) {
        let model = model()
        try await until("the list") { model.sessions.count == 2 }
        let saved = try XCTUnwrap(UserDefaults(suiteName: "unsent-\(UUID().uuidString)"))
        return (model, saved)
    }

    func testWhatWasSentOfflineSurvivesTheAppClosing() async throws {
        FakeMac.features = ["messages", "sendOnce"]
        let send = "/api/session/s_a/send"
        FakeMac.fail(send, times: 1000, status: 0)
        let (model, saved) = try await chat()
        _ = await model.features(for: "s_a")
        var first: ChatStore? = ChatStore(sessionID: "s_a", model: model, saved: saved)
        let reading = Task { [store = first!] in await store.run() }
        try await until("the chat") { first?.features.isEmpty == false }
        first?.draft = "ship it"
        first?.send()
        first?.draft = "half a thou"
        try await until("a try") { FakeMac.hits(send) > 0 && first?.outbox.first?.state == .waiting }
        let id = first?.outbox.first?.id
        reading.cancel()
        first?.forget() // the app was closed
        first = nil

        FakeMac.heal(send)
        let second = ChatStore(sessionID: "s_a", model: model, saved: saved)
        XCTAssertEqual(second.draft, "half a thou")
        XCTAssertEqual(second.outbox.map(\.text), ["ship it"])
        try await until("the message", timeout: 6) { FakeMac.bodies(send).last?["id"] as? String == id && FakeMac.accepted(send) == 1 }
        XCTAssertEqual(FakeMac.bodies(send).last?["text"] as? String, "ship it")
        // The Mac shows it: nothing is left to keep.
        FakeMac.messages = #"{"id":"\#(id ?? "")","role":"user","text":"ship it"}"#
        let again = Task { await second.run() }
        defer { again.cancel() }
        try await until("the row") { second.outbox.isEmpty }
        second.draft = ""
        XCTAssertNil(saved.data(forKey: ChatStore.Unsent.key))
    }

    func testTheSameWordsTwiceAreTwoMessages() async throws {
        for features in [["messages", "sendOnce"], ["messages"]] {
            FakeMac.reset()
            FakeMac.features = features
            FakeMac.messages = #"{"id":"m1","role":"user","text":"continue"},{"id":"m2","role":"agent","text":"Done."}"#
            FakeMac.fail("/api/session/s_a/send", times: 1, status: -1) // no answer yet
            let (model, saved) = try await chat()
            let store = ChatStore(sessionID: "s_a", model: model, saved: saved)
            var reading = Task { await store.run() }
            try await until("the chat") { store.entries.count == 2 }
            store.draft = "continue"
            store.send()
            reading.cancel()
            let asked = FakeMac.hits("/api/session/s_a/messages")
            reading = Task { await store.run() }
            try await until("the chat again") { FakeMac.hits("/api/session/s_a/messages") > asked }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(store.outbox.map(\.text), ["continue"], "taken for the one before it \(features)")
            reading.cancel()
            store.forget()
        }
    }

    func testAMessageTheMacTookAsAnAnswerDoesNotStay() async throws {
        FakeMac.features = ["messages", "sendOnce"]
        FakeMac.messages = #"{"id":"m2","role":"agent","text":"Done."}"#
        let (model, saved) = try await chat()
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved)
        let reading = Task { await store.run() }
        defer { reading.cancel(); store.forget() }
        try await until("the chat") { store.entries.count == 1 }
        store.draft = "yes"
        store.send()
        try await until("the Mac to take it") { store.outbox.first?.state == .sent }
        XCTAssertNil(saved.data(forKey: ChatStore.Unsent.key), "sent again at the next launch")
        try await until("the row to go", timeout: 6) { store.outbox.isEmpty }
        XCTAssertEqual(FakeMac.accepted("/api/session/s_a/send"), 1)
    }

    func testANoteThatDidNotArriveComesBackOnce() async throws {
        let (model, saved) = try await chat()
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved)
        store.draft = "use pnpm"
        let first = store.hold("use pnpm")
        XCTAssertEqual(store.draft, "", "the field would fill again while it is on its way")
        store.draft = "and"
        XCTAssertEqual(ChatStore(sessionID: "s_a", model: model, saved: saved).draft, "use pnpm\nand", "lost when the app closes")
        let second = store.hold("and")
        store.release(second, arrived: true)
        XCTAssertEqual(store.draft, "", "one arriving is not both")
        store.draft = "also"
        store.release(first, arrived: false)
        XCTAssertEqual(store.draft, "use pnpm\nalso")
        store.release(store.hold("use pnpm\nalso"), arrived: true)
        XCTAssertEqual(store.draft, "")
        XCTAssertNil(saved.data(forKey: ChatStore.Unsent.key))
    }

    /// Written before the question, and the Mac would take it as the answer.
    func testAWaitingMessageDoesNotAnswerALaterQuestion() async throws {
        FakeMac.features = ["messages", "sendOnce"]
        let send = "/api/session/s_a/send"
        FakeMac.fail(send, times: 1, status: 0)
        let (model, saved) = try await chat()
        _ = await model.features(for: "s_a")
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved)
        let reading = Task { await store.run() }
        defer { reading.cancel(); store.forget() }
        try await until("the chat") { !store.features.isEmpty }
        store.draft = "yes, go on"
        store.send()
        try await until("the first try") { store.outbox.first?.state == .waiting }
        let asking = FakeMac.row("s_a", "A").dropLast() + #","approval":{"id":"ap","tool":"Bash","title":"rm -r build"}}"#
        FakeMac.push("session.updated", #"{"seq":3,"params":{"session":\#(asking)}}"#)
        try await until("the question") { model.session("s_a")?.approval != nil }
        try await until("the person to be asked", timeout: 6) { store.outbox.first?.state == .uncertain }
        XCTAssertEqual(FakeMac.hits(send), 1)
    }

    /// Each letter writes its own chat's words beside the others', as one JSON.
    func testALetterLeavesTheOtherChatsWordsAlone() async throws {
        let (model, saved) = try await chat()
        let first = ChatStore(sessionID: "s_a", model: model, saved: saved), second = ChatStore(sessionID: "s_b", model: model, saved: saved)
        first.draft = "say \"hi\"\n\\ and 👋"
        for words in ["o", "on", "one"] { second.draft = words }
        let all = ChatStore.Unsent.all(saved)
        XCTAssertEqual(all.mapValues(\.draft), ["s_a": "say \"hi\"\n\\ and 👋", "s_b": "one"])
        // Changed by something else in between: a name JSON must escape, and one too old to keep.
        ChatStore.Unsent.write(["s \"c\"": .init(draft: "there"), "s_old": .init(draft: "gone", at: .now - 31 * 24 * 3600)], saved)
        second.draft = "two"
        XCTAssertEqual(ChatStore.Unsent.all(saved).mapValues(\.draft), ["s \"c\"": "there", "s_b": "two"], "wrote what it had before")
        let raw = try XCTUnwrap(saved.data(forKey: ChatStore.Unsent.key))
        XCTAssertEqual(try JSONDecoder().decode([String: ChatStore.Unsent].self, from: raw).count, 2, "the old one is written again")
        // The same words in another place are another place's.
        let other = try XCTUnwrap(UserDefaults(suiteName: "unsent-\(UUID().uuidString)"))
        ChatStore(sessionID: "s_a", model: model, saved: other).draft = "elsewhere"
        XCTAssertEqual(ChatStore.Unsent.all(other).mapValues(\.draft), ["s_a": "elsewhere"])
        second.draft = ""
        XCTAssertEqual(ChatStore.Unsent.all(saved).mapValues(\.draft), ["s \"c\"": "there"])
    }

    func testUnpairingForgetsWhatWasTyped() async throws {
        let (model, saved) = try await chat()
        ChatStore(sessionID: "s_a", model: model, saved: saved).draft = "private"
        let registry = ChatRegistry()
        registry.forget(gatewaysExcept: ["g"], saved: saved)
        XCTAssertNotNil(saved.data(forKey: ChatStore.Unsent.key))
        registry.forget(gatewaysExcept: ["other"], saved: saved)
        XCTAssertNil(saved.data(forKey: ChatStore.Unsent.key))
    }

    func testKeysBehindALostBatchAreNotTyped() async throws {
        let input = "/api/session/s_a/input"
        FakeMac.fail(input, times: 1, status: 0)
        let terminal = TerminalSession(sessionID: "s_a", client: FakeMac.client())
        terminal.send(Array("rm -r ./build".utf8))
        terminal.send(Array("-old\r".utf8))
        try await until("the problem") { terminal.inputProblem == .lost }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(FakeMac.hits(input), 1, "typed the end of a command without its beginning")
        terminal.send(Array("ls".utf8))
        try await until("new keys") { FakeMac.accepted(input) == 1 }
    }

    private func until(_ what: String, timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

final class MemoryStore: SecretStore, @unchecked Sendable {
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
    nonisolated(unsafe) private static var _features = ["messages"]
    nonisolated(unsafe) private static var _bodies: [String: [Data]] = [:]
    nonisolated(unsafe) private static var _accepted: [String: Int] = [:]
    nonisolated(unsafe) private static var rules: [String: [Int]] = [:]
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    nonisolated(unsafe) private static var streams: [FakeMac] = []
    nonisolated(unsafe) private static var _answers: [String: @Sendable (URLRequest, Data) -> (Int, String)] = [:]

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

    static var features: [String] {
        get { lock.withLock { _features } }
        set { lock.withLock { _features = newValue } }
    }

    /// What was posted to `path`, refused or not, and how many were taken.
    static func bodies(_ path: String) -> [[String: Any]] {
        lock.withLock { _bodies[path] ?? [] }.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    static func accepted(_ path: String) -> Int { lock.withLock { _accepted[path] ?? 0 } }

    /// What `path` answers from now on.
    static func answer(_ path: String, with body: String) { on(path) { _, _ in (200, body) } }

    static func heal(_ path: String) { lock.withLock { rules[path] = nil } }

    static func reset() {
        messages = nil
        features = ["messages"]
        lock.withLock { (_bodies, _accepted, _answers) = ([:], [:], [:]) }
        let open = lock.withLock {
            _sessions = [row("s_a", "A"), row("s_b", "B")]
            rules = [:]
            counts = [:]
            defer { streams = [] }
            return streams
        }
        for stream in open { stream.client?.urlProtocolDidFinishLoading(stream) }
    }

    /// What it answers at `path`, which it would not know otherwise.
    static func on(_ path: String, _ answer: (@Sendable (URLRequest, Data) -> (Int, String))?) {
        lock.withLock { _answers[path] = answer }
    }

    /// The next `times` requests to `path` answer `status`; 0 is a dropped link, -1 no answer at all.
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
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
            stream.close()
            Self.lock.withLock { Self._bodies[path, default: []].append(data) }
            body = data
        }
        if rule == -1 { return }
        if let rule {
            if rule == 0 { return client!.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
            return answer(rule, Data(#"{"error":"busy"}"#.utf8))
        }
        if let given = Self.lock.withLock({ Self._answers[path] }) {
            let (status, text) = given(request, body)
            return answer(status, Data(text.utf8))
        }
        switch path {
        case _ where path.hasSuffix("/send") || path.hasSuffix("/input"):
            Self.lock.withLock { Self._accepted[path, default: 0] += 1 }
            answer(200, Data(#"{"ok":true}"#.utf8))
        case "/api/health":
            let features = Self.features.map { "\"\($0)\"" }.joined(separator: ",")
            answer(200, Data(#"{"ok":true,"host":"Studio","daemon":"connected","features":[\#(features)]}"#.utf8))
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
