@testable import DiriPhone
import UIKit
import XCTest

/// The agent's questions answered from the composer, one question at a time.
@MainActor
final class QuestionCardTests: XCTestCase {
    private let ask = AgentAsk(id: "ask_3", questions: [
        .init(header: "Photos", question: "Which photos should dim?", multiSelect: false, options: [.init(label: "All of them"), .init(label: "Only bright ones")]),
        .init(header: "Code", question: "Which code gets the dark theme?", multiSelect: true, options: [.init(label: "Inline code"), .init(label: "Diffs")]),
        .init(header: "Switch", question: "When should it switch?", multiSelect: false, options: [.init(label: "With the system"), .init(label: "At sunset")]),
    ])
    private var sent: [[QuestionCard.Answer]] = []

    private func card(_ ask: AgentAsk? = nil, _ progress: QuestionCard.Progress = .init(holds: true)) -> QuestionCard {
        QuestionCard(ask ?? self.ask, progress: progress, onAnswer: { [weak self] in self?.sent.append($0) }, onClose: {})
    }

    private func flat(_ answers: [QuestionCard.Answer]) -> [String] {
        answers.map { "\($0.question) | \($0.labels.joined(separator: ", ")) | \($0.text ?? "-")" }
    }

    private func button(_ card: UIView, _ name: String) -> UIButton? {
        for view in card.subviews {
            if let button = view as? UIButton, !button.isHidden,
               button.accessibilityIdentifier == name || button.accessibilityLabel?.hasPrefix(name) == true || button.title(for: .normal) == name {
                return button
            }
            if let found = button(view, name) { return found }
        }
        return nil
    }

    private func tap(_ card: UIView, _ name: String) throws {
        try XCTUnwrap(button(card, name), name).sendActions(for: .touchUpInside)
    }

    /// A single choice moves on after a moment, long enough to see it.
    private func pick(_ card: QuestionCard, _ name: String) async throws {
        let step = card.progress.step
        try tap(card, name)
        for _ in 0 ..< 50 where card.progress.step == step && sent.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    }

    func testTypedWordsAnswerOnlyTheirQuestion() {
        let card = card()
        card.send("Only the hero photos")
        XCTAssertTrue(sent.isEmpty, "nothing goes until the last question")
        XCTAssertEqual(card.progress.step, 1)
        XCTAssertEqual(card.progress.box, "")
        card.send("Diffs only")
        card.send("Friday")
        XCTAssertEqual(sent.map(flat), [[
            "Which photos should dim? |  | Only the hero photos",
            "Which code gets the dark theme? |  | Diffs only",
            "When should it switch? |  | Friday",
        ]])
    }

    /// Submit sends what the composer quotes, as its send button does.
    func testNextSendsTheQuotesToo() throws {
        let code = AgentAsk(id: "a", questions: [ask.questions[1], ask.questions[1]])
        let card = card(code)
        var taken = 0
        card.onQuotesTaken = { taken += 1 }
        let next = try XCTUnwrap(button(card, "question-next"))
        XCTAssertFalse(next.isEnabled)
        card.quotes = [ChatQuote(text: "a line")]
        XCTAssertTrue(next.isEnabled, "a quote alone is an answer, as in the composer")
        try tap(card, "Diffs")
        card.edit("not this one")
        try tap(card, "question-next")
        XCTAssertEqual(taken, 1)
        XCTAssertEqual(card.quotes, [])
        XCTAssertFalse(next.isEnabled, "sent once")
        try tap(card, "Inline code")
        try tap(card, "question-next")
        XCTAssertEqual(taken, 1)
        XCTAssertEqual(sent.map(flat), [[
            "Which code gets the dark theme? |  | > a line\n\nDiffs, not this one",
            "Which code gets the dark theme? | Inline code | -",
        ]])
    }

    /// Text that was in the composer before the card is the person's, and so is what it quotes.
    func testNextLeavesADraftsQuotes() throws {
        let card = card(AgentAsk(id: "a", questions: [ask.questions[1]]), .init(holds: false))
        card.quotes = [ChatQuote(text: "a line")]
        try tap(card, "Diffs")
        try tap(card, "question-next")
        XCTAssertEqual(card.quotes.map(\.text), ["a line"])
        XCTAssertEqual(sent.map(flat), [["Which code gets the dark theme? | Diffs | -"]])
    }

