@testable import DiriPhone
import XCTest

/// The Swift reducer against the Lean model in `ios/VoiceModel`: the same
/// scripts give the same effects, and the properties proved there hold at
/// runtime on thousands of random traces.
final class VoiceModeTests: XCTestCase {
    typealias Mode = VoiceMode
    typealias Event = VoiceMode.Event
    typealias Effect = VoiceMode.Effect

    // MARK: - Same scripts as VoiceModel/Traces.lean

    private func code(_ effect: Effect) -> String {
        switch effect {
        case .sessionOn: "sessionOn"
        case .sessionOff: "sessionOff"
        case .micOn: "micOn"
        case .micOff: "micOff"
        case .listenOn: "listenOn"
        case .listenOff: "listenOff"
        case let .say(text): "say \(text)"
        case .hush: "hush"
        case let .send(chat, id, words): "send \(chat) \(id) \(words)"
        case let .decide(chat, id, decision, words): "decide \(chat) \(id) \(decision == .allow ? "allow" : "deny") \(words)"
        case let .answer(chat, id, choice, words): "answer \(chat) \(id) \(choice ?? "-") \(words)"
        case let .draft(chat, words): "draft \(chat) \(words)"
        }
    }

    private func code(_ phase: Mode.Phase) -> String {
        switch phase {
        case .off: "off"
        case .listening(.message): "listening message"
        case let .listening(.approval(id)): "listening approval \(id)"
        case let .listening(.ask(id, _)): "listening ask \(id)"
        case .sending: "sending"
        case .waiting: "waiting"
        case .speaking: "speaking"
        case .paused: "paused"
        }
    }

    private func replay(_ events: [Event]) -> [String] {
        var mode = Mode()
        var lines: [String] = []
        for event in events { lines += mode.handle(event).map(code) }
        return lines + [code(mode.phase)]
    }

    private let approvalPrompt = Mode.Prompt(purpose: .approval("ap_1"), text: "Opus asks to run pnpm db:migrate. Say allow or deny.")
    private let askPrompt = Mode.Prompt(purpose: .ask("ask_1", options: ["All of them", "Only bright ones", "None"]), text: "Which photos should dim?")

    func testConversationMatchesTheModel() {
        let events: [Event] = [
            .turnOn(chat: "7", working: false, prompt: nil, lastTurn: "t0"), .heard(epoch: 2, text: "mail the customers"), .silence(epoch: 2),
            .delivered(0), .turnStarted(chat: "7"), .turnFinished(chat: "9", turn: "x", reply: "Not this chat."),
            .turnFinished(chat: "7", turn: "t1", reply: "Done. Tests pass."), .spoken(epoch: 3), .heard(epoch: 4, text: "and the refunds"),
            .silence(epoch: 4), .delivered(1), .turnFinished(chat: "7", turn: "t2", reply: "Refunds too."), .turnOff,
        ]
        XCTAssertEqual(replay(events), [
            "hush", "sessionOn", "micOn", "listenOn", "send 7 0 mail the customers", "hush", "listenOff", "sessionOn",
            "micOn", "hush", "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Done. Tests pass.",
            "hush", "sessionOn", "micOn", "listenOn", "send 7 1 and the refunds", "hush", "listenOff", "sessionOn", "micOn",
            "hush", "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Refunds too.", "hush",
            "listenOff", "micOff", "sessionOff", "off",
        ])
    }

    func testApprovalMatchesTheModel() {
        let events: [Event] = [
            .turnOn(chat: "7", working: false, prompt: approvalPrompt, lastTurn: "t0"), .spoken(epoch: 2), .heard(epoch: 3, text: "what is that"),
            .silence(epoch: 3), .spoken(epoch: 4), .heard(epoch: 5, text: "yes allow it"), .silence(epoch: 5),
            .turnFinished(chat: "7", turn: "t1", reply: "Migrated."), .tap, .heard(epoch: 7, text: "no thanks"), .turnOff,
        ]
        XCTAssertEqual(replay(events), [
            "listenOff", "micOff", "sessionOn", "say Opus asks to run pnpm db:migrate. Say allow or deny.", "hush",
            "sessionOn", "micOn", "listenOn", "draft 7 what is that", "listenOff", "micOff", "sessionOn",
            "say Say allow or deny.", "hush", "sessionOn", "micOn", "listenOn", "decide 7 ap_1 allow yes allow it", "hush",
            "listenOff", "sessionOn", "micOn", "listenOff", "micOff", "sessionOn", "say Migrated.", "hush", "sessionOn",
            "micOn", "listenOn", "draft 7 no thanks", "hush", "listenOff", "micOff", "sessionOff", "off",
        ])
    }

