import UIKit
import XCTest
@testable import DiriPhone

/// Side chats, forks and edits against a Mac that loses answers.
@MainActor
final class SideChatTests: XCTestCase {
    private var models: [AppModel] = []
    private let ask = "/api/session/s_a/side/ask"

    override func setUp() {
        super.setUp()
        FakeMac.reset()
        FakeMac.features = ["messages", "sideChat", "branch"]
    }

    override func tearDown() {
        MainActor.assumeIsolated {
            models.forEach { $0.setActive(false) }
            models = []
        }
        FakeMac.reset()
        super.tearDown()
    }

    private func chat() async throws -> (AppModel, UserDefaults) {
        let store = SideMemory()
        GatewayStore.save([Gateway(id: "g", name: "Studio", endpoint: FakeMac.endpoint)], to: store)
        let model = AppModel(store: store, transport: FakeMac.configuration())
        models.append(model)
        try await until("the list") { model.sessions.count == 2 }
        return (model, try XCTUnwrap(UserDefaults(suiteName: "side-\(UUID().uuidString)")))
    }

    private func until(_ what: String, timeout: TimeInterval = 8, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func side(_ seq: Int, _ items: String = "") throws -> SideChat {
        try JSONDecoder().decode(SideChat.self, from: Data(json(seq, items).utf8))
    }

    private func json(_ seq: Int, _ items: String = "") -> String {
        #"{"seq":\#(seq),"model":{"id":"claude-opus-5-5","label":"Opus 5.5","provider":"claude"},"items":[\#(items)]}"#
    }

    // MARK: - "/btw"

    func testWhatIsAskedOnTheSide() {
        XCTAssertEqual(SideChat.question(in: "/btw why two tables?"), "why two tables?")
        XCTAssertEqual(SideChat.question(in: "  /btw\nwhy?\n"), "why?")
        XCTAssertEqual(SideChat.question(in: "/btw"), "")
        for other in ["/btwhy", "btw why?", "see /btw", "/", ""] { XCTAssertNil(SideChat.question(in: other), other) }
    }

    func testTheCommandIsOfferedOnlyWhereItWorks() throws {
        let list = DiriClient.SkillList(commands: [.init(name: "btw"), .init(name: "review")])
        let first = try XCTUnwrap(CompletionTrigger.at(1, in: "/")), later = try XCTUnwrap(CompletionTrigger.at(5, in: "see /"))
        XCTAssertEqual(CompletionItem.matching(first, in: list).map(\.name), ["btw", "review"])
        XCTAssertEqual(CompletionItem.matching(later, in: list).map(\.name), ["review"])
    }

    // MARK: - Asking

    func testAQuestionWhoseAnswerIsLostIsAskedUnderTheSameID() async throws {
        let (model, saved) = try await chat()
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved).side
        FakeMac.fail(ask, times: 1, status: 0)
        store.draft = "why"
        store.quoting(" the reply ")
        XCTAssertTrue(store.ask("why?"))
        XCTAssertEqual(store.draft, "")
        XCTAssertNil(store.quote)
        XCTAssertFalse(store.ask("and?"), "one at a time")
        XCTAssertEqual(store.draft, "and?", "the next one waits in the box")
        let id = try XCTUnwrap(store.ask?.id)
        try await until("the first try") { store.ask?.state == .waiting }
        FakeMac.answer(ask, with: json(5, #"{"id":"\#(id)","question":"why?","quote":"the reply","state":"waiting"}"#))
        try await until("the second") { store.ask == nil }
        XCTAssertEqual(FakeMac.bodies(ask).map { $0["id"] as? String }, [id, id])
        XCTAssertEqual(FakeMac.bodies(ask).last?["quote"] as? String, "the reply")
        XCTAssertTrue(store.isWaiting, "the Mac has it, and has not answered")
        store.take(try side(6, #"{"id":"\#(id)","question":"why?","answer":"Because.","state":"done"}"#))
        XCTAssertFalse(store.isWaiting)
        store.take(try side(5, #"{"id":"\#(id)","question":"why?","state":"waiting"}"#))
        XCTAssertEqual(store.chat?.items.last?.answer, "Because.", "an older word arrived late")
    }

    func testAQuestionSurvivesTheAppClosing() async throws {
        let (model, saved) = try await chat()
        FakeMac.fail(ask, times: 1000, status: 0)
        var first: ChatStore? = ChatStore(sessionID: "s_a", model: model, saved: saved)
        first?.side.ask("why?")
        first?.side.draft = "and"
        try await until("a try") { first?.side.ask?.state == .waiting }
        let id = first?.side.ask?.id
        first?.forget()
        first = nil
        let heard = FakeMac.hits(ask)

        FakeMac.answer(ask, with: json(5, #"{"id":"\#(id ?? "")","question":"why?","state":"waiting"}"#))
        FakeMac.heal(ask)
        let second = ChatStore(sessionID: "s_a", model: model, saved: saved)
        XCTAssertEqual(second.side.draft, "and")
        try await until("the question") { FakeMac.hits(ask) > heard && second.side.ask == nil }
        XCTAssertEqual(Set(FakeMac.bodies(ask).compactMap { $0["id"] as? String }), [id ?? ""])
        second.side.draft = ""
        XCTAssertNil(saved.data(forKey: ChatStore.Unsent.key), "nothing left to keep")
    }

    func testARefusedOrLostQuestionCanBeAskedAgainOrTakenBack() async throws {
        let (model, saved) = try await chat()
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved).side
        FakeMac.fail(ask, times: 1, status: 409)
        store.ask("why?")
        try await until("the no") { store.ask?.state == .refused("busy") }
        XCTAssertFalse(store.isWaiting)
        store.takeBack()
        XCTAssertEqual(store.draft, "why?")
        XCTAssertNil(store.ask)

        // Diri quit while it was answering: the Mac has no side chat any more.
        store.take(try side(7, #"{"id":"q-1","question":"why?","state":"waiting"}"#))
        store.take(try side(0))
        XCTAssertEqual(store.ask?.question, "why?")
        XCTAssertFalse(store.isWaiting)
        XCTAssertEqual(store.chat?.items, [])

        // One the agent could not answer is replaced by the next try.
        store.takeBack()
        store.take(try side(9, #"{"id":"q-2","question":"why?","error":"Claude couldn't answer.","state":"failed"}"#))
        FakeMac.answer(ask, with: json(10, #"{"id":"q-3","question":"why?","state":"waiting"}"#))
        store.askAgain()
        try await until("the try") { store.ask == nil }
        XCTAssertEqual(FakeMac.bodies(ask).last?["again"] as? String, "q-2")
    }

    func testTheScreenShowsQuestionsAndAnswers() async throws {
        let (model, saved) = try await chat()
        let store = ChatStore(sessionID: "s_a", model: model, saved: saved).side
        store.take(try side(3, #"{"id":"q-1","question":"why?","quote":"the reply","agent":"claude","answer":"One.\n\n```\nlong\n```","state":"done"},{"id":"q-2","question":"and?","agent":"claude","state":"waiting"}"#))
        let page = SideChatController(sessionID: "s_a", model: model, store: store)
        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 760)
        page.view.layoutIfNeeded()
        func all(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(all) }
        let turns = all(page.view).filter { $0 is TurnView }
        XCTAssertEqual(turns.map { $0 is UserTurn }, [true, false, true, false])
        for (above, below) in zip(turns, turns.dropFirst()) { XCTAssertGreaterThanOrEqual(below.frame.minY, above.frame.maxY) }
        XCTAssertTrue(all(turns[3]).contains { ($0 as? UILabel)?.attributedText?.string == "Thinking" })
    }

    // MARK: - Forks

    func testAForkWhoseAnswerIsLostIsMadeOnce() async throws {
        let (model, _) = try await chat()
        let path = "/api/session/s_a/fork"
        FakeMac.fail(path, times: 1, status: 0)
        FakeMac.answer(path, with: FakeMac.row("s_f", "A (fork)"))
        let made = try await model.fork("s_a", at: "m1")
        XCTAssertEqual(made.id, "s_f")
        let sent = FakeMac.bodies(path)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(Set(sent.compactMap { $0["id"] as? String }).count, 1)
        XCTAssertEqual(sent.last?["message"] as? String, "m1")
    }

    func testARefusedEditIsNotSentAgain() async throws {
        let (model, _) = try await chat()
        let path = "/api/session/s_a/edit"
        FakeMac.fail(path, times: 5, status: 409)
        do {
            try await model.edit("m1", text: "better", attachments: ["/api/session/s_a/attachment/m1/0"], in: "s_a")
            XCTFail("it was refused")
        } catch { XCTAssertEqual(error.localizedDescription, "busy") }
        XCTAssertEqual(FakeMac.hits(path), 1)
        XCTAssertEqual(FakeMac.bodies(path).first?["attachments"] as? [String], ["/api/session/s_a/attachment/m1/0"])
    }

    func testOnlyRowsTheMacCanAskSaySo() throws {
        let row = FakeMac.row("s_a", "A")
        XCTAssertNil(try JSONDecoder().decode(SessionRecord.self, from: Data(row.utf8)).sideChat)
        let able = row.replacingOccurrences(of: #""surface""#, with: #""sideChat":true,"surface""#)
        XCTAssertEqual(try JSONDecoder().decode(SessionRecord.self, from: Data(able.utf8)).sideChat, true)
    }
}

private final class SideMemory: SecretStore, @unchecked Sendable {
    var items: [String: Data] = [:]
    func read(_ account: String) -> Data? { items[account] }
    func write(_ account: String, _ data: Data?) -> Bool {
        items[account] = data
        return true
    }
}
