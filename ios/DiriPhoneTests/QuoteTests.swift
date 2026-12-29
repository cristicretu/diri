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
            XCTAssertEqual(Quotes.typed(text), typed)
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

    func testEditMenuOffersQuoteOnlyInAChat() throws {
        let turn = UserTurn()
        turn.set(.init(text: "Fix the gap too."))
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

    func testHoldingAReplyLeavesItsWordsToSelection() throws {
        let message = ChatMessage(id: "m", role: "agent", text: "Some words that are the reply.")
        let entry = ChatStore.Entry(message: message, blocks: MarkdownBlock.parse(message.text))
        let shape = AgentTurn.Shape(message, blocks: entry.blocks), turn = AgentTurn()
        turn.contextMenu = { UIMenu(children: [UIAction(title: "Quote") { _ in }]) }
        turn.set(entry, shape: shape, session: nil, live: false, open: false)
        turn.frame = CGRect(x: 0, y: 0, width: 340, height: AgentTurn.height(shape, open: false, 340))
        turn.layoutIfNeeded()
        let text = try XCTUnwrap(find(ProseText.self, in: turn).first)
        func menus(_ view: UIView?) -> [UIContextMenuInteraction] {
            var found: [UIContextMenuInteraction] = [], view = view
            while let current = view {
                found += current.interactions.compactMap { $0 as? UIContextMenuInteraction }.filter { $0.delegate === turn }
                view = current.superview
            }
            return found
        }
        XCTAssertTrue(menus(text).isEmpty, "a menu around the words would stop their selection")
        let head = try XCTUnwrap(menus(turn.hitTest(CGPoint(x: 20, y: 5), with: nil)).first)
        let gap = CGPoint(x: 300, y: text.frame.minY - 3)
        XCTAssertFalse(menus(turn.hitTest(gap, with: nil)).isEmpty)
        XCTAssertNotNil(turn.contextMenuInteraction(head, configurationForMenuAtLocation: .zero))
        turn.contextMenu = { nil }
        XCTAssertNil(turn.contextMenuInteraction(head, configurationForMenuAtLocation: .zero))
    }

    // MARK: - The composer and the sent bubble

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
