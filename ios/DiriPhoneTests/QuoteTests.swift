import XCTest
@testable import DiriPhone

@MainActor
final class QuoteTests: XCTestCase {
    private func quotes(_ texts: String...) -> [ChatQuote] { texts.map { ChatQuote(text: $0) } }

    // MARK: - What the agent reads (the strings are those of composer_quotes.odin's tests)

    func testAloneAQuoteHasNoNumber() {
        XCTAssertEqual(Quotes.compose(quotes("| a | b |\n|---|---|\n| 1 | 2 |"), " thanks "), "> | a | b |\n> |---|---|\n> | 1 | 2 |\n\nthanks")
        XCTAssertEqual(Quotes.compose(quotes("only"), ""), "> only")
        XCTAssertEqual(Quotes.compose([], " just words\n"), "just words")
        XCTAssertEqual(Quotes.compose([], ""), "")
    }

    func testSeveralOrOneBesidePicturesAreNumbered() {
        XCTAssertEqual(Quotes.compose(quotes("first", "picked words"), "thanks"), "> [1]\n> first\n\n> [2]\n> picked words\n\nthanks")
        XCTAssertEqual(Quotes.compose(quotes("first"), "see", attachments: true), "> [1]\n> first\n\nsee")
        XCTAssertEqual(Quotes.compose([], "see", attachments: true), "see")
    }

    func testBlankLinesStayInTheQuote() {
        XCTAssertEqual(Quotes.compose(quotes("Run:\n\n```sh\nodin test src\n```"), "Why?"), "> Run:\n>\n> ```sh\n> odin test src\n> ```\n\nWhy?")
    }

    func testClip() {
        XCTAssertEqual(Quotes.clip("  hi \n"), "hi")
        XCTAssertEqual(Quotes.clip("a\r\nb"), "a\nb")
        let whole = String(repeating: "x", count: Quotes.longest)
        XCTAssertEqual(Quotes.clip(whole), whole)
        XCTAssertEqual(Quotes.clip(whole + "y"), whole + "…")
        XCTAssertTrue(Quotes.clip("```\n" + whole).hasSuffix("…\n```"), "a cut inside code closes it")
        // Bytes, as on the Mac, and never half a letter.
        XCTAssertEqual(Quotes.clip(String(repeating: "ș", count: 1001)), String(repeating: "ș", count: 1000) + "…")
    }

    func testAddingKeepsTheNewestEight() {
        XCTAssertEqual(Quotes.adding(" \n ", to: []), [])
        let all = (0 ..< 10).reduce([ChatQuote]()) { Quotes.adding("q\($1)", to: $0) }
        XCTAssertEqual(all.map(\.text), (2 ..< 10).map { "q\($0)" })
    }

    /// The Mac cuts a note at its end, where the typed words are.
    func testANoteKeepsTheTypedWords() {
        let long = (1 ... 8).reduce([ChatQuote]()) { Quotes.adding("\($1) " + String(repeating: "word ", count: 600), to: $0) }
        for count in 1 ... 8 {
            let quotes = Array(long.prefix(count)), note = Quotes.note(quotes, " Do not touch prod\n")
            XCTAssertLessThanOrEqual(note.utf8.count, Quotes.longestNote)
            XCTAssertTrue(note.hasSuffix("\n\nDo not touch prod"))
            XCTAssertEqual(Quotes.split(note).quotes.count, count)
            if count < 4 { XCTAssertEqual(note, Quotes.compose(quotes, "Do not touch prod"), "one that fits is not cut") }
        }
        let typed = String(repeating: "x", count: Quotes.longestNote)
        XCTAssertEqual(Quotes.note(long, typed), typed, "no room for quotes")
    }

    // MARK: - Reading a message