    func testQuestionMatchesTheModel() {
        let events: [Event] = [
            .turnOn(chat: "7", working: false, prompt: askPrompt, lastTurn: "t0"), .spoken(epoch: 2), .heard(epoch: 3, text: "only"),
            .interrupted, .interruptionEnded, .spoken(epoch: 5), .heard(epoch: 6, text: "Only bright ones."), .tap, .networkLost,
            .turnFinished(chat: "7", turn: "t1", reply: ""), .heard(epoch: 7, text: "x"), .hearingFailed(epoch: 7), .switchedChat("9"),
        ]
        XCTAssertEqual(replay(events), [
            "listenOff", "micOff", "sessionOn", "say Which photos should dim?", "hush", "sessionOn", "micOn", "listenOn",
            "draft 7 only", "hush", "listenOff", "micOff", "sessionOff", "listenOff", "micOff", "sessionOn",
            "say Which photos should dim?", "hush", "sessionOn", "micOn", "listenOn",
            "answer 7 ask_1 Only bright ones Only bright ones.", "hush", "listenOff", "sessionOn", "micOn", "hush", "sessionOn",
            "micOn", "listenOn", "draft 7 x", "listenOff", "micOff", "sessionOn",
            "say I missed the end. Your words are in the message field.", "hush", "listenOff", "micOff", "sessionOff", "off",
        ])
    }

    /// The same answers as the `#guard` lines in Proofs.lean.
    func testVerdicts() {
        let table: [(String, Mode.Verdict)] = [
            ("Allow.", .allow), ("yes", .allow), ("Yes, allow it", .allow), ("Go ahead!", .allow),
            ("no", .deny), ("Don't allow it", .deny), ("allow, no wait", .deny), ("Deny", .deny), ("yes but not on staging", .deny),
            ("always allow", .unclear), ("yes but use the local copy", .unclear), ("what is the command", .unclear), ("", .unclear),
            ("allowed", .unclear),
        ]
        for (words, verdict) in table { XCTAssertEqual(Mode.verdict(words), verdict, words) }
        XCTAssertEqual(Mode.choose("only bright ones", ["All of them", "Only bright ones", "None"]), "Only bright ones")
        XCTAssertNil(Mode.choose("the bright ones", ["All of them", "Only bright ones", "None"]))
        XCTAssertEqual(Mode.words("Héllo, don't—STOP"), ["h", "llo", "don", "t", "stop"])
    }

    // MARK: - The proved properties, checked on random traces

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func randomEvent(_ mode: Mode, _ rng: inout Generator) -> Event {
        let chats = ["7", "7", "7", "9"]
        let words = ["", "allow", "yes allow it", "no", "what is that", "Only bright ones", "mail the customers", "always allow"]
        let prompts = [approvalPrompt, askPrompt, Mode.Prompt(purpose: .approval("ap_2"), text: "Delete the cache? Say allow or deny.")]
        let epoch = Bool.random(using: &rng) ? mode.epoch : Int.random(in: 0 ... mode.epoch + 1, using: &rng)
        let chat = chats.randomElement(using: &rng)!
        switch Int.random(in: 0 ..< 22, using: &rng) {
        case 0: return .turnOn(chat: chat, working: .random(using: &rng), prompt: Bool.random(using: &rng) ? prompts.randomElement(using: &rng) : nil, lastTurn: "t0")
        case 1: return .turnOff
        case 2, 3: return .tap
        case 4, 5, 6: return .heard(epoch: epoch, text: words.randomElement(using: &rng)!)
        case 7, 8: return .silence(epoch: epoch)
        case 9: return .hearingFailed(epoch: epoch)
        case 10, 11: return .spoken(epoch: epoch)
        case 12: return .delivered(mode.pending ?? Int.random(in: 0 ... 3, using: &rng))
        case 13: return .notDelivered(mode.pending ?? Int.random(in: 0 ... 3, using: &rng))
        case 14: return .turnStarted(chat: chat)
        case 15: return .turnFinished(chat: chat, turn: "t\(Int.random(in: 0 ... 4, using: &rng))", reply: Bool.random(using: &rng) ? "Done." : "")
        case 16: return .asked(chat: chat, prompts.randomElement(using: &rng)!)
        case 17: return .askClosed(chat: chat)
        case 18: return [.networkLost, .networkBack].randomElement(using: &rng)!
        case 19: return [.interrupted, .interruptionEnded].randomElement(using: &rng)!
        case 20: return [.background, .foreground].randomElement(using: &rng)!
        default: return .switchedChat(chat)
        }
    }

