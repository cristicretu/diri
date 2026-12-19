@testable import DiriPhone
import UIKit
import XCTest

/// How tall the agent's question may be, and that all of it can be reached.
@MainActor
final class QuestionCardHeightTests: XCTestCase {
    private var scale: CGFloat = 0

    override func setUp() async throws { scale = Odin.scale }
    override func tearDown() async throws { Odin.scale = scale }

    private func fit(question: CGFloat = 40, options: CGFloat, room: CGFloat) -> (height: CGFloat, questionScrolls: Bool) {
        QuestionCard.fit(head: 30, question: question, options: options, foot: 50, room: room)
    }

    // MARK: - The rule

    func testACardThatFitsIsShownWhole() {
        XCTAssertEqual(fit(options: 200, room: 1000).height, 320)
        XCTAssertEqual(fit(options: 480, room: 1000).height, 600, "up to the share of the room it may take")
        XCTAssertFalse(fit(options: 480, room: 1000).questionScrolls)
    }

    func testATallCardLeavesTheChatInSight() {
        let tall = fit(options: 5000, room: 1000)
        XCTAssertEqual(tall.height, 600)
        XCTAssertFalse(tall.questionScrolls)
    }

    func testLittleRoomKeepsAFewLinesOfOptions() {
        let few = Odin.pt(60)
        let short = fit(options: 5000, room: 120 + few)
        XCTAssertEqual(short.height, 120 + few)
        XCTAssertFalse(short.questionScrolls)
        XCTAssertEqual(fit(options: 20, room: 140).height, 140, "options shorter than that need no more than they are")
    }

    func testAQuestionTallerThanTheRoomScrollsToo() {
        let long = fit(question: 3000, options: 5000, room: 1000)
        XCTAssertEqual(long.height, 600)
        XCTAssertTrue(long.questionScrolls)
        XCTAssertEqual(fit(question: 300, options: 5000, room: 200).height, 200, "little room is all used")
        XCTAssertEqual(fit(question: 300, options: 5000, room: 0).height, 80 + Odin.pt(60), "and never less than a few lines")
    }

    // MARK: - The card

    private func ask(_ count: Int, words: Int, question: String = "Which way?", many: Bool = false) -> AgentAsk {
        let options = (1 ... count).map { AgentAsk.Option(label: "Option \($0)", description: String(repeating: "word ", count: words)) }
        return AgentAsk(id: "a", questions: [
            .init(header: "First", question: question, multiSelect: many, options: options),
            .init(header: "Second", question: "And then?", multiSelect: true, options: options),
        ])
    }

    private func lay(_ card: QuestionCard, width: CGFloat = 360, room: CGFloat) {
        card.room = room
        card.frame = CGRect(x: 0, y: 0, width: width, height: card.height(width))
        card.layoutIfNeeded()
    }

    private func all<V: UIView>(_ type: V.Type, in view: UIView) -> [V] {
        view.subviews.flatMap { ($0 as? V).map { [$0] } ?? all(type, in: $0) }
    }

    private func list(_ card: QuestionCard) throws -> UIScrollView { try XCTUnwrap(all(UIScrollView.self, in: card).first) }

    private func button(_ card: UIView, _ name: String) throws -> UIButton {
        func find(_ view: UIView) -> UIButton? {
            for part in view.subviews {
                if let button = part as? UIButton, button.accessibilityLabel?.hasPrefix(name) == true || button.title(for: .normal) == name { return button }
                if let found = find(part) { return found }
            }
            return nil
        }
        return try XCTUnwrap(find(card), name)
    }

    private func card(_ ask: AgentAsk) -> QuestionCard { QuestionCard(ask, onAnswer: { _ in }, onClose: {}) }

    func testAShortCardDoesNotScroll() throws {
        let card = card(ask(3, words: 4))
        lay(card, room: 900)
        let list = try list(card)
        XCTAssertFalse(list.isScrollEnabled)
        XCTAssertEqual(list.contentSize.height, list.bounds.height, accuracy: 0.5)
    }