    func testPartsOfWhatTheMacSends() {
        let table = "| Library | p50 |\n|---|---|\n| alpha | 83 ms |"
        XCTAssertEqual(Quotes.parts("> | Library | p50 |\n> |---|---|\n> | alpha | 83 ms |\n\nWhy?"), [.quote(table, number: nil), .text("Why?")])
        XCTAssertEqual(Quotes.parts("Make [Image 1] match\n\n> [2]\n> the quoted\n>\n> words\n\nbut smaller"),
                       [.text("Make [Image 1] match"), .quote("the quoted\n\nwords", number: 2), .text("but smaller")])
        XCTAssertEqual(Quotes.parts("> > earlier\n> now\n\nok"), [.quote("> earlier\nnow", number: nil), .text("ok")])
        XCTAssertEqual(Quotes.parts("> a\n\none\n\n> b\n\ntwo"), [.quote("a", number: nil), .text("one"), .quote("b", number: nil), .text("two")])
    }

    func testTypedLinesStayText() {
        for text in ["plain > not a quote", "look:\n> typed by hand", "a\n> [100]\n> b", "a\n> [32]\n> b", "a\n> [2]\nb", ""] {
            XCTAssertEqual(Quotes.parts(text), [.text(text)], text)
        }
    }

    func testWhatIsComposedReadsBack() {
        for (words, typed) in [(["one"], "typed"), (["a\n\nb", "```\ncode\n```"], "x\n\ny"), (["only"], ""), ((1 ... 8).map { "q\($0)" }, "t")] {
            let text = Quotes.compose(words.map { ChatQuote(text: $0) }, typed)
            let back = Quotes.split(text)
            XCTAssertEqual(back.quotes.map(\.text), words)
            XCTAssertEqual(back.typed, typed)
            XCTAssertEqual([back.lead, back.typed].filter { !$0.isEmpty }.joined(separator: "\n\n"), text, "an edit keeps the quotes as they were")
        }
        // More than fit stay text.
        let nine = Quotes.compose((1 ... 9).map { ChatQuote(text: "q\($0)") }, "t")
        XCTAssertEqual(Quotes.split(nine).quotes, [])
        XCTAssertEqual(Quotes.split(nine).typed, nine)
    }

    func testPreviewHasNoMarkdown() {
        XCTAssertEqual(Quotes.preview("## Fix\n\nRun `pnpm test` **now**\n\n- one\n- two\n\n```sh\nls\n```"), "Fix\nRun pnpm test now\n• one\n• two\nls")
    }

    // MARK: - Selections

    func testASelectionKeepsItsParagraphsListsAndCode() {
        let source = "First with `code`.\n\nSecond.\n\n- one\n- two\n1. three"
        let text = Prose.string(MarkdownBlock.parse(source))
        XCTAssertEqual(Prose.markdown(text), source)
        let chip = (text.string as NSString).range(of: "code")
        XCTAssertEqual(Prose.markdown(text.attributedSubstring(from: chip)), "code", "one thing is quoted bare")
    }

    private func menu(_ view: ProseText, _ range: NSRange) -> UIMenu? {
        view.textView(view, editMenuForTextIn: range, suggestedActions: [UIAction(title: "Copy") { _ in }])
    }