    private func kept(_ effect: Effect) -> String? {
        switch effect {
        case let .send(_, _, words), let .decide(_, _, _, words), let .answer(_, _, _, words), let .draft(_, words): words
        default: nil
        }
    }

    private func chat(of effect: Effect) -> String? {
        switch effect {
        case let .send(chat, _, _), let .decide(chat, _, _, _), let .answer(chat, _, _, _), let .draft(chat, _): chat
        default: nil
        }
    }

    private func isSend(_ effect: Effect) -> Bool {
        switch effect {
        case .send, .decide, .answer: true
        default: false
        }
    }

    private func isData(_ effect: Effect) -> Bool { kept(effect) != nil }

    private static let safeAudios = [false, true].flatMap { a in [false, true].flatMap { b in [false, true].flatMap { c in
        [false, true].map { d in Mode.Audio(session: a, mic: b, listen: c, speaker: d) }
    } } }.filter(\.safe)

    /// Checks every property from Proofs.lean on one step.
    private func check(_ s: Mode, _ e: Event, _ next: Mode, _ fx: [Effect]) -> [String] {
        var problems: [String] = []
        func expect(_ condition: Bool, _ what: @autoclosure () -> String, _ line: Int = #line) {
            if !condition { problems.append("line \(line): \(what())") }
        }
        let context = { "\(e) from \(s)" }
        // Words in progress only while listening (Inv).
        expect(next.heard.isEmpty || next.isListening, context())

        // 1. Never speaks and listens at once: from any safe audio, every
        // moment of the step is safe, and it ends where the phase says.
        for start in Self.safeAudios {
            var audio = start
            for effect in fx {
                audio = audio.applying(effect)
                expect(audio.safe, "unsafe after \(effect): \(context())")
            }
            if !fx.isEmpty { expect(audio == Mode.audio(of: next.phase), context()) }
        }
        if fx.isEmpty { expect(next.phase == s.phase, context()) }
        // Hardware effects come last, as one entry sequence.
        if let first = fx.firstIndex(where: { !isData($0) }) {
            expect(!(fx[first...].contains(where: isData)), context())
        }

        // 2. No lost words.
        let carried = fx.compactMap(kept)
        if carried.isEmpty {
            if !s.heard.isEmpty {
                expect(next.isListening, context())
                if case .heard = e {} else { expect(next.heard == s.heard, context()) }
            }
        } else {
            expect(!(s.heard.isEmpty), context())
            expect(carried == [s.heard], context())
            expect(next.heard == "", context())
        }

        // 3. Nothing sends by itself.
        for effect in fx where isSend(effect) {
            expect(e == .silence(epoch: s.epoch) || e == .tap, context())
            expect(s.isListening && !s.heard.isEmpty, context())
            expect(kept(effect) == s.heard, context())
        }

        // Ids: at most one send, numbered nextId.
        let ids = fx.compactMap { if case let .send(_, id, _) = $0 { id } else { nil } }
        expect(ids.isEmpty ? next.nextId == s.nextId : ids == [s.nextId] && next.nextId == s.nextId + 1, context())

        // 4. Always recovers.
        if e == .turnOff {
            expect(next.phase == .off, context())
            if s.phase != .off { expect(Array(fx.suffix(4)) == Mode.quietFx, context()) }
        }
        if s.phase == .paused, e == .interruptionEnded || e == .tap || e == .foreground {
            expect(!([.off, .paused].contains(next.phase)), context())
        }
        if next.phase == .paused, s.phase != .paused {
            if case .hearingFailed = e {} else { expect(e == .interrupted, context()) }
        }

        // 5. Only the open chat.
        for effect in fx { if let c = chat(of: effect) { expect(c == s.chat, context()) } }
        if s.phase != .off { expect(next.chat == s.chat, context()) }
        let other: String? = switch e {
        case let .turnStarted(c), let .turnFinished(c, _, _), let .asked(c, _), let .askClosed(c): c
        default: nil
        }
        if let other, other != s.chat {
            expect(next == s, context())
            expect(fx.isEmpty, context())
        }

        // 6. Approvals need a clear yes.
        for case let .decide(_, id, .allow, words) in fx {
            expect(Mode.verdict(words) == .allow, context())
            expect(s.phase == .listening(.approval(id)), context())
            expect(s.prompt?.purpose == .approval(id), context())
            expect(s.promptRead, context())
        }
        return problems
    }