    func testASingleQuestionStillGoesAtOnce() {
        let card = card(AgentAsk(id: "a", questions: [ask.questions[0]]))
        card.send("Hero only")
        XCTAssertEqual(sent.map(flat), [["Which photos should dim? |  | Hero only"]])
    }

    func testGoingBackShowsTheTypedAnswer() throws {
        let card = card()
        card.send("Hero only")
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "Hero only", "back in the composer, ready to edit")
        card.edit("Hero only") // unchanged, sent again: kept
        card.send("Hero only")
        try tap(card, "Back")
        card.edit("Hero and avatars") // edited: replaces it
        card.send("Hero and avatars")
        try tap(card, "Inline code")
        try tap(card, "question-next")
        card.send("Friday")
        XCTAssertEqual(sent.map(flat), [[
            "Which photos should dim? |  | Hero and avatars",
            "Which code gets the dark theme? | Inline code | -",
            "When should it switch? |  | Friday",
        ]])
    }

    func testAPickReplacesATypedAnswer() async throws {
        let card = card()
        card.send("Hero only")
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "Hero only")
        try await pick(card, "All of them")
        XCTAssertEqual(card.progress.step, 1)
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "", "the restored words left the composer")
        XCTAssertNil(card.progress.own[0])
        XCTAssertEqual(card.progress.picked[0], ["All of them"])
    }

    func testUnsentWordsStayWithTheirQuestion() async throws {
        let card = card()
        try await pick(card, "All of them")
        try tap(card, "Diffs")
        try tap(card, "question-next")
        card.edit("Fri") // typed on question 3, not sent
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "", "question 2 has its picks, not question 3's words")
        try tap(card, "question-next")
        XCTAssertEqual(card.progress.box, "Fri")
        try await pick(card, "At sunset")
        XCTAssertEqual(sent.map(flat), [[
            "Which photos should dim? | All of them | -",
            "Which code gets the dark theme? | Diffs | -",
            "When should it switch? | At sunset | -",
        ]], "unsent words never become an answer")
        XCTAssertEqual(card.progress.unsent, "Fri", "and are given back")
    }

    /// Next on a multiple-choice question sends the picks and the words as one answer, the way
    /// the Mac reads it: `text` wins over `labels`.
    func testWordsAndPicksGoTogether() async throws {
        let card = card()
        try await pick(card, "All of them")
        try tap(card, "Diffs")
        card.edit("also e2e")
        XCTAssertEqual(card.progress.box, "also e2e", "ticking keeps unsent words in the box")
        try tap(card, "Inline code")
        XCTAssertEqual(card.progress.box, "also e2e")
        try tap(card, "question-next")
        XCTAssertEqual(card.progress.step, 2)
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "Inline code, Diffs, also e2e", "the whole answer, ready to edit")
        XCTAssertEqual(card.progress.picked[1], [])
        try tap(card, "question-next")
        try await pick(card, "At sunset")
        XCTAssertEqual(sent.map(flat), [[
            "Which photos should dim? | All of them | -",
            "Which code gets the dark theme? |  | Inline code, Diffs, also e2e",
            "When should it switch? | At sunset | -",
        ]])
        XCTAssertEqual(card.progress.unsent, "")
    }

    /// Typed right after a pick, before the card moves on: it is the next question's, after
    /// what that question already has.
    func testTypedAfterAPickIsForTheNext() async throws {
        let card = card()
        card.send("Hero only")
        card.send("Diffs")
        try tap(card, "Back")
        try tap(card, "Back")
        try tap(card, "All of them")
        XCTAssertEqual(card.progress.box, "", "the replaced answer left the composer")
        card.edit("!")
        XCTAssertEqual(card.progress.step, 0)
        for _ in 0 ..< 50 where card.progress.step == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(card.progress.step, 1)
        XCTAssertEqual(card.progress.box, "Diffs!")
        XCTAssertNil(card.progress.typed[0])
    }

    /// Words passed over for a pick were not sent: they stay with their question, and are given
    /// back once the answers go.
    func testWordsPassedOverForAPickAreKept() async throws {
        let card = card()
        card.edit("Hero only, maybe")
        try tap(card, "Only bright ones")
        XCTAssertEqual(card.progress.box, "", "not sent: out of the composer")
        for _ in 0 ..< 50 where card.progress.step == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try tap(card, "Back")
        XCTAssertEqual(card.progress.box, "Hero only, maybe", "kept with its question")
        XCTAssertEqual(card.progress.picked[0], ["Only bright ones"])
        try await pick(card, "Only bright ones") // the words stay where they were
        XCTAssertEqual(card.progress.step, 1)
        card.send("Diffs")
        card.edit("Tonight")
        try await pick(card, "With the system")
        XCTAssertEqual(sent.map(flat).first?.first, "Which photos should dim? | Only bright ones | -")
        XCTAssertEqual(card.progress.unsent, "Hero only, maybe\nTonight")
    }

    /// The last pick could not be sent: the words come back to the composer.
    func testAFailedPickKeepsTheWords() async throws {
        let card = card(AgentAsk(id: "a", questions: [ask.questions[0]]))
        card.edit("Hero only")
        try await pick(card, "All of them")
        XCTAssertEqual(sent.count, 1)
        card.reopen()
        XCTAssertEqual(card.progress.box, "Hero only")
    }

    func testEmptyingWithdrawsTheTypedAnswer() async throws {
        let card = card()
        card.send("Hero only")
        try tap(card, "Back")
        card.edit("")
        XCTAssertNil(card.progress.own[0])
        try await pick(card, "Only bright ones")
        card.send("Diffs")
        try tap(card, "Back")
        card.edit("  ") // spaces only: no answer either
        try tap(card, "Back")
        try await pick(card, "Only bright ones")
        XCTAssertEqual(card.progress.step, 1)
        XCTAssertEqual(card.progress.box, "")
        XCTAssertFalse(try XCTUnwrap(button(card, "question-next")).isEnabled, "nothing picked or typed")
        XCTAssertNil(card.progress.own[1])
    }

    /// Next and Submit on a question answered in words send what is in the composer.
    func testNextSendsTheEditedWords() throws {
        let card = card()
        card.send("Hero only")
        card.send("Diffs")
        try tap(card, "Back")
        let next = try XCTUnwrap(button(card, "question-next"))
        XCTAssertTrue(next.isEnabled, "answered in words, nothing picked")
        card.edit("Diffs and inline code")
        next.sendActions(for: .touchUpInside)
        XCTAssertEqual(card.progress.step, 2)
        XCTAssertEqual(card.progress.own[1], "Diffs and inline code")
        // The last question, multiple choice, answered in words: Submit sends the box.
        let last = AgentAsk(id: "b", questions: [ask.questions[0], ask.questions[1]])
        let other = self.card(last)
        other.send("Hero only")
        other.edit("Every block")
        try tap(other, "question-next")
        XCTAssertEqual(sent.map(flat).last, ["Which photos should dim? |  | Hero only", "Which code gets the dark theme? |  | Every block"])
    }

    /// Text that was in the composer before the card came is the person's.
    func testThePersonsWordsAreLeftAlone() async throws {
        let card = card(nil, .init(holds: false))
        try await pick(card, "All of them")
        card.edit("Also check the icons")
        XCTAssertFalse(card.progress.holds)
        try tap(card, "Back")
        XCTAssertNil(card.progress.typed[0], "nothing of the card's was put in")
        card.edit("")
        XCTAssertTrue(card.progress.holds, "emptied: from now on the composer has the card's words")
    }

    /// Rebuilt from what the chat kept, the card is where it was.
    func testTheCardIsRebuiltWhereItWas() throws {
        let first = card()
        first.send("Hero only")
        first.edit("Diffs")
        let second = card(nil, first.progress)
        XCTAssertEqual(second.progress.step, 1)
        XCTAssertEqual(second.progress.box, "Diffs")
        try tap(second, "Back")
        XCTAssertEqual(second.progress.box, "Hero only")
    }

    /// Not sent: the card opens again with the words that were sent.
    func testAFailedSendGivesTheWordsBack() {
        let card = card(AgentAsk(id: "a", questions: [ask.questions[0]]))
        card.send("Hero only")
        XCTAssertEqual(card.progress.box, "")
        XCTAssertFalse(card.isUserInteractionEnabled)
        card.reopen()
        XCTAssertTrue(card.isUserInteractionEnabled)
        XCTAssertEqual(card.progress.box, "Hero only")
    }

    /// Diri 1.0's terminal menu only understands its options.
    func testTheTerminalMenuStillTakesAPick() async throws {
        let menu = card(AgentAsk(id: "menu", questions: [.init(header: nil, question: "Allow?", multiSelect: false, options: [.init(label: "Yes"), .init(label: "No")])]), .init())
        try await pick(menu, "No")
        XCTAssertEqual(sent.first?.first?.labels, ["No"])
    }
}