    private func find<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
        ((view as? View).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) }
    }

    func testEditMenuOffersQuoteOnlyInAReply() throws {
        let turn = reply("Fix the gap too.")
        let text = try XCTUnwrap(find(ProseText.self, in: turn).first)
        XCTAssertNil(menu(text, NSRange(location: 0, length: 3)), "nowhere to quote to")
        var quoted: [String] = []
        turn.onQuote = { quoted.append($0) }
        let made = try XCTUnwrap(menu(text, NSRange(location: 4, length: 7)))
        XCTAssertEqual(made.children.map(\.title), ["Quote", "Copy"])
        XCTAssertNil(menu(text, NSRange(location: 3, length: 1)), "a space")
        XCTAssertNil(menu(text, NSRange(location: 0, length: 0)))
        (made.children.first as? UIAction)?.performWithSender(nil, target: nil)
        XCTAssertEqual(quoted, ["the gap"])

        let lone = ProseText()
        lone.attributedText = NSAttributedString(string: "a file")
        XCTAssertNil(menu(lone, NSRange(location: 0, length: 1)))
    }

    func testYourOwnMessageIsNotQuotedAndKeepsItsGestures() throws {
        let turn = UserTurn(), window = UIWindow()
        turn.set(.init(text: "Fix the gap too."))
        window.addSubview(turn)
        let text = try XCTUnwrap(find(ProseText.self, in: turn).first)
        XCTAssertNil(menu(text, NSRange(location: 0, length: 3)), "the system's own menu, as it is")
        XCTAssertTrue(text.gestureRecognizerShouldBegin(UILongPressGestureRecognizer()), "holding selects")
        func menus() -> Int { text.interactions.filter { $0 is UIContextMenuInteraction }.count }
        let drags = text.textDragInteraction?.isEnabled, own = menus()
        XCTAssertEqual(drags, ProseText().textDragInteraction?.isEnabled)
        // A queued one has a menu, which holding is for.
        turn.contextMenu = { UIMenu() }
        XCTAssertFalse(text.gestureRecognizerShouldBegin(UILongPressGestureRecognizer()))
        XCTAssertNotEqual(text.textDragInteraction?.isEnabled, true)
        XCTAssertEqual(menus(), 0)
        // Sent, the same view is as it was.
        turn.contextMenu = nil
        XCTAssertTrue(text.gestureRecognizerShouldBegin(UILongPressGestureRecognizer()))
        XCTAssertEqual(text.textDragInteraction?.isEnabled, drags)
        XCTAssertEqual(menus(), own)
    }

    // MARK: - Holding a part of a reply

    func testPassagesKeepTheMarkdownTheyWereWrittenIn() {
        let parts = ["First **bold** and [a link](https://diri.sh)\nover two lines.", "### Heading", "- one `code`\n  wrapped", "- nested", "2. two",
                     "> said\n> twice", "> apart", "```swift\nlet a = 1\n\n  let b = 2\n```", "| a | b |\n|---|---|\n| 1 | 2 |", "---", "Last."]
        let text = [parts[0], parts[1], parts[2] + "\n  " + parts[3] + "\n" + parts[4], parts[5], parts[6], parts[7] + "\n" + parts[8], parts[9], parts[10] + "\n"].joined(separator: "\n\n")
        let passages = MarkdownBlock.passages(text)
        XCTAssertEqual(passages.map(\.source), parts)
        XCTAssertEqual(passages.flatMap { Array($0.blocks) }, Array(MarkdownBlock.parse(text).indices), "every block once, in order")
        XCTAssertEqual(MarkdownBlock.passages("Run:\n```sh\nls").map(\.source), ["Run:", "```sh\nls\n```"], "still arriving")
        XCTAssertEqual(MarkdownBlock.passages("```").map(\.source), ["```\n```"])
        XCTAssertTrue(MarkdownBlock.passages("").isEmpty)
    }

    private func reply(_ text: String) -> AgentTurn {
        let message = ChatMessage(id: "m", role: "agent", text: text)
        let entry = ChatStore.Entry(message: message, blocks: MarkdownBlock.parse(message.text))
        let shape = AgentTurn.Shape(message, blocks: entry.blocks), turn = AgentTurn()
        turn.set(entry, shape: shape, session: nil, live: false, open: false)
        turn.frame = CGRect(x: 0, y: 0, width: 340, height: AgentTurn.height(shape, open: false, 340))
        turn.layoutIfNeeded()
        return turn
    }

    func testEveryPartOfAReplyIsHeldAlone() throws {
        let long = "A paragraph " + String(repeating: "with many words ", count: 12) + "to its end."
        let parts = [long, "## Heading", "- one", "- two", "> said\n> twice", "```sh\nls\n```", "| a | b |\n|---|---|\n| 1 | 2 |", "Last."]
        let turn = reply([parts[0], parts[1], parts[2] + "\n" + parts[3], parts[4], parts[5], parts[6], parts[7]].joined(separator: "\n\n"))
        var found: [(source: String, copy: String, frame: CGRect)] = []
        for y in stride(from: CGFloat(0), to: turn.bounds.height, by: 1) {
            guard let passage = turn.passage(at: CGPoint(x: 60, y: y)) else { continue }
            if found.last?.source != passage.source { found.append(passage) }
            XCTAssertEqual(found.last?.frame, passage.frame, "the same all over it")
        }
        XCTAssertEqual(found.map(\.source), parts)
        XCTAssertEqual(found.first { $0.source.hasPrefix("```") }?.copy, "ls", "code is copied without its fence")
        for (one, next) in zip(found, found.dropFirst()) { XCTAssertLessThanOrEqual(one.frame.maxY, next.frame.minY, next.source) }
        XCTAssertEqual(found[2].frame.height, Odin.pt(21), accuracy: 1, "a line, without the space after it")
        XCTAssertEqual(found[1].frame.height, Odin.pt(16 * 1.42), accuracy: 1, "a line, without the space around it")
        XCTAssertNil(turn.passage(at: CGPoint(x: 20, y: 5)), "the first line is the whole reply's")
        XCTAssertNil(reply("All one.").passage(at: CGPoint(x: 20, y: 40)))
    }

    func testHoldingOffersThePartOrTheWhole() throws {
        let turn = reply("First.\n\n```sh\nls\n```")
        var asked: [String] = []
        turn.contextMenu = { asked.append("whole"); return UIMenu() }
        turn.passageMenu = { source, _ in asked.append(source); return UIMenu() }
        let holds = turn.interactions.compactMap { $0 as? UIContextMenuInteraction }
        let hold = try XCTUnwrap(holds.first)
        XCTAssertEqual(holds.count, 1)
        let text = try XCTUnwrap(find(ProseText.self, in: turn).first { $0.text == "First." })
        let words = CGPoint(x: 10, y: text.frame.minY + 8), gap = CGPoint(x: 10, y: text.frame.maxY + 5)
        XCTAssertNotNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: words))
        XCTAssertLessThan(turn.held.height, 30)
        XCTAssertNotNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: gap))
        XCTAssertEqual(turn.held, turn.bounds)
        XCTAssertNotNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: CGPoint(x: 20, y: 5)))
        XCTAssertEqual(asked, ["First.", "whole", "whole"])
        // The words leave holding to the menu, and keep every other gesture.
        let window = UIWindow()
        window.addSubview(turn)
        XCTAssertNotEqual(text.textDragInteraction?.isEnabled, true, "a drag would start with the hold")
        XCTAssertFalse(text.interactions.contains { $0 is UIContextMenuInteraction }, "the text's own menu would wait for the hold")
        turn.removeFromSuperview()
        XCTAssertFalse(text.gestureRecognizerShouldBegin(UILongPressGestureRecognizer()))
        XCTAssertTrue(text.gestureRecognizerShouldBegin(UITapGestureRecognizer()))
        XCTAssertTrue(ProseText().gestureRecognizerShouldBegin(UILongPressGestureRecognizer()), "text outside a chat")
        // Selected words keep their handles.
        text.selectedRange = NSRange(location: 0, length: 5)
        XCTAssertNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: words))
        XCTAssertEqual(asked.count, 3)
        turn.contextMenu = { nil }
        XCTAssertNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: gap))
    }

    // MARK: - The composer and the sent bubble

    /// The bubble is held, not the whole row, and it sits on the right.
    func testSelectedWordsInAQueuedMessageKeepTheirHandles() throws {
        let content = UserTurn.Content(text: "fix it"), turn = UserTurn()
        turn.contextMenu = { UIMenu() }
        turn.frame = CGRect(x: 0, y: 0, width: 360, height: UserTurn.height(content, 360))
        turn.set(content)
        turn.layoutIfNeeded()
        let text = try XCTUnwrap(find(ProseText.self, in: turn).first), bubble = try XCTUnwrap(text.superview)
        let hold = try XCTUnwrap(bubble.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let words = bubble.convert(CGPoint(x: text.bounds.midX, y: text.bounds.midY), from: text)
        XCTAssertNotNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: words))
        text.selectedRange = NSRange(location: 0, length: 6)
        XCTAssertNil(turn.contextMenuInteraction(hold, configurationForMenuAtLocation: words))
    }

    func testComposerGrowsWithQuotesAndShrinksBack() {
        let composer = ComposerView(kind: .chat)
        composer.frame = CGRect(x: 0, y: 0, width: 360, height: composer.height(360))
        var resized = 0, left: [ChatQuote]?
        composer.onResize = { resized += 1 }
        composer.onQuotes = { left = $0 }
        let empty = composer.height(360)
        composer.quotes = quotes("one")
        let one = composer.height(360)
        XCTAssertGreaterThan(one, empty)
        composer.quotes += quotes(String(repeating: "long words ", count: 80))
        let two = composer.height(360)
        XCTAssertGreaterThan(two, one)
        composer.quotes = quotes("1", "2", "3", "4", "5", "6", "7", "8")
        XCTAssertLessThanOrEqual(composer.height(360), empty + Odin.pt(134), "many scroll")
        composer.quotes = quotes("a", "b")
        XCTAssertEqual(resized, 4)
        composer.frame.size.height = composer.height(360)
        composer.layoutIfNeeded()
        let blocks = find(QuoteBlock.self, in: composer).sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(blocks.map(\.look.number), [1, 2])
        XCTAssertLessThanOrEqual(blocks[0].frame.maxY, blocks[1].frame.minY)
        blocks[0].onRemove()
        XCTAssertEqual(left?.map(\.text), ["b"])
        composer.layoutIfNeeded()
        XCTAssertEqual(find(QuoteBlock.self, in: composer).map(\.look.number), [nil])
        composer.quotes = []
        XCTAssertEqual(composer.height(360), empty)
    }

    /// The height is measured once for each change of the words, whoever makes it.
    func testTheBoxFitsHoweverItsWordsChange() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844)), composer = ComposerView(kind: .chat)
        composer.frame = CGRect(x: 0, y: 100, width: 360, height: 200)
        window.addSubview(composer)
        window.isHidden = false
        defer { window.isHidden = true }
        let field = try XCTUnwrap(find(ComposerField.self, in: composer).first)
        composer.canStop = true
        composer.working = true
        let long = String(repeating: "words that wrap ", count: 9)
        func check(_ step: String) {
            composer.frame.size.height = composer.height(360)
            composer.layoutIfNeeded()
            let fresh = ComposerView(kind: .chat)
            fresh.canStop = true
            fresh.working = true
            fresh.text = field.text
            fresh.frame = CGRect(x: 0, y: 0, width: 360, height: fresh.height(360))
            fresh.layoutIfNeeded()
            XCTAssertEqual(composer.frame.height, fresh.frame.height, step)
            let there = find(ComposerField.self, in: fresh).first
            XCTAssertEqual(field.frame, there?.frame, step)
            XCTAssertEqual(field.isScrollEnabled, there?.isScrollEnabled, step)
            func buttons(_ view: ComposerView) -> [String] {
                view.subviews[0].subviews.compactMap { $0 as? OdinButton }.filter { !$0.isHidden }.map { "\($0.frame)" }
            }
            XCTAssertEqual(buttons(composer), buttons(fresh), step)
        }
        check("empty")
        field.insertText("a"); check("the first letter")
        field.insertText(long); check("lines")
        field.insertText("\n"); check("an empty line")
        field.deleteBackward(); check("one back")
        field.selectedRange = NSRange(location: 3, length: 100)
        field.insertText(""); check("a selection taken out")
        field.setMarkedText(long, selectedRange: NSRange(location: 0, length: 0)); check("a word being composed")
        field.unmarkText(); check("and done")
        field.undoManager?.undo(); check("undone")
        composer.text = long + long + long + long; check("words put there, which scroll")
        composer.text = ""; check("sent")
        XCTAssertNotNil(field.textLayoutManager)
    }

    func testAQuoteAloneCanBeSent() throws {
        let composer = ComposerView(kind: .chat)
        var sends = 0
        composer.onSend = { _ in sends += 1 }
        let send = try XCTUnwrap(find(OdinButton.self, in: composer).first { $0.accessibilityIdentifier == "composer-send" })
        send.onTap?()
        XCTAssertEqual(sends, 0)
        composer.quotes = quotes("words")
        send.onTap?()
        XCTAssertEqual(sends, 1)
    }

    func testBubbleDrawsQuotesInPlace() throws {
        let long = (1 ... 30).map { "line \($0)" }.joined(separator: "\n\n")
        let text = Quotes.compose(quotes("short", long), "typed")
        let turn = UserTurn(), closed = UserTurn.Content(text: text)
        var opened = closed
        opened.opened = true
        XCTAssertGreaterThan(UserTurn.height(opened, 360), UserTurn.height(closed, 360))
        turn.frame = CGRect(x: 0, y: 0, width: 360, height: UserTurn.height(closed, 360))
        turn.set(closed)
        turn.layoutIfNeeded()
        let blocks = find(QuoteBlock.self, in: turn).filter { !$0.isHidden }, words = find(ProseText.self, in: turn).filter { !$0.isHidden }
        XCTAssertEqual(blocks.map(\.look.number), [1, 2])
        XCTAssertEqual(words.map(\.text), ["typed"])
        XCTAssertLessThan(blocks[1].frame.maxY, words[0].frame.minY)
        let bubble = try XCTUnwrap(words[0].superview)
        XCTAssertEqual(bubble.frame.maxY, turn.bounds.height, accuracy: 1, "measured as it is laid out")
        // The view shows another message next.
        turn.set(.init(text: "plain"))
        XCTAssertTrue(find(QuoteBlock.self, in: turn).allSatisfy(\.isHidden))
        XCTAssertEqual(find(ProseText.self, in: turn).filter { !$0.isHidden }.map(\.text), ["plain"])
    }

    // MARK: - Kept, sent and taken back

    func testQuotesAreKeptSentAndTakenBack() throws {
        let saved = try XCTUnwrap(UserDefaults(suiteName: "quotes-\(UUID().uuidString)")), model = AppModel()
        let store = ChatStore(sessionID: "s_q", model: model, saved: saved)
        store.quotes = quotes("one", "two")
        store.draft = "typed"
        let again = ChatStore(sessionID: "s_q", model: model, saved: saved)
        XCTAssertEqual(again.quotes, store.quotes, "lost when the app closes")
        store.send()
        XCTAssertEqual(store.quotes, [])
        XCTAssertEqual(store.draft, "")
        let item = try XCTUnwrap(store.outbox.first)
        XCTAssertEqual(item.text, "> [1]\n> one\n\n> [2]\n> two\n\ntyped")
        store.discard(item.id)
        XCTAssertEqual(store.quotes.map(\.text), ["one", "two"])
        XCTAssertEqual(store.draft, "typed")

        // A note that did not arrive goes back in front of what came after it.
        let held = store.hold(Quotes.compose(store.quotes, store.draft))
        XCTAssertEqual(store.quotes, [])
        store.quotes = quotes("three")
        store.draft = "more"
        store.release(held, arrived: false)
        XCTAssertEqual(store.quotes.map(\.text), ["one", "two", "three"])
        XCTAssertEqual(store.draft, "typed\nmore")
        store.forget()
    }

    func testDraftsFromBeforeQuotesStillOpen() throws {
        let old = #"{"s":{"draft":"half","held":[],"outbox":[],"at":0}}"#
        let all = try JSONDecoder().decode([String: ChatStore.Unsent].self, from: Data(old.utf8))
        XCTAssertEqual(all["s"]?.draft, "half")
        XCTAssertNil(all["s"]?.quotes)
    }
}