    func testRandomTracesKeepEveryProperty() {
        var rng = Generator(state: 20261212)
        var steps = 0, sends = 0, allows = 0, drafts = 0
        for _ in 0 ..< 2000 {
            var mode = Mode()
            var sentIds: [Int] = []
            for _ in 0 ..< 60 {
                let event = randomEvent(mode, &rng)
                let before = mode
                let effects = mode.handle(event)
                let problems = check(before, event, mode, effects)
                if !problems.isEmpty { return XCTFail(problems.joined(separator: "\n")) }
                for effect in effects {
                    switch effect {
                    case let .send(_, id, _): sentIds.append(id); sends += 1
                    case .decide(_, _, .allow, _): allows += 1
                    case .draft: drafts += 1
                    default: break
                    }
                }
                steps += 1
            }
            // No message id is ever sent twice, and ids are consecutive.
            XCTAssertEqual(sentIds, Array(0 ..< sentIds.count))
        }
        // The random traces really reach the interesting cases.
        XCTAssertGreaterThan(sends, 100)
        XCTAssertGreaterThan(allows, 20)
        XCTAssertGreaterThan(drafts, 100)
        XCTAssertEqual(steps, 120_000)
    }

    // MARK: - Reading aloud

    func testSummaryIsTheFirstParagraph() {
        let reply = """
        The duplicate receipts came from the retry, not the webhook.

        ```ts
        await mail.send(receipt)
        ```

        I changed three things.
        """
        XCTAssertEqual(VoiceText.summary(reply), "The duplicate receipts came from the retry, not the webhook.")
        XCTAssertEqual(VoiceText.summary("```\ncode only\n```\n\nAfter the code."), "After the code.")
        XCTAssertEqual(VoiceText.summary("- **One key** per receipt."), "One key per receipt.")
        let long = String(repeating: "This sentence is long enough. ", count: 30)
        let clipped = VoiceText.summary(long)
        XCTAssertLessThanOrEqual(clipped.count, 320)
        XCTAssertTrue(clipped.hasSuffix("."))
        XCTAssertEqual(VoiceText.summary(""), "")
    }

    private func session(_ extra: [String: Any]) throws -> SessionRecord {
        var row: [String: Any] = [
            "id": "s", "kind": ["claudeCode": [String: String]()], "cwd": "/repo", "projectID": "/repo", "title": "s",
            "status": ["idle": [String: String]()], "createdAt": 0, "updatedAt": 0, "pinned": false,
        ]
        row.merge(extra) { $1 }
        return try JSONDecoder().decode(SessionRecord.self, from: JSONSerialization.data(withJSONObject: row))
    }

    @MainActor
    func testPromptsAreReadPlainly() throws {
        let approval = try session(["approval": ["id": "ap_1", "title": "Run a command", "detail": "pnpm db:migrate --env staging"]])
        XCTAssertEqual(VoiceText.prompt(of: approval, agent: "Opus 5.5"), Mode.Prompt(
            purpose: .approval("ap_1"), text: "Opus 5.5 asks to run a command: pnpm db:migrate --env staging. Say allow or deny."))
        let ask = try session(["ask": ["id": "ask_1", "questions": [["question": "Which photos should dim?", "options": [
            ["label": "All of them"], ["label": "Only bright ones"], ["label": "None"]]]]]])
        XCTAssertEqual(VoiceText.prompt(of: ask, agent: "Opus"), Mode.Prompt(
            purpose: .ask("ask_1", options: ["All of them", "Only bright ones", "None"]),
            text: "Which photos should dim? All of them, Only bright ones, or None."))
        XCTAssertNil(VoiceText.prompt(of: try session([:]), agent: "Opus"))
    }

    func testAPauseMidSentenceDoesNotSend() {
        XCTAssertFalse(VoiceDriver.utteranceEnded(sinceWords: .milliseconds(1500), sinceLoud: .seconds(5)))
        XCTAssertTrue(VoiceDriver.utteranceEnded(sinceWords: .milliseconds(2600), sinceLoud: .seconds(3)))
        // Still loud: wait, but not forever.
        XCTAssertFalse(VoiceDriver.utteranceEnded(sinceWords: .seconds(3), sinceLoud: .milliseconds(100)))
        XCTAssertTrue(VoiceDriver.utteranceEnded(sinceWords: .seconds(6), sinceLoud: .milliseconds(100)))
    }
}