    func testATallCardScrollsToItsLastOption() throws {
        let card = card(ask(9, words: 40))
        lay(card, room: 700)
        XCTAssertEqual(card.bounds.height, 420, accuracy: 0.5)
        let list = try list(card), last = try button(card, "Option 9")
        XCTAssertTrue(list.isScrollEnabled)
        XCTAssertEqual(last.frame.maxY, list.contentSize.height, accuracy: 0.5, "nothing is cut from the end")
        XCTAssertTrue(list.touchesShouldCancel(in: last), "a drag on an option scrolls")
        last.accessibilityElementDidBecomeFocused()
        XCTAssertTrue(list.bounds.insetBy(dx: 0, dy: -0.5).contains(last.frame), "VoiceOver brings what it reads into view")
        let middle = card.convert(CGPoint(x: last.bounds.midX, y: last.bounds.maxY - 12), from: last)
        XCTAssertTrue(card.hitTest(middle, with: nil) === last, "a tap lands on the option under it")
    }

    func testGoingBackShowsWhatWasPicked() async throws {
        let card = card(ask(9, words: 40, many: true))
        lay(card, room: 700)
        try button(card, "Option 8").sendActions(for: .touchUpInside)
        try button(card, "Next").sendActions(for: .touchUpInside)
        lay(card, room: 700)
        XCTAssertEqual(try list(card).contentOffset.y, 0, "the next question starts at its first option")
        try button(card, "Back").sendActions(for: .touchUpInside)
        lay(card, room: 700)
        let list = try list(card)
        XCTAssertTrue(list.bounds.contains(try button(card, "Option 8").frame), "the answer given before is in view")
    }

    func testANewWidthKeepsThePlace() throws {
        let card = card(ask(9, words: 40))
        lay(card, room: 700)
        let list = try list(card), fifth = try button(card, "Option 5")
        list.contentOffset.y = fifth.frame.minY
        lay(card, width: 620, room: 300)
        XCTAssertEqual(list.contentOffset.y, fifth.frame.minY, accuracy: 1)
    }

    func testTheKeyboardKeepsThePlace() throws {
        Odin.scale = 1.2 * 1.45
        let card = card(ask(9, words: 20, question: String(repeating: "Which way should it go? ", count: 8)))
        lay(card, room: 700)
        let list = try list(card), fifth = try button(card, "Option 5")
        let question = try XCTUnwrap(all(UILabel.self, in: card).first { $0.text?.hasPrefix("Which way") == true })
        XCTAssertFalse(question.isDescendant(of: list))
        list.contentOffset.y = fifth.frame.minY + 10
        lay(card, room: 330)
        XCTAssertTrue(question.isDescendant(of: list), "the keyboard leaves no room for the question")
        XCTAssertEqual(list.contentOffset.y, fifth.frame.minY + 10, accuracy: 1)
        lay(card, room: 700)
        XCTAssertFalse(question.isDescendant(of: list))
        XCTAssertEqual(list.contentOffset.y, fifth.frame.minY + 10, accuracy: 1)

        lay(card, room: 330)
        list.contentOffset.y = question.frame.midY
        lay(card, room: 700)
        XCTAssertEqual(list.contentOffset.y, 0, "from part way through the question, the first option")
    }

    func testAnEndlessQuestionScrollsWithItsOptions() throws {
        Odin.scale = 1.2 * 1.45
        let card = card(ask(4, words: 20, question: String(repeating: "Which way should it go? ", count: 60)))
        lay(card, room: 600)
        XCTAssertEqual(card.bounds.height, 360, accuracy: 0.5)
        let list = try list(card)
        let question = try XCTUnwrap(all(UILabel.self, in: list).first { $0.text?.hasPrefix("Which way") == true })
        XCTAssertLessThanOrEqual(question.frame.maxY, try button(card, "Option 1").frame.minY)
        XCTAssertGreaterThanOrEqual(list.frame.minY, try button(card, "Dismiss").frame.maxY, "nothing under the close button")
        lay(card, room: 20000)
        XCTAssertFalse(question.isDescendant(of: list), "back above the options when there is room")
    }
}
