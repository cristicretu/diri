import XCTest
@testable import DiriPhone

final class CompletionTriggerTests: XCTestCase {
    /// The trigger where "|" stands in `marked`.
    private func trigger(_ marked: String) -> CompletionTrigger? {
        let parts = split(marked)
        return .at(parts.cursor, in: parts.text)
    }

    private func split(_ marked: String) -> (text: String, cursor: Int) {
        let at = (marked as NSString).range(of: "|")
        return ((marked as NSString).replacingCharacters(in: at, with: ""), at.location)
    }

    /// `text` after an edit, with "|" at the cursor.
    private func applied(_ edit: CompletionTrigger.Edit, to text: String) -> String {
        let changed = NSMutableString(string: (text as NSString).replacingCharacters(in: edit.range, with: edit.text))
        changed.insert("|", at: edit.cursor)
        return changed as String
    }

    func testASlashStartsACommand() {
        XCTAssertEqual(trigger("/|"), .init(kind: .command, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(trigger("/rev|"), .init(kind: .command, query: "rev", range: NSRange(location: 0, length: 4)))
        XCTAssertEqual(trigger("fix this with /code-r|")?.query, "code-r")
        XCTAssertEqual(trigger("first line\n/x|")?.query, "x")
        XCTAssertEqual(trigger("\t/x|")?.query, "x")
        XCTAssertEqual(trigger("/store:ref|"), .init(kind: .command, query: "store:ref", range: NSRange(location: 0, length: 10)))
    }

    func testPathsAreNotCommands() {
        for text in ["src/main|", "/usr/bin|", "https://|", "https://diri|", "a /b/c|", "/review |", "/review now|", "|/review", "1/2|", "//|"] {
            XCTAssertNil(trigger(text), text)
        }
    }

    func testAColonStartsASkill() {
        XCTAssertEqual(trigger(":|"), .init(kind: .skill, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(trigger("please :better-u|"), .init(kind: .skill, query: "better-u", range: NSRange(location: 7, length: 9)))
        XCTAssertEqual(trigger("a\n:v1.2_x|")?.query, "v1.2_x")
    }

    func testTimesLinksAndEmojiAreNotSkills() {
        for text in ["https:|", "https://x|", "10:30|", "at 10:|", "foo:bar|", "::foo|", ":)|", "note: |", ":a b|", ":ș|", "|"] {
            XCTAssertNil(trigger(text), text)
        }
    }

    func testTheCursorInsideAWord() {
        // Only what is before it is searched for; all of it is replaced.
        XCTAssertEqual(trigger("run /rev|iew now"), .init(kind: .command, query: "rev", range: NSRange(location: 4, length: 7)))
        XCTAssertEqual(trigger("run :de|ploy now"), .init(kind: .skill, query: "de", range: NSRange(location: 4, length: 7)))
        XCTAssertNil(trigger("ru|n /review"))
    }

    func testPlacesAreCountedAsTextViewsCount() {
        XCTAssertEqual(trigger("👩‍💻 /re|")?.range, NSRange(location: ("👩‍💻 " as NSString).length, length: 3))
        XCTAssertNil(CompletionTrigger.at(9, in: "/x"))
        XCTAssertNil(CompletionTrigger.at(-1, in: "/x"))
    }

    func testChoosingACommand() throws {
        for (before, after) in [("/rev|", "/review |"), ("please /rev| the diff", "please /review |the diff"),
                                ("/r|ev\nmore", "/review\n|more"), ("👋🏽 /|", "👋🏽 /review |")] {
            let (text, _) = split(before)
            XCTAssertEqual(applied(try XCTUnwrap(trigger(before)).completing("review", in: text), to: text), after)
        }
    }

    func testExpandingASkill() throws {
        for (before, after) in [(":dep|", "Ship 🚀 it.\nThen rest.|"), ("first :de|ploy, then rest", "first Ship 🚀 it.\nThen rest.|, then rest")] {
            let (text, _) = split(before)
            XCTAssertEqual(applied(try XCTUnwrap(trigger(before)).expanding("Ship 🚀 it.\nThen rest."), to: text), after)
        }
    }

    // MARK: - Filtering

    private let list = DiriClient.SkillList(
        commands: [.init(name: "init", description: "Describe the project"), .init(name: "code-review", description: "Read a diff"),
                   .init(name: "review", description: "Check the branch", argumentHint: "<branch>"), .init(name: "ship", description: "Review, then deploy")],
        skills: [.init(name: "deploy", description: "Ship it")]
    )

    private func names(_ kind: CompletionTrigger.Kind, _ query: String) -> [String] {
        CompletionItem.matching(.init(kind: kind, query: query, range: NSRange()), in: list).map(\.title)
    }

    func testNamesComeBeforeDescriptions() {
        XCTAssertEqual(names(.command, ""), ["/init", "/code-review", "/review", "/ship"], "the agent's order")
        XCTAssertEqual(names(.command, "rev"), ["/review", "/code-review", "/ship"])
        XCTAssertEqual(names(.command, "REVIEW"), ["/review", "/code-review", "/ship"])
        XCTAssertEqual(names(.command, "crv"), ["/code-review"], "letters in order, as on the Mac")
        XCTAssertEqual(names(.command, "zzz"), [])
        XCTAssertEqual(names(.skill, "ship"), [":deploy"], "by its description")
        XCTAssertEqual(names(.skill, "s"), [], "one letter is not enough for a description")
    }

    func testMatchScoresAreTheMacs() {
        XCTAssertEqual(CompletionMatch.score("", in: "x"), 0)
        XCTAssertEqual(CompletionMatch.score("review", in: "review"), 100 + 24 + 60 + 80)
        XCTAssertEqual(CompletionMatch.score("rev", in: "review"), 100 + 12 + 60 - 3)
        XCTAssertEqual(CompletionMatch.score("rev", in: "code-review"), 100 + 12 + 35 - 8)
        XCTAssertEqual(CompletionMatch.score("view", in: "review"), 100 + 16 - 2)
        XCTAssertEqual(CompletionMatch.score("ab", in: "a-b"), 14 + 14)
        XCTAssertNil(CompletionMatch.score("ab", in: "a-b", scattered: false))
        XCTAssertNil(CompletionMatch.score("longer", in: "long"))
    }
}

/// What the list does while someone types.
@MainActor
final class CompletionPickerTests: XCTestCase {
    private struct Lost: Error {}

    private var picker: CompletionPicker!
    private var text = "", loads = 0, failures = 0
    private var answer: Result<DiriClient.SkillList, Error> = .success(.init(
        commands: [.init(name: "review"), .init(name: "reset")], skills: [.init(name: "deploy", description: ""), .init(name: "tidy", description: "")]
    ))
    private var expand: @MainActor (String) async throws -> String = { "Body of \($0) /re" }

    override func setUp() async throws {
        picker = CompletionPicker()
        picker.onEdit = { [unowned self] edit in
            text = (text as NSString).replacingCharacters(in: edit.range, with: edit.text)
            picker.sync(text, cursor: edit.cursor)
        }
        picker.onError = { [unowned self] _ in failures += 1 }
        use("claude")
    }

    private func use(_ key: String) {
        picker.source = CompletionSource(key: key) { [unowned self] in
            loads += 1
            return try answer.get()
        } expand: { [unowned self] name in
            .init(name: name, body: try await expand(name))
        }
    }

    private func type(_ words: String) {
        text = words
        picker.sync(words, cursor: (words as NSString).length)
    }

    private func wait(_ what: String, until done: () -> Bool) async {
        for _ in 0 ..< 200 where !done() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(done(), what)
    }

    func testOpensNarrowsAndCloses() async {
        type("/")
        await wait("opens when the list arrives") { self.picker.isOpen }
        XCTAssertEqual(picker.view.items.map(\.title), ["/review", "/reset"])
        type("/rev")
        XCTAssertEqual(picker.view.items.map(\.title), ["/review"])
        type("/revx")
        XCTAssertFalse(picker.isOpen)
        type("/re")
        XCTAssertTrue(picker.isOpen)
        picker.sync("/re", cursor: nil)
        XCTAssertFalse(picker.isOpen, "nobody is typing")
        XCTAssertEqual(loads, 1)
    }

    func testAnOlderMacOffersNothing() async {
        picker.source = nil
        type("/")
        picker.prepare()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(picker.isOpen)
        XCTAssertEqual(loads, 0)
    }

    func testKeysMoveAndChoose() async {
        type("/re")
        await wait("open") { self.picker.isOpen }
        XCTAssertEqual(picker.view.selectedItem?.name, "reset", "the closest name first")
        picker.press(.down)
        XCTAssertEqual(picker.view.selectedItem?.name, "review")
        picker.press(.down)
        XCTAssertEqual(picker.view.selectedItem?.name, "reset", "round to the top")
        picker.press(.up)
        picker.press(.choose)
        XCTAssertEqual(text, "/review ")
        XCTAssertFalse(picker.isOpen)
    }

    func testSentAwayForThisWordOnly() async {
        type("/")
        await wait("open") { self.picker.isOpen }
        picker.press(.dismiss)
        XCTAssertFalse(picker.isOpen)
        type("/re")
        XCTAssertFalse(picker.isOpen, "still the same word")
        type("/re and /")
        XCTAssertTrue(picker.isOpen, "another one")
    }

    func testExpandingPutsTheBodyInPlace() async {
        type("please :dep")
        await wait("open") { self.picker.isOpen }
        picker.press(.choose)
        XCTAssertTrue(picker.isExpanding)
        XCTAssertTrue(picker.view.busy)
        await wait("expanded") { !self.picker.isExpanding }
        XCTAssertEqual(text, "please Body of deploy /re")
        XCTAssertFalse(picker.isOpen, "its last word is not being typed")
    }

    func testTypingOnCancelsAnExpansion() async {
        expand = { _ in try await Task.sleep(for: .milliseconds(40)); return "late" }
        type(":dep")
        await wait("open") { self.picker.isOpen }
        picker.press(.choose)
        type(":depl")
        XCTAssertFalse(picker.isExpanding)
        XCTAssertFalse(picker.view.busy)
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(text, ":depl")
        XCTAssertEqual(failures, 0)
    }

    func testAFailedExpansionLeavesTheWords() async {
        expand = { _ in throw Lost() }
        type(":dep")
        await wait("open") { self.picker.isOpen }
        picker.press(.choose)
        await wait("said") { self.failures == 1 }
        XCTAssertEqual(text, ":dep")
        XCTAssertFalse(picker.isExpanding)
        XCTAssertTrue(picker.isOpen, "to try again")
    }

    func testStaysClosedWithoutRoomForARow() async {
        let field = CGRect(x: 15, y: 500, width: 360, height: 94)
        // As a page does: the list asks to be placed when it opens or closes.
        var top: CGFloat = 0
        picker.onLayout = { [unowned self] in picker.place(over: field, top: top) }
        type("/re")
        await wait("open") { self.picker.isOpen }
        let row = picker.view.frame.height / 2

        top = 500 - row
        picker.place(over: field, top: top)
        XCTAssertFalse(picker.isOpen, "less than a row is left over the field")
        XCTAssertFalse(picker.view.isUserInteractionEnabled)
        picker.press(.choose)
        XCTAssertEqual(text, "/re", "nothing is chosen unseen")
        type("/rev")
        XCTAssertFalse(picker.isOpen)

        top = 0
        picker.place(over: field, top: top)
        XCTAssertTrue(picker.isOpen, "back once there is room")
        XCTAssertEqual(picker.view.items.map(\.title), ["/review"])
        XCTAssertGreaterThan(picker.view.frame.height, 44)
    }

    func testAnotherAgentHasItsOwnList() async {
        type("/re")
        await wait("open") { self.picker.isOpen }
        use("claude")
        XCTAssertEqual(loads, 1, "the same list is not asked for again")
        answer = .success(.init(commands: [.init(name: "resume")]))
        use("codex")
        XCTAssertFalse(picker.isOpen, "the old agent's list goes at once")
        await wait("the new one") { self.picker.isOpen }
        XCTAssertEqual(picker.view.items.map(\.name), ["resume"])
        XCTAssertEqual(loads, 2)
    }

    func testAFailedListIsAskedForAgain() async {
        let good = answer
        answer = .failure(Lost())
        type("/")
        await wait("asked") { self.loads == 1 }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(picker.isOpen)
        answer = good
        type("/r")
        await wait("open") { self.picker.isOpen }
        XCTAssertEqual(failures, 0, "nothing is said about it")
    }

    func testAKeyboardsKeysAreTheListsWhileItIsOpen() throws {
        let field = ComposerField()
        var picked: [CompletionPicker.Key] = [], sent = 0, open = true
        field.isPicking = { open }
        field.onPick = { picked.append($0) }
        field.onReturn = { _ in sent += 1 }
        func press(_ input: String) throws {
            let command = try XCTUnwrap(field.keyCommands?.first { $0.input == input && $0.modifierFlags.isEmpty })
            XCTAssertTrue(command.wantsPriorityOverSystemBehavior)
            field.perform(command.action)
        }
        for input in [UIKeyCommand.inputDownArrow, UIKeyCommand.inputUpArrow, "\t", UIKeyCommand.inputEscape, "\r"] { try press(input) }
        XCTAssertEqual(picked, [.down, .up, .choose, .dismiss, .choose])
        XCTAssertEqual(sent, 0, "Return chooses, and does not send")

        open = false
        XCTAssertEqual(field.keyCommands?.count, 3, "the other keys are the text's again")
        try press("\r")
        XCTAssertEqual(sent, 1)
    }

    func testShowsHalfARowWhenThereAreMore() {
        let list = CompletionList(), field = CGRect(x: 15, y: 500, width: 360, height: 94)
        func height(_ count: Int, top: CGFloat = 0) -> CGFloat {
            list.set((0 ..< count).map { .init(kind: .command, name: "c\($0)", hint: nil, detail: "") }, for: nil, busy: false)
            list.place(over: field, top: top)
            return list.frame.height
        }
        let one = height(1), two = height(2), row = two - one
        XCTAssertGreaterThanOrEqual(row, 44)
        XCTAssertEqual(height(5), one + row * 3.5, accuracy: 0.5)
        XCTAssertEqual(height(50), height(5))
        XCTAssertLessThan(list.frame.maxY, field.minY)
        _ = height(50, top: 420)
        XCTAssertGreaterThanOrEqual(list.frame.minY, 420, "never past the top")
    }
}
